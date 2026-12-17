// vlcore：iOS / Android 共用的 VL 线纯逻辑核心。
//
// 唯一真相在这里，平台侧不允许再复制一份：
//   · 25 类版面标签字典与「跳过排序 / 忽略 Markdown / 纯插图」集合
//   · 官方提示词（OCR: / Table Recognition: / Formula Recognition: …）
//   · 版面预处理（拉伸 + /255）、裁块、缩放
//   · 检测后处理：阈值 → NMS → 整页伪框过滤 → 阅读顺序编号
//   · Markdown 合并规则
// 与 impl/ocr_core/vl/{blocks,markdown,options}.py 保持同源，改这里必须同步改 Python 侧。
#pragma once

#include <array>
#include <cstdint>
#include <string>
#include <vector>

namespace vlcore {

/// 预设：对应 impl/proto/preset.proto::VlConfig 默认值（impl/ocr_core/vl/options.py）。
struct Preset {
    static constexpr const char* kName = "VL 线通用文档解析";
    static constexpr const char* kVersion = "1.0";
    static constexpr const char* kPipelineVersion = "v1.8";
    static constexpr const char* kShapeMode = "auto";
    static constexpr int kMaxNewTokens = 2048;
    static constexpr bool kChartRecognition = false;
    static constexpr bool kSealRecognition = false;
};

/// 阶段二可切换的视觉语言模型族。
///
/// 只影响三件事：对话包装（chat template 的等价拼装）、块 / 整页提示词、输出解析。
/// 流水线形状（几何 → 版面 → 逐块 VLM → Markdown）保持不变 ——
/// 版面坐标统一来自 PP-DocLayout（V3 矩形 / V4 四边形），「跳过版面」时才让 VLM 自己吐坐标/纯文本。
enum class VlmFamily {
    PaddleOcrVl = 0,   // PaddleOCR-VL（官方两阶段产线；块提示词 "OCR:" / "Table Recognition:" …）
    DotsOcr = 1,       // dots.ocr（长英文指令；整页 prompt_layout_all_en 自带 bbox）
    SuryaOcr = 2,      // surya-2.5（块：OCR this block image to HTML；整页：div + data-bbox）
    Nuqta = 3,         // Nuqta OCR（阿拉伯语系纯文本转写，无坐标）
};

/// 从 C 门面传入的整数取族；越界一律回落到 PaddleOcrVl（最保守）。
VlmFamily VlmFamilyFromCode(int code);
/// 族的稳定英文代号（写日志 / 进模型签名用）。
const char* VlmFamilyCodeName(VlmFamily family);

/// 按族拼对话包装：`marker` 是 libmtmd 的图像占位符（`mtmd_default_marker()`）。
///
/// 各族的 chat template 不同（PaddleOCR-VL 是 `User: … Assistant:`，dots.ocr 是
/// `<|user|>…<|endofuser|>`，surya / nuqta 是 ChatML），这里逐字拼，不依赖
/// `llama_chat_apply_template`（其签名在 llama.cpp 各版本间改过）。
std::string BuildVlmMessage(VlmFamily family, const std::string& marker,
                            const std::string& prompt);

/// 单块提示词。label 只有 PaddleOCR-VL 使用（其余族按整块语义给固定指令）。
std::string PromptForBlock(VlmFamily family, const std::string& label);
/// 整页提示词（跳过版面、整页一次生成时使用）。
std::string PromptForPage(VlmFamily family);

/// 单块 / 整页模型输出的清洗：去 ``` 围栏、去首尾空白与空 think 块。
std::string CleanModelText(const std::string& text);

/// 25 类版面标签，下标即模型 class_id（0…24）。
///
/// V3 与 V4 的标签表**逐项一致**（顺序也一致），所以换模型不需要改映射；
/// 端上唯一需要区分的是检测行的列数（V3 7 列 / V4 10 列，见 `DecodeLayout` / `DecodeLayoutQuad`）。
extern const std::array<const char*, 25> kLabels;

/// 版面模型输入边长（PP-DocLayoutV3 / V4 官方 `inference.yml`，两版都是 800x800 拉伸）。
///
/// 官方预处理只有两步，任何第三套做法都会让版面块错位/缺块：
///   1. `Resize`：`target_size 800x800` + **`keep_ratio: false`** → 直接拉伸，**不补边**；
///   2. `NormalizeImage`：`norm_type: none`、mean 0、std 1 → **只除以 255**，不减均值不除方差。
/// 端侧曾用「letterbox + 补 114 + (x/255-mean)/std」，模型把整页看成两块插图（同一页只有 3 条
/// 候选，正确预处理是 10 条），于是正文被当成一张大图送去识别 → 文本被截断。
constexpr int kLayoutSide = 800;
constexpr float kLayoutInputScale = 1.f / 255.f;
/// 单块视觉 token 对应的像素预算上限（官方 max_pixels=1003520）。
constexpr int kMaxBlockPixels = 1003520;

struct Rect {
    float x1{0};
    float y1{0};
    float x2{0};
    float y2{0};

