// vlcore 纯逻辑实现：不依赖任何推理库，可在桌面直接编译与单测。
#include "vlcore/core.hpp"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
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
    /// V3 的顺序编号（V4 恒为 0，顺序改由关系矩阵解码）。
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
/// 顺序来源按优先级：V4 关系矩阵 → V3 `order_key` → 几何（上→下、左→右）。
/// 编号只发给「参与阅读顺序」的标签；`IsSkipOrder` 的（页眉/页脚/插图/表格等）
/// 保持 -1 并垫后，与官方 `SKIP_ORDER_LABELS` 的语义一致。
std::vector<Block> AssembleBlocks(const std::vector<LayoutCandidate>& kept,
                                  const LayoutOrder* order, bool quad) {
    const size_t count = kept.size();
    std::vector<Block> result;
    result.reserve(count);
    if (count == 0) return result;

    std::vector<int> sequence;   // 参与排序的下标，按阅读顺序排列
    sequence.reserve(count);

    if (order != nullptr) {
        std::vector<int> items;
        items.reserve(count);
        for (const LayoutCandidate& candidate : kept) items.push_back(candidate.index);
        const std::vector<int> decoded = DecodeReadingOrder(*order, items);
        if (decoded.size() == count) {
            sequence.resize(count);
            for (size_t i = 0; i < count; i++) sequence[i] = static_cast<int>(i);
            std::sort(sequence.begin(), sequence.end(), [&](int a, int b) {
                return decoded[static_cast<size_t>(a)] < decoded[static_cast<size_t>(b)];
            });
        }
    }

    if (sequence.empty()) {
        // V4 没有 order_key：按几何顺序（上→下、左→右）兜底，绝不能退化成按分数排。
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
                          nullptr, false);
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
        candidate.index = i;
        if (candidate.box.Width() < 2.f || candidate.box.Height() < 2.f) continue;
        candidates.push_back(std::move(candidate));
    }

    const LayoutOrder* usable = (order != nullptr && order->Valid()) ? order : nullptr;
    return AssembleBlocks(
        FilterCandidates(std::move(candidates), image_width, image_height, params), usable, true);
}

