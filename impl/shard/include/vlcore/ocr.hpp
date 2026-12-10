// 传统（classic）OCR 线：与 VL 线并列的第二条识别路线，对应 PP-StructureV3 产线。
//
// 与 VL 线的差别：
//   · VL 线 = 版面模型 + 视觉语言模型（一块一生成，端上是 0.9B GGUF）；
//   · 传统线 = 版面区域检测(可选) + 文本检测(必须) + 文本识别(必须) + 表格 / 公式 / 印章 / 图表(可选)。
// 两条线**互斥驻留**（同一时刻只装一条），由端上 `ModelStageDirector` 保证。
//
// 唯一真相在这里，平台侧不允许再抄一份：
//   · 检测预处理（limit_side_len / limit_type / 32 对齐补零）与 DB 后处理
//     （thresh → 膨胀 → 连通域 → 最小外接矩形 → box_thresh → unclip）；
//   · 识别预处理（3x48x320 等比缩放补零）与 CTC 贪心解码；
//   · 阅读顺序（行 → 列）与 RTL 页面的行内倒序；
//   · 整页编排与 Markdown。
// 参数名与 PP-StructureV3 使用教程的同名参数一一对应，便于对照官方文档。
#pragma once

#include <array>
#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <vector>

#include "vlcore/core.hpp"
// 版面区域检测复用 VL 线的 `LayoutEngine`（同一套 PP-DocLayout V3/V4 ONNX 与后处理，
// 两版输出列数不同，由 `RunWithOrder` + `DecodeLayoutQuad` 统一兼容）。
#include "vlcore/engines.hpp"

namespace vlcore {

// MARK: - 参数

/// 传统 OCR 线运行参数。字段名与 PP-StructureV3 `pipeline.predict(...)` 的同名参数一致。
struct OcrParams {
    // 版面区域检测（可选）
    bool use_layout_detection{true};
    float layout_threshold{0.35f};
    /// layout_merge_bboxes_mode：0=large（大框优先）1=small（小框优先）2=union（并集）。
    int layout_merge_mode{0};
    float layout_unclip_ratio{1.0f};
    bool layout_nms{true};

    // 文本检测（必须）
    int det_limit_side_len{736};
    /// text_det_limit_type：0=min（短边不小于）1=max（长边不大于）。
    int det_limit_type{0};
    float det_thresh{0.3f};
    float det_box_thresh{0.6f};
    float det_unclip_ratio{1.5f};
    bool det_use_dilation{false};

    // 文本识别（必须）
    int rec_batch_size{6};
    float rec_score_thresh{0.0f};

    // 可选模块开关
    bool use_table_recognition{false};
    bool use_formula_recognition{false};
    bool use_seal_recognition{false};
    bool use_chart_recognition{false};
};

// MARK: - 检测 / 识别结果

/// 一条检测到的文本行（轴对齐，原图像素坐标）。
struct TextLine {
    Rect box;
    float score{0.f};
};

/// 检测网络输入：等比缩放 + 右侧/底部补零到 32 的倍数，CHW 浮点。
struct DetInput {
    std::vector<float> chw;
    /// 网络输入宽高（32 的倍数，补零后）。
    int width{0};
    int height{0};
    /// 实际内容占用的宽高（补零前），反算原图坐标时用。
    int resized_w{0};
    int resized_h{0};
};

/// 识别网络输入：3 x 48 x 320，等比缩放到高 48，宽不足补零。
struct RecInput {
    std::vector<float> chw;
    int width{0};
    int height{0};
    /// 内容占用宽度（补零前）。
    int resized_w{0};
};

// MARK: - 预处理 / 后处理（纯逻辑，可桌面单测）

/// 检测预处理。limit_type 与官方一致：min = 短边放大到 limit，max = 长边缩到 limit。
bool BuildDetInput(const RgbBuffer& page, const OcrParams& params, DetInput* out);

/// 识别预处理（rec_image_shape = 3,48,320）。
bool BuildRecInput(const RgbBuffer& crop, RecInput* out);

/// DB 后处理：概率图 [height*width] → 原图像素文本框。
///
/// resized_w/h 是内容区（补零前）尺寸，src_w/h 是原图尺寸；两者之比即反算缩放比。
std::vector<TextLine> DecodeDbBoxes(const float* prob, int width, int height,
                                    const OcrParams& params,
                                    int resized_w, int resized_h, int src_w, int src_h);

/// CTC 贪心解码：logits 为 [steps, classes]（blank 固定为 0，dict 从下标 1 开始）。
/// score 出参是各步最大概率的均值；全 blank 时返回空串、score 为 0。
std::string DecodeCtc(const float* logits, int steps, int classes,
                      const std::vector<std::string>& dict, float* score);

/// 阅读顺序：先按行（y 中心聚类），行内按 x。返回下标序列。
std::vector<int> OrderTextLines(const std::vector<TextLine>& lines);

/// 行内改成从右到左（RTL 页面用；只倒**块的顺序**，绝不动文本内容）。
std::vector<int> ReverseRowsRightToLeft(const std::vector<TextLine>& lines, const std::vector<int>& order);

/// 已识别文本里 RTL 字符（阿拉伯 / 希伯来 / 叙利亚字母）的占比，用于决定阅读顺序。
float RtlRatio(const std::string& utf8_text);

// MARK: - 引擎

/// 文本检测（DB 系列：PP-OCRv5_server_det / mobile_det / 印章文本检测）。
class TextDetEngine {
public:
    virtual ~TextDetEngine() = default;

