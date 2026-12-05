// 传统 OCR 线的**纯逻辑**部分：预处理尺寸、DB 后处理、CTC 解码、阅读顺序。
//
// 这一层不依赖 ONNX Runtime，桌面单测（tests/test_ocr.cpp）直接覆盖它。
// 所有几何都在「网络输入坐标系」里算完再一次性反算回原图，避免中途多次缩放漂移。
#include "vlcore/ocr.hpp"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <fstream>
#include <limits>
#include <numeric>
#include <sstream>

namespace vlcore {
namespace {

/// 检测网络要求输入宽高是 32 的倍数（DB 的下采样总步长）。
constexpr int kDetRoundTo = 32;
/// 官方 PP-OCR 检测归一化：只做 ImageNet mean/std（与版面模型的「只 /255」不同）。
constexpr float kDetMean[3] = {0.485f, 0.456f, 0.406f};
constexpr float kDetStd[3] = {0.229f, 0.224f, 0.225f};
/// 官方 rec_image_shape 默认 [3, 48, 320]（PP-OCRv5 系列）。
constexpr int kRecHeight = 48;
constexpr int kRecWidth = 320;
constexpr float kRecMean = 0.5f;
constexpr float kRecStd = 0.5f;
/// 单个连通域的最小像素数：更小的是噪点，不进候选框。
constexpr int kMinComponentPixels = 4;
/// 连通域上限：异常概率图（整页全白）时防止退化成 O(N) 个框。
constexpr int kMaxComponents = 3000;

struct Pt {
    float x{0.f};
    float y{0.f};
};

float Cross(const Pt& o, const Pt& a, const Pt& b) {
    return (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x);
}

/// Andrew 单调链凸包（逆时针）。DB 的最小外接矩形只需要凸包顶点。
std::vector<Pt> ConvexHull(std::vector<Pt> points) {
    if (points.size() <= 2) return points;
    std::sort(points.begin(), points.end(), [](const Pt& a, const Pt& b) {
        return a.x != b.x ? a.x < b.x : a.y < b.y;
    });
    std::vector<Pt> hull(points.size() * 2);
    size_t k = 0;
    for (size_t i = 0; i < points.size(); i++) {
        while (k >= 2 && Cross(hull[k - 2], hull[k - 1], points[i]) <= 0.f) k--;
        hull[k++] = points[i];
    }
    for (size_t i = points.size() - 1, t = k + 1; i > 0; i--) {
        while (k >= t && Cross(hull[k - 2], hull[k - 1], points[i - 1]) <= 0.f) k--;
        hull[k++] = points[i - 1];
    }
    hull.resize(k > 0 ? k - 1 : 0);
    return hull;
}

struct RotRect {
    float cx{0.f};
    float cy{0.f};
    float w{0.f};
    float h{0.f};
};

/// 旋转卡壳：遍历凸包每条边作为候选方向，取面积最小的外接矩形。
RotRect MinAreaRect(const std::vector<Pt>& hull) {
    RotRect best;
    if (hull.empty()) return best;
    if (hull.size() == 1) {
        best.cx = hull[0].x;
        best.cy = hull[0].y;
        return best;
    }
    float best_area = std::numeric_limits<float>::max();
    for (size_t i = 0; i < hull.size(); i++) {
        const Pt& a = hull[i];
        const Pt& b = hull[(i + 1) % hull.size()];
        const float dx = b.x - a.x;
        const float dy = b.y - a.y;
        const float len = std::sqrt(dx * dx + dy * dy);
        if (len < 1e-4f) continue;
        const float ux = dx / len;
        const float uy = dy / len;
        float min_u = std::numeric_limits<float>::max();
        float max_u = -std::numeric_limits<float>::max();
        float min_v = min_u;
        float max_v = max_u;
        for (const Pt& p : hull) {
            const float u = p.x * ux + p.y * uy;
            const float v = -p.x * uy + p.y * ux;
            min_u = std::min(min_u, u);
            max_u = std::max(max_u, u);
            min_v = std::min(min_v, v);
            max_v = std::max(max_v, v);
        }
        const float w = max_u - min_u;
        const float h = max_v - min_v;
        const float area = w * h;
        if (area >= best_area) continue;
        best_area = area;
        const float cu = (min_u + max_u) * 0.5f;
        const float cv = (min_v + max_v) * 0.5f;
        // 反变换：p = u*(ux,uy) + v*(-uy,ux)
        best.cx = cu * ux - cv * uy;
        best.cy = cu * uy + cv * ux;
        best.w = w;
        best.h = h;
    }
    return best;
}

/// 按行聚类（y 中心，容差取行高中位数的 0.6 倍），行内按 x1 升序。返回下标分组。
std::vector<std::vector<int>> GroupRows(const std::vector<TextLine>& lines) {
    std::vector<std::vector<int>> rows;
    if (lines.empty()) return rows;

    std::vector<float> heights;
    heights.reserve(lines.size());
    for (const TextLine& line : lines) heights.push_back(std::max(1.f, line.box.Height()));
    std::sort(heights.begin(), heights.end());
    const float median_h = heights[heights.size() / 2];
    const float tolerance = std::max(4.f, median_h * 0.6f);

    std::vector<int> sorted(lines.size());
    std::iota(sorted.begin(), sorted.end(), 0);
    std::sort(sorted.begin(), sorted.end(), [&](int a, int b) {
        const float ca = lines[a].box.y1 + lines[a].box.Height() * 0.5f;
        const float cb = lines[b].box.y1 + lines[b].box.Height() * 0.5f;
        if (std::fabs(ca - cb) > 1e-3f) return ca < cb;
        return lines[a].box.x1 < lines[b].box.x1;
    });

    std::vector<float> centers;
    for (int index : sorted) {
        const float cy = lines[index].box.y1 + lines[index].box.Height() * 0.5f;
        int target = -1;
        for (size_t r = 0; r < centers.size(); r++) {
            if (std::fabs(cy - centers[r]) <= tolerance) {
                target = static_cast<int>(r);
                break;
            }
        }
        if (target < 0) {
            rows.emplace_back();
            centers.push_back(cy);
            target = static_cast<int>(rows.size()) - 1;
        }
        rows[target].push_back(index);
        // 行中心取该行已加入框的 y 中心均值，长行与短行混排时不会越聚越偏。
        float sum = 0.f;
        for (int member : rows[target]) {
            sum += lines[member].box.y1 + lines[member].box.Height() * 0.5f;
        }
        centers[target] = sum / static_cast<float>(rows[target].size());
    }

    for (std::vector<int>& row : rows) {
        std::sort(row.begin(), row.end(), [&](int a, int b) { return lines[a].box.x1 < lines[b].box.x1; });
    }
    return rows;
}

bool IsRtlCodePoint(uint32_t code) {
    return (code >= 0x0590 && code <= 0x05FF) ||   // 希伯来
           (code >= 0x0600 && code <= 0x06FF) ||   // 阿拉伯
           (code >= 0x0700 && code <= 0x074F) ||   // 叙利亚
           (code >= 0x0750 && code <= 0x077F) ||   // 阿拉伯补充
           (code >= 0x08A0 && code <= 0x08FF) ||   // 阿拉伯扩展-A
           (code >= 0xFB50 && code <= 0xFDFF) ||   // 阿拉伯呈现形式-A
           (code >= 0xFE70 && code <= 0xFEFF);     // 阿拉伯呈现形式-B
}

bool IsLatinCodePoint(uint32_t code) {
    return (code >= 'A' && code <= 'Z') || (code >= 'a' && code <= 'z') ||
           (code >= 0x00C0 && code <= 0x024F);
}

}  // namespace

// MARK: - 预处理

bool BuildDetInput(const RgbBuffer& page, const OcrParams& params, DetInput* out) {
    if (out == nullptr || !page.Valid()) return false;

    const int limit = params.det_limit_side_len > 0 ? params.det_limit_side_len : 736;
    const float src_w = static_cast<float>(page.width);
    const float src_h = static_cast<float>(page.height);

    // 官方语义：limit_type=min 时把**短边**拉到 limit（放大），max 时把**长边**压到 limit（缩小）。
    float ratio = 1.f;
    if (params.det_limit_type == 1) {
        const float longest = std::max(src_w, src_h);
        if (longest > static_cast<float>(limit)) ratio = static_cast<float>(limit) / longest;
    } else {
        const float shortest = std::min(src_w, src_h);
        if (shortest < static_cast<float>(limit)) ratio = static_cast<float>(limit) / shortest;
    }

    int resized_w = std::max(1, static_cast<int>(std::lround(src_w * ratio)));
    int resized_h = std::max(1, static_cast<int>(std::lround(src_h * ratio)));
    const int net_w = ((resized_w + kDetRoundTo - 1) / kDetRoundTo) * kDetRoundTo;
    const int net_h = ((resized_h + kDetRoundTo - 1) / kDetRoundTo) * kDetRoundTo;

    out->width = net_w;
    out->height = net_h;
    out->resized_w = resized_w;
    out->resized_h = resized_h;
    out->chw.assign(static_cast<size_t>(3) * net_w * net_h, 0.f);

    const float sx = src_w / static_cast<float>(resized_w);
    const float sy = src_h / static_cast<float>(resized_h);
    const size_t plane = static_cast<size_t>(net_w) * net_h;

    for (int y = 0; y < resized_h; y++) {
        for (int x = 0; x < resized_w; x++) {
            uint8_t rgb[3] = {0, 0, 0};
            // 与 cv2.INTER_LINEAR 的像素中心对齐：src = (dst + 0.5) * scale - 0.5。
            const float sample_x = std::clamp((static_cast<float>(x) + 0.5f) * sx - 0.5f, 0.f, src_w - 1.f);
            const float sample_y = std::clamp((static_cast<float>(y) + 0.5f) * sy - 0.5f, 0.f, src_h - 1.f);
            SampleRgb(page, sample_x, sample_y, rgb);
            const size_t offset = static_cast<size_t>(y) * net_w + x;
            for (int c = 0; c < 3; c++) {
                const float value = static_cast<float>(rgb[c]) / 255.f;
                out->chw[static_cast<size_t>(c) * plane + offset] = (value - kDetMean[c]) / kDetStd[c];
            }
        }
    }
    return true;
}

bool BuildRecInput(const RgbBuffer& crop, RecInput* out) {
    if (out == nullptr || !crop.Valid()) return false;

    const float ratio = static_cast<float>(kRecHeight) / static_cast<float>(crop.height);
    int resized_w = std::max(1, static_cast<int>(std::lround(static_cast<float>(crop.width) * ratio)));
    // 官方 resize_norm_img：宽超过 320 时直接压到 320（会牺牲宽高比），不做二次等比。
    resized_w = std::min(resized_w, kRecWidth);
    out->width = kRecWidth;
    out->height = kRecHeight;
    out->resized_w = resized_w;
    out->chw.assign(static_cast<size_t>(3) * kRecWidth * kRecHeight, 0.f);

    const float sx = static_cast<float>(crop.width) / static_cast<float>(resized_w);
    const float sy = static_cast<float>(crop.height) / static_cast<float>(kRecHeight);
    const size_t plane = static_cast<size_t>(kRecWidth) * kRecHeight;

    for (int y = 0; y < kRecHeight; y++) {
        for (int x = 0; x < resized_w; x++) {
            uint8_t rgb[3] = {0, 0, 0};
            SampleRgb(crop, std::min(static_cast<float>(crop.width) - 1.f, x * sx),
                      std::min(static_cast<float>(crop.height) - 1.f, y * sy), rgb);
            const size_t offset = static_cast<size_t>(y) * kRecWidth + x;
            for (int c = 0; c < 3; c++) {
                const float value = static_cast<float>(rgb[c]) / 255.f;
                out->chw[static_cast<size_t>(c) * plane + offset] = (value - kRecMean) / kRecStd;
            }
        }
    }
    return true;
}

// MARK: - DB 后处理

std::vector<TextLine> DecodeDbBoxes(const float* prob, int width, int height,
                                    const OcrParams& params,
                                    int resized_w, int resized_h, int src_w, int src_h) {
    std::vector<TextLine> lines;
    if (prob == nullptr || width <= 0 || height <= 0) return lines;
    if (resized_w <= 0 || resized_h <= 0 || src_w <= 0 || src_h <= 0) return lines;

    const size_t total = static_cast<size_t>(width) * height;
    std::vector<uint8_t> mask(total, 0);
    for (size_t i = 0; i < total; i++) {
        mask[i] = prob[i] > params.det_thresh ? 1 : 0;
    }

    // use_dilation：官方用 2x2 核膨胀一次，把断裂的笔画连成一条。
    if (params.det_use_dilation) {
        std::vector<uint8_t> dilated = mask;
        for (int y = 0; y < height; y++) {
            for (int x = 0; x < width; x++) {
                if (mask[static_cast<size_t>(y) * width + x] == 0) continue;
                for (int dy = 0; dy < 2; dy++) {
                    for (int dx = 0; dx < 2; dx++) {
                        const int nx = x + dx;
                        const int ny = y + dy;
                        if (nx < width && ny < height) dilated[static_cast<size_t>(ny) * width + nx] = 1;
                    }
                }
            }
        }
        mask.swap(dilated);
    }

    // 8 连通标记（显式栈，避免递归爆栈）。
    std::vector<int32_t> labels(total, -1);
    std::vector<int> stack;
    std::vector<std::vector<Pt>> components;
    components.reserve(64);

    for (int y = 0; y < height; y++) {
        for (int x = 0; x < width; x++) {
            const size_t start = static_cast<size_t>(y) * width + x;
            if (mask[start] == 0 || labels[start] >= 0) continue;
            if (static_cast<int>(components.size()) >= kMaxComponents) break;

            const int label = static_cast<int>(components.size());
            std::vector<Pt> points;
            stack.clear();
            stack.push_back(static_cast<int>(start));
            labels[start] = label;

            while (!stack.empty()) {
                const int current = stack.back();
                stack.pop_back();
                const int cx = current % width;
                const int cy = current / width;
                points.push_back(Pt{static_cast<float>(cx), static_cast<float>(cy)});
                for (int dy = -1; dy <= 1; dy++) {
                    for (int dx = -1; dx <= 1; dx++) {
                        if (dx == 0 && dy == 0) continue;
                        const int nx = cx + dx;
                        const int ny = cy + dy;
                        if (nx < 0 || ny < 0 || nx >= width || ny >= height) continue;
                        const size_t index = static_cast<size_t>(ny) * width + nx;
                        if (mask[index] == 0 || labels[index] >= 0) continue;
                        labels[index] = label;
                        stack.push_back(static_cast<int>(index));
                    }
                }
            }
            components.push_back(std::move(points));
        }
    }

    const float scale_x = static_cast<float>(src_w) / static_cast<float>(resized_w);
    const float scale_y = static_cast<float>(src_h) / static_cast<float>(resized_h);

    for (const std::vector<Pt>& points : components) {
        if (static_cast<int>(points.size()) < kMinComponentPixels) continue;

        float sum = 0.f;
        for (const Pt& point : points) {
            sum += prob[static_cast<size_t>(point.y) * width + static_cast<size_t>(point.x)];
        }
        const float score = sum / static_cast<float>(points.size());
        if (score < params.det_box_thresh) continue;

        const RotRect rect = MinAreaRect(ConvexHull(points));
        if (rect.w < 1.f || rect.h < 1.f) continue;

        // unclip：官方 pyclipper 的等价近似 —— 外扩面积*ratio/周长 的距离。
        const float area = rect.w * rect.h;
        const float perimeter = 2.f * (rect.w + rect.h);
        const float distance = perimeter > 0.f ? area * params.det_unclip_ratio / perimeter : 0.f;
        const float half_w = rect.w * 0.5f + distance;
        const float half_h = rect.h * 0.5f + distance;

        // 端上按轴对齐框裁块识别，这里直接给出外接矩形（旋转框已在 MinAreaRect 里取过方向）。
        const float x1 = std::max(0.f, (rect.cx - half_w) * scale_x);
        const float y1 = std::max(0.f, (rect.cy - half_h) * scale_y);
        const float x2 = std::min(static_cast<float>(src_w), (rect.cx + half_w) * scale_x);
        const float y2 = std::min(static_cast<float>(src_h), (rect.cy + half_h) * scale_y);
        if (x2 - x1 < 3.f || y2 - y1 < 3.f) continue;

        TextLine line;
        line.box = Rect{x1, y1, x2, y2};
        line.score = score;
        lines.push_back(line);
    }

    return lines;
}

// MARK: - CTC 解码

std::string DecodeCtc(const float* logits, int steps, int classes,
                      const std::vector<std::string>& dict, float* score) {
    std::string text;
    if (score != nullptr) *score = 0.f;
    if (logits == nullptr || steps <= 0 || classes <= 0) return text;

    int previous = -1;
    float sum = 0.f;
    for (int step = 0; step < steps; step++) {
        const float* row = logits + static_cast<size_t>(step) * classes;
        int best = 0;
        float best_prob = row[0];
        for (int c = 1; c < classes; c++) {
            if (row[c] > best_prob) {
                best_prob = row[c];
                best = c;
            }
        }
        sum += best_prob;
        if (best == 0) {  // blank
            previous = -1;
            continue;
        }
        if (best == previous) continue;
        previous = best;

        const int index = best - 1;
        if (index >= 0 && index < static_cast<int>(dict.size())) {
            text += dict[static_cast<size_t>(index)];
        } else if (index == static_cast<int>(dict.size())) {
            // use_space_char：字符表末尾多出的那一类就是空格。
            text += ' ';
        }
    }
    if (score != nullptr) *score = steps > 0 ? sum / static_cast<float>(steps) : 0.f;
    return text;
}

// MARK: - 阅读顺序

std::vector<int> OrderTextLines(const std::vector<TextLine>& lines) {
    std::vector<int> order;
    order.reserve(lines.size());
    for (const std::vector<int>& row : GroupRows(lines)) {
        order.insert(order.end(), row.begin(), row.end());
    }
    return order;
}

std::vector<int> ReverseRowsRightToLeft(const std::vector<TextLine>& lines,
                                        const std::vector<int>& order) {
    // 只处理「同一行内」的顺序：行的先后（上 → 下）不变，行内改成右 → 左。
    // 不能直接 reverse 整条序列，否则多栏页面会从最后一栏的开头开始读。
    std::vector<int> result = order;
    const std::vector<std::vector<int>> rows = GroupRows(lines);
    size_t cursor = 0;
    for (const std::vector<int>& row : rows) {
        for (size_t i = 0; i < row.size(); i++) {
            if (cursor + i < result.size()) result[cursor + i] = row[row.size() - 1 - i];
        }
        cursor += row.size();
    }
    return result;
}

float RtlRatio(const std::string& utf8_text) {
    size_t rtl = 0;
    size_t latin = 0;
    for (size_t i = 0; i < utf8_text.size();) {
        const unsigned char byte = static_cast<unsigned char>(utf8_text[i]);
        uint32_t code = byte;
        size_t length = 1;
        if ((byte & 0xE0) == 0xC0) {
            length = 2;
            code = byte & 0x1Fu;
        } else if ((byte & 0xF0) == 0xE0) {
            length = 3;
            code = byte & 0x0Fu;
        } else if ((byte & 0xF8) == 0xF0) {
            length = 4;
            code = byte & 0x07u;
        }
        if (length > 1 && i + length <= utf8_text.size()) {
            for (size_t k = 1; k < length; k++) {
                code = (code << 6) | (static_cast<unsigned char>(utf8_text[i + k]) & 0x3Fu);
            }
        } else {
            length = 1;
        }
        if (IsRtlCodePoint(code)) rtl++;
        else if (IsLatinCodePoint(code)) latin++;
        i += length;
    }
    const size_t letters = rtl + latin;
    if (letters == 0) return 0.f;
    return static_cast<float>(rtl) / static_cast<float>(letters);
}

// MARK: - 字符表

bool LoadRecDict(const std::string& path, std::vector<std::string>* dict, std::string* error) {
    if (dict == nullptr) return false;
    dict->clear();
    std::ifstream stream(path, std::ios::binary);
    if (!stream) {
        if (error != nullptr) *error = "无法读取识别模型字符表：" + path;
        return false;
    }
    std::string line;
    while (std::getline(stream, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (line.empty()) continue;
        dict->push_back(line);
    }
    if (dict->empty()) {
        if (error != nullptr) *error = "识别模型字符表为空：" + path;
        return false;
    }
    return true;
}

}  // namespace vlcore