std::vector<int> DecodeReadingOrder(const LayoutOrder& order, const std::vector<int>& items) {
    const size_t count = items.size();
    if (count == 0 || !order.Valid()) return {};
    const size_t queries = static_cast<size_t>(order.queries);
    for (int item : items) {
        if (item < 0 || static_cast<size_t>(item) >= queries) return {};
    }

    // 下标是 items 里的位置（0…count-1），查表时再映射回模型行号。
    const auto precedes = [&](size_t a, size_t b) {
        return order.precedence[static_cast<size_t>(items[a]) * queries +
                                static_cast<size_t>(items[b])] > 0.f;
    };
    const auto successor = [&](size_t a, size_t b) {
        return order.successor[static_cast<size_t>(items[a]) * queries +
                               static_cast<size_t>(items[b])];
    };

    // ① 后继关系 → 有向边。按分数从强到弱贪心加边，会成环的那条丢掉（官方是
    //    「阈值化后消环」，这里用同一思路的确定性近似：强边优先，弱边让步）。
    struct Edge {
        size_t from;
        size_t to;
        float weight;
    };
    std::vector<Edge> edges;
    for (size_t a = 0; a < count; a++) {
        for (size_t b = 0; b < count; b++) {
            if (a == b) continue;
            const float weight = successor(a, b);
            if (weight > 0.f) edges.push_back(Edge{a, b, weight});
        }
    }
    std::sort(edges.begin(), edges.end(), [](const Edge& left, const Edge& right) {
        if (left.weight != right.weight) return left.weight > right.weight;
        if (left.from != right.from) return left.from < right.from;
        return left.to < right.to;
    });

    std::vector<std::vector<size_t>> next(count);
    const auto reaches = [&](size_t from, size_t to) {
        std::vector<bool> seen(count, false);
        std::vector<size_t> stack{from};
        while (!stack.empty()) {
            const size_t node = stack.back();
            stack.pop_back();
            if (node == to) return true;
            if (seen[node]) continue;
            seen[node] = true;
            for (size_t item : next[node]) stack.push_back(item);
        }
        return false;
    };
    for (const Edge& edge : edges) {
        if (reaches(edge.to, edge.from)) continue;
        next[edge.from].push_back(edge.to);
    }

    // ② 弱连通分量（后继关系只把「紧挨着的」连起来，跨栏/跨区块靠 ④ 的投票衔接）。
    std::vector<size_t> parent(count);
    for (size_t i = 0; i < count; i++) parent[i] = i;
    const auto find_root = [&](size_t node) {
        while (parent[node] != node) {
            parent[node] = parent[parent[node]];
            node = parent[node];
        }
        return node;
    };
    for (size_t a = 0; a < count; a++) {
        for (size_t b : next[a]) {
            const size_t ra = find_root(a);
            const size_t rb = find_root(b);
            if (ra != rb) parent[rb] = ra;
        }
    }

    std::vector<std::vector<size_t>> components;
    std::vector<size_t> component_of(count, static_cast<size_t>(-1));
    for (size_t i = 0; i < count; i++) {
        const size_t root = find_root(i);
        if (component_of[root] == static_cast<size_t>(-1)) {
            component_of[root] = components.size();
            components.emplace_back();
        }
        components[component_of[root]].push_back(i);
    }

    // ③ 分量内拓扑排序。同一层里「被更多人认为在前」的先出（precedence 投票），
    //    完全打平时按输入顺序，保证结果与线程调度无关。
    const auto votes = [&](size_t node, const std::vector<size_t>& members) {
        int total = 0;
        for (size_t other : members) {
            if (other != node && precedes(other, node)) total++;
        }
        return total;
    };

    std::vector<int> indegree(count, 0);
    for (size_t a = 0; a < count; a++) {
        for (size_t b : next[a]) indegree[b]++;
    }

    std::vector<std::vector<size_t>> ordered;
    ordered.reserve(components.size());
    for (const std::vector<size_t>& members : components) {
        std::vector<size_t> ready;
        for (size_t member : members) {
            if (indegree[member] == 0) ready.push_back(member);
        }
        std::vector<bool> done(count, false);
        std::vector<size_t> sequence;
        sequence.reserve(members.size());
        while (!ready.empty()) {
            std::sort(ready.begin(), ready.end(), [&](size_t a, size_t b) {
                const int va = votes(a, members);
                const int vb = votes(b, members);
                if (va != vb) return va < vb;
                return a < b;
            });
            const size_t node = ready.front();
            ready.erase(ready.begin());
            if (done[node]) continue;
            done[node] = true;
            sequence.push_back(node);
            for (size_t following : next[node]) {
                if (done[following]) continue;
                if (--indegree[following] == 0) ready.push_back(following);
            }
        }
        // 兜底：拓扑排不到（理论上不会有）的成员按输入顺序补在后面，绝不少块。
        for (size_t member : members) {
            if (!done[member]) sequence.push_back(member);
        }
        ordered.push_back(std::move(sequence));
    }

    // ④ 分量之间用 precedence 投票：A 里有多少块认为自己在 B 的某块之前，减去反向票数。
    const auto wins = [&](const std::vector<size_t>& a, const std::vector<size_t>& b) {
        int total = 0;
        for (size_t i : a) {
            for (size_t j : b) total += precedes(i, j) ? 1 : -1;
        }
        return total;
    };

    std::vector<int> score(ordered.size(), 0);
    for (size_t i = 0; i < ordered.size(); i++) {
        for (size_t j = 0; j < ordered.size(); j++) {
            if (i == j) continue;
            const int diff = wins(ordered[i], ordered[j]);
            if (diff > 0) score[i] += 1;
            else if (diff < 0) score[i] -= 1;
        }
    }

    std::vector<size_t> component_sequence(ordered.size());
    for (size_t i = 0; i < component_sequence.size(); i++) component_sequence[i] = i;
    std::sort(component_sequence.begin(), component_sequence.end(), [&](size_t a, size_t b) {
        if (score[a] != score[b]) return score[a] > score[b];
        return ordered[a].front() < ordered[b].front();
    });

    std::vector<int> rank(count, -1);
    int next_rank = 0;
    for (size_t component : component_sequence) {
        for (size_t node : ordered[component]) rank[node] = next_rank++;
    }
    return rank;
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
