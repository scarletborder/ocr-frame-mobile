// vlcore 纯逻辑实现：不依赖任何推理库，可在桌面直接编译与单测。
#include "vlcore/core.hpp"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <limits>
#include <map>
#include <mutex>
#include <utility>

namespace vlcore {
namespace {

std::mutex g_log_mutex;
LogSink g_log_sink = nullptr;
void* g_log_user = nullptr;

float Clampf(float value, float low, float high) {
    return value < low ? low : (value > high ? high : value);
}

int Clampi(int value, int low, int high) {
    return value < low ? low : (value > high ? high : value);
}

float IoU(const Rect& a, const Rect& b) {
    const float x1 = std::max(a.x1, b.x1);
    const float y1 = std::max(a.y1, b.y1);
    const float x2 = std::min(a.x2, b.x2);
    const float y2 = std::min(a.y2, b.y2);
    if (x2 <= x1 || y2 <= y1) return 0.f;
    const float intersection = (x2 - x1) * (y2 - y1);
    const float uni = a.Area() + b.Area() - intersection;
    return uni > 0.f ? intersection / uni : 0.f;
}

/// 官方 filter_boxes 的 `calculate_overlap_ratio(..., "small")`：交集 / **小框面积**。
/// 小框完全嵌在大框里时 IoU 很小、这个比值却是 1.0，正是判「行内公式被正文框住」的依据。
float OverlapRatioSmall(const Rect& a, const Rect& b) {
    const float x1 = std::max(a.x1, b.x1);
    const float y1 = std::max(a.y1, b.y1);
    const float x2 = std::min(a.x2, b.x2);
    const float y2 = std::min(a.y2, b.y2);
    if (x2 <= x1 || y2 <= y1) return 0.f;
    const float intersection = (x2 - x1) * (y2 - y1);
    const float smaller = std::min(a.Area(), b.Area());
    return smaller > 0.f ? intersection / smaller : 0.f;
}

bool Contains(const char* const* items, size_t count, const std::string& value) {
    for (size_t i = 0; i < count; i++) {
        if (value == items[i]) return true;
    }
    return false;
}

std::string Trim(const std::string& text) {
    const auto is_space = [](unsigned char ch) { return ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r'; };
    size_t begin = 0;
    size_t end = text.size();
    while (begin < end && is_space(static_cast<unsigned char>(text[begin]))) begin++;
    while (end > begin && is_space(static_cast<unsigned char>(text[end - 1]))) end--;
    return text.substr(begin, end - begin);
}

std::string SingleLine(const std::string& text) {
    std::string out = text;
    std::replace(out.begin(), out.end(), '\n', ' ');
    return out;
}

std::string Number(float value, int precision) {
    char buffer[32];
    std::snprintf(buffer, sizeof(buffer), "%.*f", precision, static_cast<double>(value));
    return std::string(buffer);
}

}  // namespace

// ---------------------------------------------------------------- 日志

void SetLogSink(LogSink sink, void* user) {
    std::lock_guard<std::mutex> lock(g_log_mutex);
    g_log_sink = sink;
    g_log_user = sink != nullptr ? user : nullptr;
}

bool LogActive() {
    std::lock_guard<std::mutex> lock(g_log_mutex);
    return g_log_sink != nullptr;
}

void LogLine(LogLevel level, const std::string& text) {
    // 先取出 sink 再释放锁：sink 可能重入（例如它自己又打一条日志），持锁回调会死锁。
    LogSink sink = nullptr;
    void* user = nullptr;
    {
        std::lock_guard<std::mutex> lock(g_log_mutex);
        sink = g_log_sink;
        user = g_log_user;
    }
    if (sink != nullptr) sink(static_cast<int>(level), text.c_str(), user);
}

const std::array<const char*, 25> kLabels = {
    "abstract", "algorithm", "aside_text", "chart", "content",
    "display_formula", "doc_title", "figure_title", "footer", "footer_image",
    "footnote", "formula_number", "header", "header_image", "image",
    "inline_formula", "number", "paragraph_title", "reference", "reference_content",
    "seal", "table", "text", "vertical_text", "vision_footnote",
};

// ---------------------------------------------------------------- 图像

void SampleRgb(const RgbBuffer& src, float sx, float sy, uint8_t* rgb) {
    if (rgb == nullptr || !src.Valid()) return;
    sx = Clampf(sx, 0.f, static_cast<float>(src.width - 1));
    sy = Clampf(sy, 0.f, static_cast<float>(src.height - 1));
    const int x0 = static_cast<int>(std::floor(sx));
    const int y0 = static_cast<int>(std::floor(sy));
    const int x1 = std::min(x0 + 1, src.width - 1);
    const int y1 = std::min(y0 + 1, src.height - 1);
    const float fx = sx - static_cast<float>(x0);
    const float fy = sy - static_cast<float>(y0);
    for (int c = 0; c < 3; c++) {
        const auto at = [&](int x, int y) {
            return static_cast<float>(src.pixels[(static_cast<size_t>(y) * src.width + x) * 3 + c]);
        };
        const float top = at(x0, y0) * (1.f - fx) + at(x1, y0) * fx;
        const float bottom = at(x0, y1) * (1.f - fx) + at(x1, y1) * fx;
        rgb[c] = static_cast<uint8_t>(Clampf(top * (1.f - fy) + bottom * fy + 0.5f, 0.f, 255.f));
    }
}

bool NormalizeGridCoverage(const std::vector<float>& grid_x, const std::vector<float>& grid_y,
                           int grid_w, int grid_h,
                           float* scale_x, float* center_x,
                           float* scale_y, float* center_y,
                           std::string* reason) {
    if (scale_x == nullptr || center_x == nullptr || scale_y == nullptr || center_y == nullptr
        || grid_w < 2 || grid_h < 2) {
        if (reason != nullptr) *reason = "UVDoc 网格参数异常。";
        return false;
    }
    const size_t cells = static_cast<size_t>(grid_w) * static_cast<size_t>(grid_h);
    if (grid_x.size() < cells || grid_y.size() < cells) {
        if (reason != nullptr) *reason = "UVDoc 网格尺寸异常。";
        return false;
    }

    // 左/上边界取最大值（最靠内），右/下边界取最小值（最靠内）：
    // 只有最内侧的那一条边界也出了画面，才能保证每一行的纸边都被采样到。
    float left_in = grid_x[0], right_in = grid_x[grid_w - 1];
    float top_in = grid_y[0], bottom_in = grid_y[static_cast<size_t>(grid_h - 1) * grid_w];
    for (int row = 0; row < grid_h; ++row) {
        left_in = std::max(left_in, grid_x[static_cast<size_t>(row) * grid_w]);
        right_in = std::min(right_in, grid_x[static_cast<size_t>(row) * grid_w + grid_w - 1]);
    }
    for (int col = 0; col < grid_w; ++col) {
        top_in = std::max(top_in, grid_y[col]);
        bottom_in = std::min(bottom_in, grid_y[static_cast<size_t>(grid_h - 1) * grid_w + col]);
    }

    const float span_x = right_in - left_in;
    const float span_y = bottom_in - top_in;
    if (!(span_x > 0.2f) || !(span_y > 0.2f)
        || !std::isfinite(span_x) || !std::isfinite(span_y)) {
        if (reason != nullptr) *reason = "UVDoc 网格异常（边界覆盖不足），已跳过展平。";
        return false;
    }

    // 模型已经覆盖整幅（span >= 2）时不动它；只有向内收时才放大到整页。
    const float need_x = 2.f / span_x;
    const float need_y = 2.f / span_y;
    if (need_x > 2.f || need_y > 2.f) {
        if (reason != nullptr) *reason = "UVDoc 网格异常（边界收缩过大），已跳过展平。";
        return false;
    }
    *scale_x = span_x < 2.f ? need_x : 1.f;
    *scale_y = span_y < 2.f ? need_y : 1.f;
    *center_x = span_x < 2.f ? (left_in + right_in) * 0.5f : 0.f;
    *center_y = span_y < 2.f ? (top_in + bottom_in) * 0.5f : 0.f;
    return true;
}

bool BuildLayoutInput(const RgbBuffer& image, LayoutInput* out) {
    if (!image.Valid() || out == nullptr) return false;

    // 官方 `inference.yml`：Resize 到 800x800 且 keep_ratio=false —— 横竖各自拉伸，
    // 整张画布都被内容填满（没有补边），NormalizeImage 的 norm_type=none 只做 /255。
    const size_t plane = static_cast<size_t>(kLayoutSide) * kLayoutSide;
    out->side = kLayoutSide;
    out->chw.resize(plane * 3);

    for (int y = 0; y < kLayoutSide; y++) {
        const float sy = (y + 0.5f) * static_cast<float>(image.height) /
                             static_cast<float>(kLayoutSide) - 0.5f;
        for (int x = 0; x < kLayoutSide; x++) {
            const float sx = (x + 0.5f) * static_cast<float>(image.width) /
                                 static_cast<float>(kLayoutSide) - 0.5f;
            uint8_t rgb[3] = {0, 0, 0};
            SampleRgb(image, sx, sy, rgb);
            const size_t index = static_cast<size_t>(y) * kLayoutSide + x;
            for (int c = 0; c < 3; c++) {
                out->chw[c * plane + index] = static_cast<float>(rgb[c]) * kLayoutInputScale;
            }
        }
    }
    return true;
}

RgbBuffer CropRgb(const RgbBuffer& image, const Rect& box, float expand_ratio) {
    RgbBuffer out;
    if (!image.Valid()) return out;

    const float dx = std::max(1.f, box.Width() * expand_ratio);
    const float dy = std::max(1.f, box.Height() * expand_ratio);
    const int x1 = Clampi(static_cast<int>(std::floor(box.x1 - dx)), 0, image.width);
    const int y1 = Clampi(static_cast<int>(std::floor(box.y1 - dy)), 0, image.height);
    const int x2 = Clampi(static_cast<int>(std::ceil(box.x2 + dx)), 0, image.width);
    const int y2 = Clampi(static_cast<int>(std::ceil(box.y2 + dy)), 0, image.height);
    const int width = x2 - x1;
    const int height = y2 - y1;
    if (width < 4 || height < 4) return out;

    out.width = width;
    out.height = height;
    out.pixels.resize(static_cast<size_t>(width) * height * 3);
    for (int y = 0; y < height; y++) {
        const uint8_t* source = image.pixels.data() +
            (static_cast<size_t>(y1 + y) * image.width + x1) * 3;
        std::copy_n(source, static_cast<size_t>(width) * 3,
                    out.pixels.data() + static_cast<size_t>(y) * width * 3);
    }
    return out;
}

RgbBuffer LimitPixels(const RgbBuffer& image, int max_pixels) {
    if (!image.Valid()) return RgbBuffer{};
    const long long total = static_cast<long long>(image.width) * image.height;
    if (total <= max_pixels) return image;

    const double factor = std::sqrt(static_cast<double>(max_pixels) / static_cast<double>(total));
    const int width = std::max(1, static_cast<int>(std::lround(image.width * factor)));
    const int height = std::max(1, static_cast<int>(std::lround(image.height * factor)));

    RgbBuffer out;
    out.width = width;
    out.height = height;
    out.pixels.resize(static_cast<size_t>(width) * height * 3);
    for (int y = 0; y < height; y++) {
        const float sy = (y + 0.5f) * static_cast<float>(image.height) / static_cast<float>(height) - 0.5f;
        for (int x = 0; x < width; x++) {
            const float sx = (x + 0.5f) * static_cast<float>(image.width) / static_cast<float>(width) - 0.5f;
            SampleRgb(image, sx, sy, out.pixels.data() + (static_cast<size_t>(y) * width + x) * 3);
        }
    }
    return out;
}

// ---------------------------------------------------------------- 版面后处理

namespace {

/// 过滤阶段用的中间表示：标签已映射好、坐标已是原图像素。
///
/// `index` 是**模型输出的原始行号**：V4 的阅读顺序关系矩阵按行号查表，
/// 所以过滤过程可以丢行，但不能重排行号。
struct LayoutCandidate {
    std::string label;
    float score{0};
    Rect box;
    /// V3 是模型给出的顺序编号；V4 在过滤前按官方 D²RO 解码后写入排名（未解码时为 -1）。
    float order_key{0};
    int index{0};
};

/// 阈值 → 伪整页过滤 → 分数排序 → IoU 去重 → 官方 `filter_boxes`。
///
/// 输出保持「分数从高到低」，与官方后处理一致；阅读顺序在这一步之后才分配。
std::vector<LayoutCandidate> FilterCandidates(std::vector<LayoutCandidate> candidates,
                                              int image_width, int image_height,
                                              const LayoutParams& params) {
    const float page_area = static_cast<float>(image_width) * static_cast<float>(image_height);
    const bool portrait = image_height >= image_width;
    const float pseudo_limit = portrait ? params.pseudo_page_portrait : params.pseudo_page_landscape;

    std::vector<LayoutCandidate> viable;
    viable.reserve(candidates.size());
    for (LayoutCandidate& candidate : candidates) {
        if (candidate.score < params.score_threshold) continue;
        // 整页被误判成一张插图时丢弃，否则后续裁块会得到整页图。
        if (candidate.label == "image" && page_area > 0.f &&
            candidate.box.Area() / page_area > pseudo_limit) {
            continue;
        }
        viable.push_back(std::move(candidate));
    }

    std::sort(viable.begin(), viable.end(), [](const LayoutCandidate& a, const LayoutCandidate& b) {
        if (a.score != b.score) return a.score > b.score;
        return a.index < b.index;
    });

    std::vector<LayoutCandidate> kept;
    for (const LayoutCandidate& candidate : viable) {
        if (static_cast<int>(kept.size()) >= params.max_detections) break;
        bool blocked = false;
        for (const LayoutCandidate& other : kept) {
            const float threshold = other.label == candidate.label ? params.same_class_iou
                                                                   : params.cross_class_iou;
            if (IoU(other.box, candidate.box) > threshold) {
                blocked = true;
                break;
            }
        }
        if (!blocked) kept.push_back(candidate);
    }

    // 官方 `filter_boxes`（PaddleX layout_analysis/processors.py）：DETR 不做 NMS，
    // 真正去掉重复框的是这一步 —— 重叠率按**小框面积**算：
    //   · 任一侧是 inline_formula 且 > 0.5 → 丢掉公式框（行内公式被正文框住是常态）；
    //   · 其它 > 0.7 → 丢面积小的那个（table/image/seal/chart 之间除外，避免误删嵌套表格）；
    //   · 边长 < 6 的碎框、`reference` 一律丢。
    // 少了这一步，同一段正文会被拆成「正文 + 一堆行内公式」重复识别，块数比 PC 多、文本还会错位。
    const auto keep_both = [](const std::string& a, const std::string& b) {
        const auto structural = [](const std::string& label) {
            return label == "image" || label == "table" || label == "seal" || label == "chart";
        };
        if (!structural(a) && !structural(b)) return false;
        if (a == b) return false;
        return (a != "table" && b != "table") || (structural(a) && structural(b));
    };

    std::vector<bool> dropped(kept.size(), false);
    for (size_t i = 0; i < kept.size(); i++) {
        if (kept[i].label == "reference" || kept[i].box.Width() < 6.f ||
            kept[i].box.Height() < 6.f) {
            dropped[i] = true;
            continue;
        }
        for (size_t j = i + 1; j < kept.size(); j++) {
            if (dropped[i] || dropped[j]) continue;
            const float ratio = OverlapRatioSmall(kept[i].box, kept[j].box);
            const bool formula_i = kept[i].label == "inline_formula";
            const bool formula_j = kept[j].label == "inline_formula";
            if ((formula_i || formula_j) && ratio > 0.5f) {
                if (formula_i) dropped[i] = true;
                if (formula_j) dropped[j] = true;
                continue;
            }
            if (ratio <= 0.7f) continue;
            if (keep_both(kept[i].label, kept[j].label)) continue;
            if (kept[i].box.Area() >= kept[j].box.Area()) {
                dropped[j] = true;
            } else {
                dropped[i] = true;
            }
        }
    }

    std::vector<LayoutCandidate> filtered;
    filtered.reserve(kept.size());
    for (size_t i = 0; i < kept.size(); i++) {
        if (!dropped[i]) filtered.push_back(kept[i]);
    }
    return filtered;
}

/// 分配阅读顺序并组装块。
///
/// 顺序来源按优先级：V4 已解码排名 → V3 `order_key` → 几何（上→下、左→右）。
/// 编号只发给「参与阅读顺序」的标签；`IsSkipOrder` 的（页眉/页脚/插图/表格等）
/// 保持 -1 并垫后，与官方 `SKIP_ORDER_LABELS` 的语义一致。
std::vector<Block> AssembleBlocks(const std::vector<LayoutCandidate>& kept, bool quad) {
    const size_t count = kept.size();
    std::vector<Block> result;
    result.reserve(count);
    if (count == 0) return result;

    std::vector<int> sequence;   // 参与排序的下标，按阅读顺序排列
    sequence.reserve(count);

    bool quad_has_order = false;
    if (quad) {
        for (const LayoutCandidate& candidate : kept) {
            if (candidate.order_key >= 0.f) {
                quad_has_order = true;
                break;
            }
        }
    }

    if (quad_has_order) {
        // 官方在 NMS 之前用 qi/关系矩阵算好排名，过滤只丢行、不改名次；
        // 同一 query 命中多个标签时排名相同，用过滤后的顺序（分数高者在前）稳定打破平局。
        sequence.resize(count);
        for (size_t i = 0; i < count; i++) sequence[i] = static_cast<int>(i);
        std::stable_sort(sequence.begin(), sequence.end(), [&](int a, int b) {
            return kept[static_cast<size_t>(a)].order_key <
                   kept[static_cast<size_t>(b)].order_key;
        });
    } else {
        // V4 没有可用关系矩阵：按几何顺序（上→下、左→右）兜底，绝不能退化成按分数排。
        // V3：模型直接给了 order_key（越大越靠后）；缺编号的垫后。
        for (size_t i = 0; i < count; i++) {
            if (!IsSkipOrder(kept[i].label)) sequence.push_back(static_cast<int>(i));
        }
        std::sort(sequence.begin(), sequence.end(), [&](int a, int b) {
            const LayoutCandidate& left = kept[static_cast<size_t>(a)];
            const LayoutCandidate& right = kept[static_cast<size_t>(b)];
            if (quad) {
                if (left.box.y1 != right.box.y1) return left.box.y1 < right.box.y1;
                if (left.box.x1 != right.box.x1) return left.box.x1 < right.box.x1;
                return a < b;
            }
            if (left.order_key != right.order_key) return left.order_key < right.order_key;
            if (left.score != right.score) return left.score > right.score;
            return a < b;
        });
    }

    std::vector<int> rank(count, -1);
    int next = 1;
    for (int index : sequence) {
        const size_t at = static_cast<size_t>(index);
        if (!IsSkipOrder(kept[at].label)) rank[at] = next++;
    }

    for (size_t i = 0; i < count; i++) {
        Block block;
        block.label = kept[i].label;
        block.box = kept[i].box;
        block.score = kept[i].score;
        block.order = rank[i];
        result.push_back(std::move(block));
    }

    std::stable_sort(result.begin(), result.end(), [](const Block& a, const Block& b) {
        if (a.order > 0 && b.order > 0) return a.order < b.order;
        if (a.order > 0) return true;
        if (b.order > 0) return false;
        if (a.box.y1 != b.box.y1) return a.box.y1 < b.box.y1;
        return a.box.x1 < b.box.x1;
    });
    return result;
}

/// 模型输出的 class_id → 标签名（越界一律当正文，绝不让一行脏数据丢掉整页）。
std::string LabelOf(float raw_class_id) {
    int class_id = static_cast<int>(std::lround(raw_class_id));
    if (class_id < 0 || class_id >= static_cast<int>(kLabels.size())) class_id = 22;  // text
    return kLabels[static_cast<size_t>(class_id)];
}

}  // namespace

std::vector<Block> DecodeLayout(const float* rows, int row_count,
                                int image_width, int image_height, const LayoutParams& params) {
    if (rows == nullptr || row_count <= 0) return {};

    std::vector<LayoutCandidate> candidates;
    candidates.reserve(static_cast<size_t>(row_count));
    for (int i = 0; i < row_count; i++) {
        const float* row = rows + static_cast<size_t>(i) * 7;
        // 模型图内已经按 im_shape 把框反算回原图像素，这里只做裁剪，不能再除任何缩放比。
        LayoutCandidate candidate;
        candidate.label = LabelOf(row[0]);
        candidate.score = row[1];
        candidate.box.x1 = Clampf(std::min(row[2], row[4]), 0.f, static_cast<float>(image_width));
        candidate.box.y1 = Clampf(std::min(row[3], row[5]), 0.f, static_cast<float>(image_height));
        candidate.box.x2 = Clampf(std::max(row[2], row[4]), 0.f, static_cast<float>(image_width));
        candidate.box.y2 = Clampf(std::max(row[3], row[5]), 0.f, static_cast<float>(image_height));
        candidate.order_key = row[6];
        candidate.index = i;
        if (candidate.box.Width() < 2.f || candidate.box.Height() < 2.f) continue;
        candidates.push_back(std::move(candidate));
    }

    return AssembleBlocks(FilterCandidates(std::move(candidates), image_width, image_height, params),
                          false);
}

std::vector<Block> DecodeLayoutQuad(const float* rows, int row_count,
                                    int image_width, int image_height,
                                    const LayoutParams& params, const LayoutOrder* order) {
    if (rows == nullptr || row_count <= 0) return {};

    std::vector<LayoutCandidate> candidates;
    candidates.reserve(static_cast<size_t>(row_count));
    for (int i = 0; i < row_count; i++) {
        const float* row = rows + static_cast<size_t>(i) * 10;
        LayoutCandidate candidate;
        candidate.label = LabelOf(row[0]);
        candidate.score = row[1];
        // 四点（左上→右上→右下→左下）的轴对齐外接矩形：裁块只认矩形，
        // 四边形本身仍保证框贴着倾斜/弯曲的元素，不会把邻行带进来。
        float x1 = row[2];
        float y1 = row[3];
        float x2 = row[2];
        float y2 = row[3];
        for (int corner = 1; corner < 4; corner++) {
            const float x = row[2 + corner * 2];
            const float y = row[3 + corner * 2];
            x1 = std::min(x1, x);
            y1 = std::min(y1, y);
            x2 = std::max(x2, x);
            y2 = std::max(y2, y);
        }
        candidate.box.x1 = Clampf(x1, 0.f, static_cast<float>(image_width));
        candidate.box.y1 = Clampf(y1, 0.f, static_cast<float>(image_height));
        candidate.box.x2 = Clampf(x2, 0.f, static_cast<float>(image_width));
        candidate.box.y2 = Clampf(y2, 0.f, static_cast<float>(image_height));
        candidate.order_key = -1.f;
        candidate.index = i;
        if (candidate.box.Width() < 2.f || candidate.box.Height() < 2.f) continue;
        candidates.push_back(std::move(candidate));
    }

    // 官方顺序：先按分数阈值留下候选，在 NMS / 伪框过滤之前用 qi + 关系矩阵解码；
    // 后续过滤只丢行，排名跟着候选一起保留。若在过滤后的子集上重算，排名会与官方漂移。
    std::vector<LayoutCandidate> thresholded;
    thresholded.reserve(candidates.size());
    for (const LayoutCandidate& candidate : candidates) {
        if (candidate.score >= params.score_threshold) thresholded.push_back(candidate);
    }
    if (order != nullptr && order->Valid()) {
        std::vector<int> items;
        items.reserve(thresholded.size());
        for (const LayoutCandidate& candidate : thresholded) items.push_back(candidate.index);
        const std::vector<int> decoded = DecodeReadingOrder(*order, items);
        if (decoded.size() == thresholded.size()) {
            for (size_t i = 0; i < thresholded.size(); i++) {
                thresholded[i].order_key = static_cast<float>(decoded[i]);
            }
        }
    }

    return AssembleBlocks(
        FilterCandidates(std::move(thresholded), image_width, image_height, params), true);
}

namespace {

/// 与 PaddleX `_find_cycle` 同序：从编号最小的未访问节点开始，邻接表按行优先插入顺序，
/// 返回 DFS 首次遇到回边时形成的环。
bool FindCycle(const std::vector<std::vector<int>>& graph, std::vector<int>* cycle) {
    const size_t count = graph.size();
    std::vector<bool> visited(count, false);
    std::vector<bool> on_stack(count, false);
    std::vector<int> path;

    std::function<bool(int)> dfs = [&](int node) -> bool {
        visited[static_cast<size_t>(node)] = true;
        on_stack[static_cast<size_t>(node)] = true;
        path.push_back(node);
        for (int next : graph[static_cast<size_t>(node)]) {
            if (!visited[static_cast<size_t>(next)]) {
                if (dfs(next)) return true;
            } else if (on_stack[static_cast<size_t>(next)]) {
                const auto begin = std::find(path.begin(), path.end(), next);
                if (begin != path.end()) {
                    cycle->assign(begin, path.end());
                    return true;
                }
            }
        }
        path.pop_back();
        on_stack[static_cast<size_t>(node)] = false;
        return false;
    };

    for (size_t node = 0; node < count; node++) {
        if (!visited[node] && dfs(static_cast<int>(node))) return true;
    }
    return false;
}

/// 唯一 query 子图上的官方 `_get_order_single_image`：
/// ROOR 阈值化 → 贪心消环 → 连通分量 → sigmoid/Borda 拓扑排序 → 分量按平均票数升序。
std::vector<int> DecodeUniqueReadingOrder(const std::vector<float>& roor,
                                          const std::vector<float>& rel,
                                          size_t count) {
    if (count <= 1) return std::vector<int>(count, 0);

    // ① `roor > 0` 建边；对角线不参与。std::map 的键序与官方 row-major 插入顺序一致。
    std::map<std::pair<int, int>, float> edges;
    for (size_t from = 0; from < count; from++) {
        for (size_t to = 0; to < count; to++) {
            if (from == to) continue;
            const float weight = roor[from * count + to];
            if (weight > 0.f) {
                edges[std::make_pair(static_cast<int>(from), static_cast<int>(to))] = weight;
            }
        }
    }

    // ② 逐环删除环上置信度最小的边，直到无环。
    while (true) {
        std::vector<std::vector<int>> graph(count);
        for (const auto& entry : edges) {
            graph[static_cast<size_t>(entry.first.first)].push_back(entry.first.second);
        }
        std::vector<int> cycle;
        if (!FindCycle(graph, &cycle)) break;

        std::pair<int, int> weakest{-1, -1};
        float weakest_weight = std::numeric_limits<float>::infinity();
        for (size_t i = 0; i < cycle.size(); i++) {
            const std::pair<int, int> edge{cycle[i], cycle[(i + 1) % cycle.size()]};
            const auto found = edges.find(edge);
            if (found != edges.end() && found->second < weakest_weight) {
                weakest = edge;
                weakest_weight = found->second;
            }
        }
        if (weakest.first < 0) break;
        edges.erase(weakest);
    }

    // ③ 无向连通分量（按首次出现的根排序，成员升序）。
    std::vector<size_t> parent(count);
    for (size_t i = 0; i < count; i++) parent[i] = i;
    const auto find_root = [&](size_t node) {
        while (parent[node] != node) {
            parent[node] = parent[parent[node]];
            node = parent[node];
        }
        return node;
    };
    for (const auto& entry : edges) {
        const size_t left = find_root(static_cast<size_t>(entry.first.first));
        const size_t right = find_root(static_cast<size_t>(entry.first.second));
        if (left != right) parent[left] = right;
    }

    std::vector<std::vector<int>> components;
    std::map<size_t, size_t> component_of_root;
    for (size_t node = 0; node < count; node++) {
        const size_t root = find_root(node);
        const auto inserted = component_of_root.emplace(root, components.size());
        if (inserted.second) components.emplace_back();
        components[inserted.first->second].push_back(static_cast<int>(node));
    }

    // ④ rel_scores = stable_sigmoid(rel)，对角线清零；节点票数按列求和。
    std::vector<float> rel_scores(count * count, 0.f);
    for (size_t row = 0; row < count; row++) {
        for (size_t col = 0; col < count; col++) {
            if (row == col) continue;
            const float value = rel[row * count + col];
            if (value >= 0.f) {
                rel_scores[row * count + col] = 1.f / (1.f + std::exp(-value));
            } else {
                const float exp_value = std::exp(value);
                rel_scores[row * count + col] = exp_value / (1.f + exp_value);
            }
        }
    }
    std::vector<float> node_votes(count, 0.f);
    for (size_t col = 0; col < count; col++) {
        float total = 0.f;
        for (size_t row = 0; row < count; row++) {
            total += rel_scores[row * count + col];
        }
        node_votes[col] = total;
    }

    // ⑤ 每个分量内 Kahn 拓扑排序；候选多于一个时用局部 rel_scores 投票，平局取小编号。
    std::vector<std::vector<int>> component_sequences(components.size());
    for (size_t ci = 0; ci < components.size(); ci++) {
        const std::vector<int>& members = components[ci];
        if (members.size() == 1) {
            component_sequences[ci] = members;
            continue;
        }

        std::vector<int> sorted_members = members;
        std::sort(sorted_members.begin(), sorted_members.end());
        const size_t local_count = sorted_members.size();
        std::map<int, int> old_to_new;
        for (size_t i = 0; i < local_count; i++) {
            old_to_new[sorted_members[i]] = static_cast<int>(i);
        }

        std::vector<std::vector<int>> graph(local_count);
        std::vector<int> indegree(local_count, 0);
        for (const auto& entry : edges) {
            const auto from = old_to_new.find(entry.first.first);
            const auto to = old_to_new.find(entry.first.second);
            if (from == old_to_new.end() || to == old_to_new.end()) continue;
            graph[static_cast<size_t>(from->second)].push_back(to->second);
            indegree[static_cast<size_t>(to->second)]++;
        }

        std::vector<int> candidates;
        for (size_t i = 0; i < local_count; i++) {
            if (indegree[i] == 0) candidates.push_back(static_cast<int>(i));
        }
        std::vector<int> local_order;
        local_order.reserve(local_count);
        while (!candidates.empty()) {
            int best = -1;
            if (candidates.size() == 1) {
                best = candidates.front();
            } else {
                float best_score = -std::numeric_limits<float>::infinity();
                for (int candidate : candidates) {
                    float score = 0.f;
                    for (int other : candidates) {
                        if (other == candidate) continue;
                        score += rel_scores[
                            static_cast<size_t>(sorted_members[static_cast<size_t>(candidate)]) * count +
                            static_cast<size_t>(sorted_members[static_cast<size_t>(other)])];
                    }
                    if (score > best_score || (score == best_score && (best < 0 || candidate < best))) {
                        best_score = score;
                        best = candidate;
                    }
                }
            }
            candidates.erase(std::find(candidates.begin(), candidates.end(), best));
            local_order.push_back(best);
            for (int next : graph[static_cast<size_t>(best)]) {
                if (--indegree[static_cast<size_t>(next)] == 0) candidates.push_back(next);
            }
        }

        component_sequences[ci].reserve(local_count);
        for (int index : local_order) {
            component_sequences[ci].push_back(
                sorted_members[static_cast<size_t>(index)]);
        }
    }

    // ⑥ 分量按平均节点票数升序；Python 的 sort 稳定，这里同样保留并列分量的发现顺序。
    std::vector<std::pair<float, size_t>> averages;
    averages.reserve(components.size());
    for (size_t ci = 0; ci < components.size(); ci++) {
        float total = 0.f;
        for (int node : components[ci]) total += node_votes[static_cast<size_t>(node)];
        averages.emplace_back(total / static_cast<float>(components[ci].size()), ci);
    }
    std::stable_sort(averages.begin(), averages.end(),
                     [](const auto& left, const auto& right) {
                         return left.first < right.first;
                     });

    std::vector<int> position(count, -1);
    int rank = 0;
    for (const auto& average : averages) {
        for (int node : component_sequences[average.second]) {
            position[static_cast<size_t>(node)] = rank++;
        }
    }
    return position;
}

}  // namespace

std::vector<int> DecodeReadingOrder(const LayoutOrder& order, const std::vector<int>& items) {
    const size_t count = items.size();
    if (count == 0 || !order.Valid()) return {};
    const size_t queries = static_cast<size_t>(order.queries);

    std::vector<int> query_of_item;
    query_of_item.reserve(count);
    for (int item : items) {
        if (item < 0 || static_cast<size_t>(item) >= order.query_index.size()) {
            return {};
        }
        const int query = order.query_index[static_cast<size_t>(item)];
        if (query < 0 || static_cast<size_t>(query) >= queries) return {};
        query_of_item.push_back(query);
    }
    if (count == 1) return {0};

    // 官方 `np.unique(qi, return_inverse=True)`：唯一 query 升序，再取子矩阵。
    std::vector<int> unique_queries = query_of_item;
    std::sort(unique_queries.begin(), unique_queries.end());
    unique_queries.erase(std::unique(unique_queries.begin(), unique_queries.end()),
                         unique_queries.end());
    const size_t unique_count = unique_queries.size();

    std::vector<int> inverse;
    inverse.reserve(count);
    for (int query : query_of_item) {
        const auto found = std::lower_bound(unique_queries.begin(), unique_queries.end(), query);
        inverse.push_back(static_cast<int>(found - unique_queries.begin()));
    }

    std::vector<float> sub_roor(unique_count * unique_count, 0.f);
    std::vector<float> sub_rel(unique_count * unique_count, 0.f);
    for (size_t row = 0; row < unique_count; row++) {
        for (size_t col = 0; col < unique_count; col++) {
            const size_t source =
                static_cast<size_t>(unique_queries[row]) * queries +
                static_cast<size_t>(unique_queries[col]);
            sub_roor[row * unique_count + col] = order.successor[source];
            sub_rel[row * unique_count + col] = order.precedence[source];
        }
    }

    const std::vector<int> unique_positions =
        DecodeUniqueReadingOrder(sub_roor, sub_rel, unique_count);
    if (unique_positions.size() != unique_count) return {};

    std::vector<int> ranks(count, -1);
    for (size_t i = 0; i < count; i++) {
        ranks[i] = unique_positions[static_cast<size_t>(inverse[i])];
    }
    return ranks;
}

// ---------------------------------------------------------------- 标签规则

bool IsSkipOrder(const std::string& label) {
    static const char* kSkip[] = {
        "figure_title", "vision_footnote", "image", "chart", "table",
        "header", "header_image", "footer", "footer_image", "footnote", "aside_text",
    };
    return Contains(kSkip, sizeof(kSkip) / sizeof(kSkip[0]), label);
}

bool IsMarkdownIgnored(const std::string& label) {
    static const char* kIgnore[] = {
        "number", "footnote", "header", "header_image", "footer", "footer_image", "aside_text",
    };
    return Contains(kIgnore, sizeof(kIgnore) / sizeof(kIgnore[0]), label);
}

bool ShouldRecognize(const std::string& label) {
    // 官方 IMAGE_LABELS 不送 VLM；chart / seal 在本预设下关闭识别，退化为插图。
    if (label == "image" || label == "header_image" || label == "footer_image") return false;
    if (label == "chart" && !Preset::kChartRecognition) return false;
    if (label == "seal" && !Preset::kSealRecognition) return false;
    return true;
}

std::string PromptFor(const std::string& label) {
    if (label == "table") return "Table Recognition:";
    if (label == "chart" && Preset::kChartRecognition) return "Chart Recognition:";
    if (label == "seal" && Preset::kSealRecognition) return "Seal Recognition:";
    if (label == "display_formula" || label == "inline_formula") return "Formula Recognition:";
    return "OCR:";
}

std::string RegionType(const std::string& label) {
    if (label == "doc_title") return "heading";
    if (label == "paragraph_title") return "subheading";
    if (label == "header") return "header";
    if (label == "footer") return "footer";
    if (label == "footnote" || label == "vision_footnote") return "footnote";
    if (label == "number") return "page_number";
    if (label == "image" || label == "chart" || label == "header_image" || label == "footer_image") return "image";
    if (label == "figure_title") return "caption";
    if (label == "table") return "table";
    if (label == "seal") return "stamp";
    if (label == "aside_text") return "ignore";
    return "text";
}

// ---------------------------------------------------------------- 输出

std::string RenderMarkdown(const std::vector<Block>& blocks) {
    std::string out;
    for (const Block& block : blocks) {
        if (IsMarkdownIgnored(block.label)) continue;

        if (!block.recognized) {
            // 只有真正的插图类才输出占位图。识别失败的文本块如果也输出 ![]，
            // 会把「文字没识别出来」误报成「这里是一张图」——正是线上看到的现象。
            if (RegionType(block.label) == "image") {
                if (!out.empty()) out += "\n\n";
                out += "![](block-" + std::to_string(block.order > 0 ? block.order : 0) + ")";
            }
            continue;
        }

        const std::string text = Trim(block.text);
        if (text.empty()) continue;
        if (!out.empty()) out += "\n\n";
        if (block.label == "doc_title") {
            out += "# " + SingleLine(text);
        } else if (block.label == "paragraph_title") {
            out += "## " + SingleLine(text);
        } else {
            // 表格（OTSL 原文）、公式（LaTeX）、正文原样保留，禁止折叠换行
            out += text;
        }
    }
    return out;
}

std::string EscapeJson(const std::string& text) {
    std::string out;
    out.reserve(text.size() + 16);
    for (unsigned char ch : text) {
        switch (ch) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (ch < 0x20) {
                    char buffer[8];
                    std::snprintf(buffer, sizeof(buffer), "\\u%04x", ch);
                    out += buffer;
                } else {
                    out += static_cast<char>(ch);   // UTF-8 原样透传
                }
        }
    }
    return out;
}

std::string BlocksToJson(const std::vector<Block>& blocks) {
    std::string out = "[";
    for (size_t i = 0; i < blocks.size(); i++) {
        const Block& block = blocks[i];
        if (i > 0) out += ",";
        out += "{\"label\":\"" + EscapeJson(block.label) + "\"";
        out += ",\"order\":" + std::to_string(block.order);
        out += ",\"score\":" + Number(block.score, 4);
        out += ",\"bbox\":[" + Number(block.box.x1, 1) + "," + Number(block.box.y1, 1) + "," +
               Number(block.box.x2, 1) + "," + Number(block.box.y2, 1) + "]";
        out += ",\"text\":\"" + EscapeJson(block.text) + "\"";
        out += ",\"recognized\":";
        out += block.recognized ? "true" : "false";
        out += ",\"error\":\"" + EscapeJson(block.error) + "\"";
        out += "}";
    }
    out += "]";
    return out;
}

}  // namespace vlcore
