// 推理引擎的抽象。实现由编译开关决定：
//   VLCORE_WITH_ORT    → src/engines/ort_layout.cpp + src/engines/ort_orientation.cpp
//                        （ONNX Runtime C API）
//   VLCORE_WITH_LLAMA  → src/engines/mtmd_vlm.cpp（llama.cpp + libmtmd）
//                        src/engines/llama_translate.cpp（llama.cpp，纯文本翻译）
// 未开启时工厂返回 nullptr 并给出可读错误，核心逻辑仍可编译、可单测。
#pragma once

#include <functional>
#include <string>
#include <vector>

#include "vlcore/core.hpp"

namespace vlcore {

class LayoutEngine {
public:
    virtual ~LayoutEngine() = default;

    /// rows 输出 N*7 = [class_id, score, x1, y1, x2, y2, order_key]（坐标已是原图像素）。
    virtual bool Run(const LayoutInput& input, int image_width, int image_height,
                     std::vector<float>* rows, std::string* error) = 0;

    /// 带阅读顺序关系的推理（PP-DocLayoutV4 才有）。默认实现退回 `Run`，
    /// 并把 stride 报成 7 —— 也就是「这个引擎只出 V3 形态的检测行」。
    ///
    /// rows 的列数由 `row_stride` 告知：7 = V3（末列 order_key），
    /// 10 = V4（四点框，顺序改由 `order` 的关系矩阵解码）。
    virtual bool RunWithOrder(const LayoutInput& input, int image_width, int image_height,
                              std::vector<float>* rows, LayoutOrder* order, int* row_stride,
                              std::string* error) {
        (void)order;
        if (row_stride != nullptr) *row_stride = 7;
        return Run(input, image_width, image_height, rows, error);
    }
};

/// 文档图像方向分类（PP-LCNet_x1_0_doc_ori）：0 / 90 / 180 / 270。
///
/// 版面和 VLM 都对「整页倒过来」无能为力：倒置页的版面块会整体错位，
/// 送进 VLM 的裁剪是倒的，识别会退化成乱码。这一层在几何归一化里最先执行。
class OrientationEngine {
public:
    virtual ~OrientationEngine() = default;

    /// ccw_degrees：把整页**逆时针**旋转多少度才能正立（0/90/180/270）。
    ///
    /// 方向语义与 PaddleX `doc_preprocessor` 一致（正角 = 逆时针）；实现里还要负责
    /// 「黑边裁切后的分类输入」与「低置信时反查对向 90°」这两个已知的 90↔270 误判对策。
    virtual bool Classify(const RgbBuffer& page, int* ccw_degrees, float* confidence,
                          std::string* error) = 0;
};

class VlmEngine {
public:
    virtual ~VlmEngine() = default;

    /// 单张已裁剪块图 + 提示词 → 生成文本（贪心解码）。
    virtual bool Generate(const RgbBuffer& image, const std::string& prompt, int max_tokens,
                          std::string* text, std::string* error) = 0;
};

/// 视觉语言模型族的装载参数。
///
/// 族（family）决定对话包装 / 提示词 / 输出解析（见 core.hpp::VlmFamily 与
/// src/vlm_family.cpp）；这里只带「这一次装载用哪一族、生成多长、图像 token 预算」。
struct VlmProfile {
    VlmFamily family{VlmFamily::PaddleOcrVl};
    /// 单次生成上限（块模式按块、整页模式按页）。
    int max_new_tokens{2048};
    /// 单张图的视觉 token 上限（0 = 用引擎默认）。nuqta 官方要求 4096。
    int image_max_tokens{2048};
    /// 整页模式的图像像素上限（等比缩小后再送模型，坐标按比例映回页面）。
    int page_max_pixels{4000000};
    /// 跳过版面：整页一次生成。dots / surya 自带坐标，nuqta 只有纯文本。
    bool skip_layout{false};
};

/// 归一化四角（左上原点，顺序 左上/右上/右下/左下），值域 0..1。
struct QuadNorm {
    float x[4]{0.f, 0.f, 0.f, 0.f};
    float y[4]{0.f, 0.f, 0.f, 0.f};
};

/// 拍摄/选图时的文档四角检测（docaligner-lcnet100）。
class DocAlignerEngine {
public:
    virtual ~DocAlignerEngine() = default;
    virtual bool Detect(const RgbBuffer& image, QuadNorm* quad, std::string* error) = 0;
};

/// 文档边缘检测的另一条方案：M-LSD（Mobile Line Segment Detection）。
///
/// 模型输出线段位移场，后处理再拟合成四边形；分辨率 / 布局 / 精度全部从模型读出来，
/// 所以 tiny / large、320 / 512、fp16 / fp32 共用同一条代码路径。
class MlsdEngine {
public:
    virtual ~MlsdEngine() = default;
    virtual bool Detect(const RgbBuffer& image, QuadNorm* quad, std::string* error) = 0;
};

/// 曲面展平（UVDoc_grid）：输出网格 + 双线性 remap。
class UvdocEngine {
public:
    virtual ~UvdocEngine() = default;
    virtual bool Flatten(const RgbBuffer& image, RgbBuffer* out, std::string* error) = 0;
};

/// 图像增强（DocRes）：一个模型 + 不同 prompt 覆盖 appearance / deshadowing / deblurring。
class DocResEngine {
public:
    static constexpr int kMaxSide = 768;
    virtual ~DocResEngine() = default;
    virtual bool UsesCoreML() const { return false; }
    virtual bool Enhance(const RgbBuffer& image, const std::string& task, RgbBuffer* out,
                         std::string* error, const std::function<bool()>& canceled = {}) = 0;
    /// 可选：覆盖分块与内存阈值。tile<=0 表示自动；memory_mb<=0 表示默认。
    virtual void Configure(int tile, int halo, int memory_mb) {
        (void)tile;
        (void)halo;
        (void)memory_mb;
    }
    /// 加载期选项（必须在 Init 之前调用）：推理线程数与是否挂 CoreML EP。
    virtual void SetLoadOptions(int threads, bool use_coreml) {
        (void)threads;
        (void)use_coreml;
    }
};

/// 去摩尔纹（Moire-Zero · MZNet）。
///
/// 端侧约定与 `impl/ios/tools/export_moire_onnx.py` / `export_moire_mlpackage.py` 同源：
///   input  [1,3,S,S] float32，RGB，[0,1]
///   output [1,3,S,S] float32，RGB，[0,1]（已叠加残差、已 clamp 的整图）
///
/// 大图按模型固定输入 S 分块：每块留 halo 上下文、相邻块重叠羽化，并按输入核心区
/// 与输出均值做加性色调校正（网络里有全局池化，不同窗口统计量不同）。
class MoireEngine {
public:
    virtual ~MoireEngine() = default;
    /// 模型固定输入边长（UI / 日志用）。
    virtual int InputSize() const = 0;
    virtual bool Remove(const RgbBuffer& image, RgbBuffer* out, std::string* error,
                        const std::function<bool()>& canceled = {}) = 0;
};

/// 远程识别回调：平台侧把 (rgb, prompt) 发给自己选择的服务，返回 malloc 的文本（核心负责 free）。
using RemoteRecognizeFn = char* (*)(const uint8_t* rgb, int width, int height,
                                    const char* prompt, void* user, char** error);

/// 一次翻译的计量：端上用它写日志、做 Q8 / Q4 的速度比对，不必自己掐表。
struct TranslateStats {
    int prompt_tokens = 0;
    int generated_tokens = 0;
    /// 提示词求值耗时（prefill），秒。
    double prompt_seconds = 0.0;
    /// 生成阶段耗时（不含模型加载与提示词求值），秒。
    double seconds = 0.0;
};

/// 第三阶段：纯文本翻译（Hy-MT 系列 GGUF）。
///
/// 与 `VlmEngine` 的差别只在输入：翻译模型不吃图，走的是普通自回归生成。
/// 提示词按模型自带的 chat template 拼（Hy-MT3 是 `<｜hy_User｜>…<｜hy_Assistant｜>`），
/// 因此同一个引擎也能跑其它带模板的指令微调模型。
class TranslateEngine {
public:
    virtual ~TranslateEngine() = default;