    float Width() const { return x2 > x1 ? x2 - x1 : 0; }
    float Height() const { return y2 > y1 ? y2 - y1 : 0; }
    float Area() const { return Width() * Height(); }
};

struct Detection {
    int class_id{0};
    float score{0};
    Rect box;
    float order_key{0};
};

struct Block {
    std::string label;
    Rect box;
    int order{-1};
    float score{0};
    std::string text;
    bool recognized{false};
    /// recognized=false 时给出人话原因（未送模型 / 裁剪失败 / 模型报错），
    /// 端上直接展示，避免「什么都没说但全是空」。
    std::string error;
};

/// 整页模型输出 → 块。
///
/// input_width/height 是**送进模型的图**尺寸，page_width/height 是归一化页面尺寸；
/// dots.ocr 的 bbox 是输入图像素、surya 是 0–1000 归一化，这里统一映射到页面坐标。
/// 解析失败或该族没有坐标（nuqta）时返回一个覆盖整页的 text 块，保证正文不丢；
/// `fallback` 出参为 true 表示「没有解析出结构化坐标」，pipeline 据此直接用原始输出当 Markdown。
std::vector<Block> ParsePageBlocks(VlmFamily family, const std::string& text,
                                   int input_width, int input_height,
                                   int page_width, int page_height, bool* fallback = nullptr);

/// 紧排 RGB（width*height*3），平台侧解码后交给核心。
struct RgbBuffer {
    std::vector<uint8_t> pixels;
    int width{0};
    int height{0};

    bool Valid() const {
        return width > 0 && height > 0 &&
               pixels.size() == static_cast<size_t>(width) * static_cast<size_t>(height) * 3;
    }
};

/// 版面模型输入：800x800 直接拉伸的 CHW 浮点张量，值域 0–1。
///
/// 不再带「缩放比」：模型图内按 im_shape 把框反算回原图坐标，端上只需把 scale_factor 传 1，
/// 再乘除一次就是二次缩放（会把整段正文框缩到页面上半部分）。
struct LayoutInput {
    std::vector<float> chw;
    int side{0};
};

struct LayoutParams {
    float score_threshold{0.4f};
    float same_class_iou{0.6f};
    float cross_class_iou{0.98f};
    int max_detections{100};
    /// 整页 image 伪框过滤：横版 / 竖版面积占比上限。
    float pseudo_page_landscape{0.82f};
    float pseudo_page_portrait{0.93f};
};

/// PP-DocLayoutV4 的阅读顺序关系（官方 D²RO，双关系阅读顺序）。
///
/// V3 把顺序编号直接写在检测行第 7 列（`order_key`，越大越靠后）；V4 改成在检测结果之外
/// 另出三个输出，由端上解码：
///   qi[k]              → 第 k 条检测对应的 query 下标（同一 query 命中多个标签时会重复）；
///   precedence[i,j]    → relative-order logits，sigmoid 后作为拓扑排序投票；
///   successor[i,j]     → ROOR logits，`> 0` 表示 j 直接接在 i 之后（对角线不参与建边）。
///
/// 官方算法先按 `qi` 去重，再只在唯一 query 子图上消环、拓扑排序；同一 query 的多个
/// 检测结果共享一个排名。`query_index` 按检测行号存，过滤后必须保留原始行号才能查表。
///
/// 两版模型共用同一条流水线：`Valid()` 为 false（V3 / 模型没出完整 V4 输出）时，
/// 解码退回 V3 的 `order_key`，再退回几何顺序。
struct LayoutOrder {
    int queries{0};
    std::vector<float> precedence;
    std::vector<float> successor;
    /// 检测行号 → query 下标。V4 必填；长度至少覆盖本次推理的检测行数。
    std::vector<int> query_index;

