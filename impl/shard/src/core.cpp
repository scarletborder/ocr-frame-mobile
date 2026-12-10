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

std::vector<Block> DecodeLayout(const float* rows, int row_count,
                                int image_width, int image_height, const LayoutParams& params) {
    std::vector<Block> result;
    if (rows == nullptr || row_count <= 0) return result;

    const float page_area = static_cast<float>(image_width) * static_cast<float>(image_height);
    const bool portrait = image_height >= image_width;
    const float pseudo_limit = portrait ? params.pseudo_page_portrait : params.pseudo_page_landscape;

    struct Candidate {
        std::string label;
        float score{0};
        Rect box;
        float order_key{0};
        int index{0};
    };

    std::vector<Candidate> candidates;
    candidates.reserve(static_cast<size_t>(row_count));
    for (int i = 0; i < row_count; i++) {
        const float* row = rows + static_cast<size_t>(i) * 7;
        const float score = row[1];
        if (score < params.score_threshold) continue;

        int class_id = static_cast<int>(std::lround(row[0]));
        if (class_id < 0 || class_id >= static_cast<int>(kLabels.size())) class_id = 22;  // text

        // 模型图内已经按 im_shape 把框反算回原图像素，这里只做裁剪，不能再除任何缩放比。
        Rect box;
        box.x1 = Clampf(std::min(row[2], row[4]), 0.f, static_cast<float>(image_width));
        box.y1 = Clampf(std::min(row[3], row[5]), 0.f, static_cast<float>(image_height));
        box.x2 = Clampf(std::max(row[2], row[4]), 0.f, static_cast<float>(image_width));
        box.y2 = Clampf(std::max(row[3], row[5]), 0.f, static_cast<float>(image_height));
        if (box.Width() < 2.f || box.Height() < 2.f) continue;

        const std::string label = kLabels[class_id];
        // 整页被误判成一张插图时丢弃，否则后续裁块会得到整页图。
        if (label == "image" && page_area > 0.f && box.Area() / page_area > pseudo_limit) continue;

        candidates.push_back(Candidate{label, score, box, row[6], i});
    }

    std::sort(candidates.begin(), candidates.end(), [](const Candidate& a, const Candidate& b) {
        if (a.score != b.score) return a.score > b.score;
        return a.index < b.index;
    });

    std::vector<Candidate> kept;
    for (const Candidate& candidate : candidates) {
        if (static_cast<int>(kept.size()) >= params.max_detections) break;
        bool blocked = false;
        for (const Candidate& other : kept) {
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
    {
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

        std::vector<Candidate> filtered;
        filtered.reserve(kept.size());
        for (size_t i = 0; i < kept.size(); i++) {
            if (!dropped[i]) filtered.push_back(kept[i]);
        }
        kept.swap(filtered);
    }

    std::vector<int> orderable;
    orderable.reserve(kept.size());
    for (int i = 0; i < static_cast<int>(kept.size()); i++) {
        if (!IsSkipOrder(kept[static_cast<size_t>(i)].label)) orderable.push_back(i);
    }
    std::sort(orderable.begin(), orderable.end(), [&](int a, int b) {
        const Candidate& left = kept[static_cast<size_t>(a)];
        const Candidate& right = kept[static_cast<size_t>(b)];
        if (left.order_key != right.order_key) return left.order_key < right.order_key;
        if (left.score != right.score) return left.score > right.score;
        return a < b;
    });

    std::vector<int> rank(kept.size(), -1);
    for (int i = 0; i < static_cast<int>(orderable.size()); i++) {
        rank[static_cast<size_t>(orderable[static_cast<size_t>(i)])] = i + 1;
    }

    result.reserve(kept.size());
    for (int i = 0; i < static_cast<int>(kept.size()); i++) {
        Block block;
        block.label = kept[static_cast<size_t>(i)].label;
        block.box = kept[static_cast<size_t>(i)].box;
        block.score = kept[static_cast<size_t>(i)].score;
        block.order = rank[static_cast<size_t>(i)];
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