    /// text → 目标语言译文。target_language 用英文名（Chinese / Persian / Arabic …），
    /// 与 Hy-MT 官方提示词一致；stats 可为空。
    virtual bool Translate(const std::string& text, const std::string& target_language,
                           int max_tokens, std::string* out, TranslateStats* stats,
                           std::string* error) = 0;
};

LayoutEngine* CreateOrtLayoutEngine(const std::string& model_path, std::string* error);
OrientationEngine* CreateOrtOrientationEngine(const std::string& model_path, std::string* error);
VlmEngine* CreateMtmdEngine(const std::string& model_path, const std::string& mmproj_path,
                            const VlmProfile& profile, int n_ctx, int n_threads,
                            std::string* error);
/// 兼容旧调用：PaddleOCR-VL 默认档（2048 生成 / 2048 视觉 token / 不跳版面）。
VlmEngine* CreateMtmdEngine(const std::string& model_path, const std::string& mmproj_path,
                            int n_ctx, int n_threads, std::string* error);
DocAlignerEngine* CreateOrtDocAlignerEngine(const std::string& model_path, std::string* error);
MlsdEngine* CreateOrtMlsdEngine(const std::string& model_path, std::string* error);
UvdocEngine* CreateOrtUvdocEngine(const std::string& model_path, std::string* error);
DocResEngine* CreateOrtDocResEngine(const std::string& model_path, std::string* error);
/// threads<=0 用默认（6）；use_coreml=false 时强制 CPU。
DocResEngine* CreateOrtDocResEngineWithOptions(const std::string& model_path, int threads,
                                               bool use_coreml, std::string* error);
MoireEngine* CreateOrtMoireEngine(const std::string& model_path, std::string* error);
/// 纯文本翻译引擎（llama.cpp）。n_ctx<=0 用默认（4096）；threads<=0 用默认（4）。
TranslateEngine* CreateLlamaTranslateEngine(const std::string& model_path, int n_ctx, int n_threads,
                                            std::string* error);

/// 该引擎是否被编译进本次构建（UI 用来区分「没选模型」与「没链接库」）。
bool LayoutEngineBuilt();
bool OrientationEngineBuilt();
bool VlmEngineBuilt();
bool DocAlignerEngineBuilt();
bool MlsdEngineBuilt();
bool UvdocEngineBuilt();
bool DocResEngineBuilt();
bool MoireEngineBuilt();
bool TranslateEngineBuilt();

// ---- 传统 OpenCV LSD 兜底（无模型）----
//
// 任何检测方案在「连续 2 秒拿不到有效边框」之后都要有一条传统兜底，
// 实现是 OpenCV 的 LSD（Line Segment Detector）+ 与 M-LSD 相同的「线段 → 四边形」后处理。
// OpenCV 是可选依赖：没链接时 LsdQuadBuilt() 返回 false，调用方按「兜底不可用」记日志。

/// 本次构建是否带 OpenCV LSD。
bool LsdQuadBuilt();

/// 单帧兜底检测（无状态、线程安全）。成功时 quad 为归一化 0..1，顺序 tl/tr/br/bl。
bool DetectQuadWithLsd(const RgbBuffer& image, QuadNorm* quad, std::string* error);

}  // namespace vlcore