    bool Valid() const {
        const size_t cells = static_cast<size_t>(queries) * static_cast<size_t>(queries);
        return queries > 0 && precedence.size() == cells && successor.size() == cells
            && !query_index.empty();
    }
};

/// 按官方 V4 D²RO 解码阅读顺序：`items` 是**保留下来的检测行号**，返回值与它等长，
/// 元素是该行在整页阅读顺序里的排名（0 起，越小越靠前；同一 query 的检测结果同排名）。
///
/// 实现与 PaddleX `compute_reading_order` / `_get_order_single_image` 对齐：
///   1. 按 `qi` 去重，取出唯一 query 对应的关系子矩阵；
///   2. `successor > 0` 建边，按首次发现的环删除环中置信度最小的边；
///   3. `precedence` 做数值稳定的 sigmoid，得到节点票数（按列求和）；
///   4. 每个连通分量内做 Kahn 拓扑排序，候选多于一个时用局部相对顺序矩阵投票；
///   5. 分量按平均节点票数升序拼接；
///   6. 把唯一 query 的排名映射回每条检测结果。
/// 关系矩阵不可用（`!order.Valid()`）、`qi` 越界或行号越界时返回空数组，调用方自行回退。
std::vector<int> DecodeReadingOrder(const LayoutOrder& order, const std::vector<int>& items);

// ---- 日志 ----

/// 日志级别。数值与 vlcore_c.h 的 int 常量一致（0 调试 / 1 信息 / 2 警告 / 3 错误），
/// 平台侧按「≥ 某级别」筛选用得上大小关系。
enum LogLevel {
    kLogDebug = 0,
    kLogInfo = 1,
    kLogWarn = 2,
    kLogError = 3,
};

/// 日志 sink：message 只在该回调内有效，回调可能来自任意线程，实现必须自己保证线程安全。
using LogSink = void (*)(int level, const char* message, void* user);

/// 安装/卸载（sink=nullptr）全局日志 sink。未安装时 LogLine 是空操作，不产生任何开销之外的副作用。
void SetLogSink(LogSink sink, void* user);

/// 是否装了 sink。热路径上想拼字符串前可以先判断，避免无谓的格式化。
bool LogActive();

/// 写一行日志（不要带换行符）。
void LogLine(LogLevel level, const std::string& text);

// ---- 图像 ----

/// 拉伸到 800x800（官方 keep_ratio=false，不补边）并只除以 255，输出 CHW。
bool BuildLayoutInput(const RgbBuffer& image, LayoutInput* out);

/// 双线性采样单点：sx / sy 是源图像素坐标（0 起），rgb 取回 3 字节。
/// 几何变换（geometry.cpp）与分类预处理（ort_orientation.cpp）共用，避免各写一份插值。
void SampleRgb(const RgbBuffer& src, float sx, float sy, uint8_t* rgb);

/// UVDoc 的采样网格（[1,2,45,31] 归一化到 [-1,1]）带「文档只占画面一部分」的先验：
/// 即使完全平直的页，输出四边也只映射到输入内部的 ~87%，直接采样会把纸张四周留白与
/// 贴边文字裁掉。扫描链路传进来的图已经是「按四边裁好的整页」，所以这里按**最靠内**的
/// 边界样本算出每轴的缩放与中心：输出四边至少落到输入四边或更外，内容一个像素都不丢；
/// 弯曲页保留模型学到的形变，平面页则退化成近似恒等。
///
/// `grid_x` / `grid_y` 各 `grid_w * grid_h` 个元素，行优先。返回 false 时 `reason`
/// 给出可读原因（调用方据此跳过展平，绝不输出被裁过的图）。
bool NormalizeGridCoverage(const std::vector<float>& grid_x, const std::vector<float>& grid_y,
                           int grid_w, int grid_h,
                           float* scale_x, float* center_x,
                           float* scale_y, float* center_y,
                           std::string* reason);

/// 按版面框裁块，外扩 expand_ratio 避免裁掉字形边缘；越界自动裁剪。
RgbBuffer CropRgb(const RgbBuffer& image, const Rect& box, float expand_ratio = 0.005f);

/// 超过 max_pixels 时等比缩小（送入视觉编码器前的护栏）。
RgbBuffer LimitPixels(const RgbBuffer& image, int max_pixels = kMaxBlockPixels);

// ---- 版面后处理 ----

/// rows 为模型输出 [N,7] = [class_id, score, x1, y1, x2, y2, order_key]，
/// 坐标**已是原图像素**（图内按 im_shape 反算），只需裁剪到页面范围；
/// 返回按阅读顺序排好的块（未编号的垫后）。
std::vector<Block> DecodeLayout(const float* rows, int row_count,
                                int image_width, int image_height, const LayoutParams& params);

/// PP-DocLayoutV4 的检测行：[N,10] = [class_id, score, x1,y1, x2,y2, x3,y3, x4,y4]。
///
/// 四个角点顺序为**左上 → 右上 → 右下 → 左下**（与官方 polygon_points 一致），坐标同样是
/// 原图像素。端上裁块用的是四点的**轴对齐外接矩形**（与 HF `post_process_object_detection`
/// 返回的 `boxes` 同义），倾斜/弯曲页靠四边形本身贴得更准，不会把邻行带进裁剪。
///
/// 阅读顺序由 `order` 解码；传 nullptr（或矩阵不可用）时退回「上→下、左→右」的几何顺序，
/// 保证没有关系矩阵也永远有确定顺序，不会把整页文本按分数乱排。
std::vector<Block> DecodeLayoutQuad(const float* rows, int row_count,
                                    int image_width, int image_height,
                                    const LayoutParams& params, const LayoutOrder* order);

// ---- 标签规则（与 ocr_core/vl/blocks.py 同源）----

bool IsSkipOrder(const std::string& label);
bool IsMarkdownIgnored(const std::string& label);
bool ShouldRecognize(const std::string& label);
std::string PromptFor(const std::string& label);
std::string RegionType(const std::string& label);

// ---- 输出 ----

std::string RenderMarkdown(const std::vector<Block>& blocks);
std::string BlocksToJson(const std::vector<Block>& blocks);
std::string EscapeJson(const std::string& text);

}  // namespace vlcore