    /// 整页检测：内部完成预处理 → 推理 → `DecodeDbBoxes`。
    virtual bool Run(const RgbBuffer& page, const OcrParams& params,
                     std::vector<TextLine>* lines, std::string* error) = 0;
};

/// 文本识别（CTC 系列：PP-OCRv5_server_rec / mobile_rec）。
class TextRecEngine {
public:
    virtual ~TextRecEngine() = default;

    /// 单行裁剪图 → 文本。score 出参可为空。
    virtual bool Run(const RgbBuffer& crop, std::string* text, float* score,
                     std::string* error) = 0;
};

TextDetEngine* CreateOrtTextDetEngine(const std::string& model_path, std::string* error);
/// dict_path 是识别模型的字符表（ppocr_keys_v1.txt / ppocrv5_dict.txt），每行一个字符。
TextRecEngine* CreateOrtTextRecEngine(const std::string& model_path, const std::string& dict_path,
                                      std::string* error);

bool TextDetEngineBuilt();
bool TextRecEngineBuilt();

/// 读取字符表（UTF-8，按行；跳过空行）。失败返回 false 并填 error。
bool LoadRecDict(const std::string& path, std::vector<std::string>* dict, std::string* error);

// MARK: - 编排

/// 传统 OCR 线整页编排：版面（可选）→ 检测 → 识别 → 阅读顺序 → Markdown。
///
/// 表格 / 公式 / 图表三个子产线的解码器尚未实装（见 docs/fix/FIX-20261113-01 同源缺口）：
/// 开关打开且配了模型时会记一条可读日志并**跳过**，绝不因此让整页失败。
class OcrPipeline {
public:
    OcrPipeline(std::unique_ptr<LayoutEngine> layout,
                std::unique_ptr<TextDetEngine> det,
                std::unique_ptr<TextRecEngine> rec,
                std::unique_ptr<TextDetEngine> seal,
                const OcrParams& params);

    bool has_layout() const { return layout_ != nullptr; }
    bool has_seal() const { return seal_ != nullptr; }
    const OcrParams& params() const { return params_; }

    /// 整页识别。单行失败不拖垮整页（记 error 后继续）。
    bool Run(const RgbBuffer& page, const std::function<void(int, int)>& progress,
             std::string* markdown, std::vector<Block>* blocks, double* seconds,
             std::string* error);

private:
    std::unique_ptr<LayoutEngine> layout_;
    std::unique_ptr<TextDetEngine> det_;
    std::unique_ptr<TextRecEngine> rec_;
    std::unique_ptr<TextDetEngine> seal_;
    OcrParams params_;
};

}  // namespace vlcore
