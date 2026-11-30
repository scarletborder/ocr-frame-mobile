// 页面级几何归一化实现：方向 → 透视 → 倾角。
//
// 刻意不引入 OpenCV：端上多一个 30MB 级依赖不值得，这一层只需要
// 「灰度缩图 / Otsu / 最大连通域 / 四点单应 / 双线性重采样 / 投影方差」六件事。
#include "vlcore/geometry.hpp"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <limits>
#include <vector>

#include "vlcore/engines.hpp"

namespace vlcore {
namespace {

constexpr float kPi = 3.14159265358979323846f;

float Clampf(float value, float low, float high) {
    return value < low ? low : (value > high ? high : value);
}

std::string Number(float value, int precision) {
    char buffer[32];
    std::snprintf(buffer, sizeof(buffer), "%.*f", precision, static_cast<double>(value));
    return std::string(buffer);
}

// ---------------------------------------------------------------- 3x3 单应

struct Mat3 {
    // 行主序：m[row * 3 + col]
    double m[9]{1, 0, 0, 0, 1, 0, 0, 0, 1};
};

Mat3 Multiply(const Mat3& a, const Mat3& b) {
    Mat3 out;
    for (int row = 0; row < 3; row++) {
        for (int col = 0; col < 3; col++) {
            double sum = 0;
            for (int k = 0; k < 3; k++) sum += a.m[row * 3 + k] * b.m[k * 3 + col];
            out.m[row * 3 + col] = sum;
        }
    }
    return out;
}

bool Invert(const Mat3& in, Mat3* out) {
    const double* m = in.m;
    const double a = m[0], b = m[1], c = m[2];
    const double d = m[3], e = m[4], f = m[5];
    const double g = m[6], h = m[7], i = m[8];
    const double A = e * i - f * h;
    const double B = -(d * i - f * g);
    const double C = d * h - e * g;
    const double det = a * A + b * B + c * C;
    if (std::fabs(det) < 1e-12) return false;
    const double inv = 1.0 / det;
    Mat3 r;
    r.m[0] = A * inv;
    r.m[1] = -(b * i - c * h) * inv;
    r.m[2] = (b * f - c * e) * inv;
    r.m[3] = B * inv;
    r.m[4] = (a * i - c * g) * inv;
    r.m[5] = -(a * f - c * d) * inv;
    r.m[6] = C * inv;
    r.m[7] = -(a * h - b * g) * inv;
    r.m[8] = (a * e - b * d) * inv;
    *out = r;
    return true;
}

void Transform(const Mat3& m, double x, double y, double* ox, double* oy) {
    const double w = m.m[6] * x + m.m[7] * y + m.m[8];
    const double iw = std::fabs(w) < 1e-12 ? 0.0 : 1.0 / w;
    *ox = (m.m[0] * x + m.m[1] * y + m.m[2]) * iw;
    *oy = (m.m[3] * x + m.m[4] * y + m.m[5]) * iw;
}

/// 四点单应（DLT）：求 8 个自由度，使 src[i] → dst[i]。
bool SolveHomography(const Point2f src[4], const Point2f dst[4], Mat3* out) {
    double a[8][9];
    for (int i = 0; i < 4; i++) {
        const double x = src[i].x;
        const double y = src[i].y;
        const double u = dst[i].x;
        const double v = dst[i].y;
        double* even = a[i * 2];
        double* odd = a[i * 2 + 1];
        even[0] = x; even[1] = y; even[2] = 1;
        even[3] = 0; even[4] = 0; even[5] = 0;
        even[6] = -x * u; even[7] = -y * u; even[8] = u;
        odd[0] = 0; odd[1] = 0; odd[2] = 0;
        odd[3] = x; odd[4] = y; odd[5] = 1;
        odd[6] = -x * v; odd[7] = -y * v; odd[8] = v;
    }

    // 带主元的高斯-约当消元（8 元）。
    for (int col = 0; col < 8; col++) {
        int pivot = col;
        for (int row = col + 1; row < 8; row++) {
            if (std::fabs(a[row][col]) > std::fabs(a[pivot][col])) pivot = row;
        }
        if (std::fabs(a[pivot][col]) < 1e-12) return false;
        if (pivot != col) {
            for (int k = 0; k < 9; k++) std::swap(a[col][k], a[pivot][k]);
        }
        const double inv = 1.0 / a[col][col];
        for (int k = col; k < 9; k++) a[col][k] *= inv;
        for (int row = 0; row < 8; row++) {
            if (row == col) continue;
            const double factor = a[row][col];
            if (factor == 0.0) continue;
            for (int k = col; k < 9; k++) a[row][k] -= factor * a[col][k];
        }
    }

    Mat3 h;
    for (int i = 0; i < 8; i++) h.m[i] = a[i][8];
    h.m[8] = 1.0;
    *out = h;
    return true;
}

// ---------------------------------------------------------------- 灰度 / Otsu

struct GrayImage {
    std::vector<uint8_t> data;
    int width{0};
    int height{0};
    /// 工作图像素 → 原图像素 的缩放系数（分别给 x / y，避免非整数比误差）。
    float scale_x{1.f};
    float scale_y{1.f};
};

/// 盒式平均缩图到「长边 ≤ work_side」并转灰度（BT.601 近似）。
GrayImage DownscaleGray(const RgbBuffer& image, int work_side) {
    GrayImage out;
    if (!image.Valid()) return out;

    const int longest = std::max(image.width, image.height);
    double factor = 1.0;
    if (work_side > 0 && longest > work_side) {
        factor = static_cast<double>(work_side) / static_cast<double>(longest);
    }
    out.width = std::max(1, static_cast<int>(std::lround(image.width * factor)));
    out.height = std::max(1, static_cast<int>(std::lround(image.height * factor)));
    out.scale_x = static_cast<float>(image.width) / static_cast<float>(out.width);
    out.scale_y = static_cast<float>(image.height) / static_cast<float>(out.height);
    out.data.resize(static_cast<size_t>(out.width) * out.height);

    for (int y = 0; y < out.height; y++) {
        const int y0 = static_cast<int>(static_cast<long long>(y) * image.height / out.height);
        const int y1 = std::max(y0 + 1, static_cast<int>(static_cast<long long>(y + 1) * image.height / out.height));
        for (int x = 0; x < out.width; x++) {
            const int x0 = static_cast<int>(static_cast<long long>(x) * image.width / out.width);
            const int x1 = std::max(x0 + 1, static_cast<int>(static_cast<long long>(x + 1) * image.width / out.width));
            long long sum = 0;
            int count = 0;
            for (int yy = y0; yy < y1; yy++) {
                const uint8_t* row = image.pixels.data() +
                    (static_cast<size_t>(yy) * image.width) * 3;
                for (int xx = x0; xx < x1; xx++) {
                    const uint8_t* pixel = row + static_cast<size_t>(xx) * 3;
                    sum += static_cast<long long>(pixel[0]) * 299 + static_cast<long long>(pixel[1]) * 587 +
                           static_cast<long long>(pixel[2]) * 114;
                    count++;
                }
            }
            out.data[static_cast<size_t>(y) * out.width + x] =
                static_cast<uint8_t>(std::min<long long>(255, sum / std::max(1, count * 1000)));
        }
    }
    return out;
}

int OtsuThreshold(const std::vector<uint8_t>& gray) {
    if (gray.empty()) return 127;
    long long hist[256] = {0};
    for (uint8_t value : gray) hist[value]++;
    const long long total = static_cast<long long>(gray.size());
    double sum = 0;
    for (int i = 0; i < 256; i++) sum += static_cast<double>(i) * hist[i];

    double sum_background = 0;
    long long weight_background = 0;
    double best = -1;
    int threshold = 127;
    for (int t = 0; t < 256; t++) {
        weight_background += hist[t];
        if (weight_background == 0) continue;
        const long long weight_foreground = total - weight_background;
        if (weight_foreground == 0) break;
        sum_background += static_cast<double>(t) * hist[t];
        const double mean_background = sum_background / static_cast<double>(weight_background);
        const double mean_foreground =
            (sum - sum_background) / static_cast<double>(weight_foreground);
        const double delta = mean_background - mean_foreground;
        const double between = static_cast<double>(weight_background) *
                               static_cast<double>(weight_foreground) * delta * delta;
        if (between > best) {
            best = between;
            threshold = t;
        }
    }
    return threshold;
}

double QuadArea(const Quad& quad) {
    double area = 0;
    for (int i = 0; i < 4; i++) {
        const Point2f a = quad.p[i];
        const Point2f b = quad.p[(i + 1) % 4];
        area += static_cast<double>(a.x) * b.y - static_cast<double>(b.x) * a.y;
    }
    return std::fabs(area) * 0.5;
}

float Distance(Point2f a, Point2f b) {
    return std::hypot(a.x - b.x, a.y - b.y);
}

// ---------------------------------------------------------------- 最大亮连通域

struct RegionExtremes {
    long long count{0};
    int min_sum_x{0}, min_sum_y{0};
    int max_sum_x{0}, max_sum_y{0};
    int min_diff_x{0}, min_diff_y{0};
    int max_diff_x{0}, max_diff_y{0};
};

/// 在二值图（value=true 为前景）里找最大 4-连通域，并记录四个极值点。
bool LargestRegion(const GrayImage& gray, uint8_t threshold, bool bright_foreground,
                   RegionExtremes* out) {
    const int width = gray.width;
    const int height = gray.height;
    if (width <= 0 || height <= 0) return false;

    std::vector<uint8_t> visited(static_cast<size_t>(width) * height, 0);
    std::vector<int> stack;
    stack.reserve(1024);

    const auto foreground = [&](size_t index) {
        return bright_foreground ? gray.data[index] > threshold : gray.data[index] <= threshold;
    };
    const auto record = [](RegionExtremes* region, int x, int y) {
        const int sum = x + y;
        const int diff = x - y;
        if (region->count == 0) {
            region->min_sum_x = region->max_sum_x = x;
            region->min_sum_y = region->max_sum_y = y;
            region->min_diff_x = region->max_diff_x = x;
            region->min_diff_y = region->max_diff_y = y;
        } else {
            // min(x+y) = 左上角；max(x+y) = 右下角；max(x-y) = 右上角；min(x-y) = 左下角
            if (sum < region->min_sum_x + region->min_sum_y) {
                region->min_sum_x = x;
                region->min_sum_y = y;
            }
            if (sum > region->max_sum_x + region->max_sum_y) {
                region->max_sum_x = x;
                region->max_sum_y = y;
            }
            if (diff > region->max_diff_x - region->max_diff_y) {
                region->max_diff_x = x;
                region->max_diff_y = y;
            }
            if (diff < region->min_diff_x - region->min_diff_y) {
                region->min_diff_x = x;
                region->min_diff_y = y;
            }
        }
        region->count++;
    };

    long long best_count = 0;
    RegionExtremes best;
    RegionExtremes current;

    for (int start = 0; start < width * height; start++) {
        if (visited[static_cast<size_t>(start)] != 0) continue;
        if (!foreground(static_cast<size_t>(start))) {
            visited[static_cast<size_t>(start)] = 1;
            continue;
        }

        current = RegionExtremes{};
        stack.clear();
        stack.push_back(start);
        visited[static_cast<size_t>(start)] = 1;

        while (!stack.empty()) {
            const int index = stack.back();
            stack.pop_back();
            const int x = index % width;
            const int y = index / width;
            record(&current, x, y);

            const int neighbors[4][2] = {{x - 1, y}, {x + 1, y}, {x, y - 1}, {x, y + 1}};
            for (const auto& neighbor : neighbors) {
                const int nx = neighbor[0];
                const int ny = neighbor[1];
                if (nx < 0 || ny < 0 || nx >= width || ny >= height) continue;
                const size_t nindex = static_cast<size_t>(ny) * width + nx;
                if (visited[nindex] != 0) continue;
                if (!foreground(nindex)) {
                    visited[nindex] = 1;
                    continue;
                }
                visited[nindex] = 1;
                stack.push_back(static_cast<int>(nindex));
            }
        }

        if (current.count > best_count) {
            best_count = current.count;
            best = current;
        }
    }

    if (best_count == 0) return false;
    *out = best;
    return true;
}

/// 页面四角与四边形的最大偏离（按页面对角线的比例）。
float QuadDeviation(const Quad& quad, int width, int height) {
    const Quad page = PageQuad(width, height);
    const float diagonal = std::hypot(static_cast<float>(width), static_cast<float>(height));
    if (diagonal <= 0.f) return 0.f;
    float worst = 0.f;
    for (int i = 0; i < 4; i++) {
        worst = std::max(worst, Distance(quad.p[i], page.p[i]) / diagonal);
    }
    return worst;
}

}  // namespace

Quad PageQuad(int width, int height) {
    Quad quad;
    quad.p[0] = Point2f{0.f, 0.f};
    quad.p[1] = Point2f{static_cast<float>(width), 0.f};
    quad.p[2] = Point2f{static_cast<float>(width), static_cast<float>(height)};
    quad.p[3] = Point2f{0.f, static_cast<float>(height)};
    return quad;
}

bool DetectDocumentQuad(const RgbBuffer& page, const GeometryParams& params, Quad* out) {
    if (!page.Valid() || out == nullptr) return false;

    const GrayImage gray = DownscaleGray(page, params.work_side);
    if (gray.width < 16 || gray.height < 16) return false;

    const int threshold = OtsuThreshold(gray.data);

    // 纸张几乎总是比桌面亮：先在「亮区」里找最大连通域；找不到再试「暗区」，
    // 兼容深色页（扫描反转、黑底文档）。两次都失败就放弃透视。
    for (int pass = 0; pass < 2; pass++) {
        const bool bright = pass == 0;
        RegionExtremes region;
        if (!LargestRegion(gray, static_cast<uint8_t>(threshold), bright, &region)) continue;

        // 前景占比过小 → 亮区只是文字/高光碎片，不是纸张。
        const double ratio =
            static_cast<double>(region.count) / (static_cast<double>(gray.width) * gray.height);
        if (ratio < 0.15) continue;

        Quad quad;
        quad.p[0] = Point2f{static_cast<float>(region.min_sum_x), static_cast<float>(region.min_sum_y)};
        quad.p[1] = Point2f{static_cast<float>(region.max_diff_x), static_cast<float>(region.max_diff_y)};
        quad.p[2] = Point2f{static_cast<float>(region.max_sum_x), static_cast<float>(region.max_sum_y)};
        quad.p[3] = Point2f{static_cast<float>(region.min_diff_x), static_cast<float>(region.min_diff_y)};

        // 极值点可能在四边形退化时重合（同一角两次胜出）。
        bool degenerate = false;
        for (int i = 0; i < 4 && !degenerate; i++) {
            for (int j = i + 1; j < 4; j++) {
                if (Distance(quad.p[i], quad.p[j]) < 8.f) {
                    degenerate = true;
                    break;
                }
            }
        }
        if (degenerate) continue;

        // 工作图坐标 → 原图坐标
        for (Point2f& point : quad.p) {
            point.x *= gray.scale_x;
            point.y *= gray.scale_y;
        }

        const double page_area = static_cast<double>(page.width) * page.height;
        const double area = QuadArea(quad);
        if (page_area <= 0 || area / page_area < params.min_doc_area_ratio) continue;
        if (area / page_area > 1.15) continue;

        // 对边长度不能差太多（身份证长宽比也有 1.6），否则多半是「整幅画布 + 噪声」。
        const float top = Distance(quad.p[0], quad.p[1]);
        const float bottom = Distance(quad.p[3], quad.p[2]);
        const float left = Distance(quad.p[0], quad.p[3]);
        const float right = Distance(quad.p[1], quad.p[2]);
        if (top < 16.f || bottom < 16.f || left < 16.f || right < 16.f) continue;
        const float horizontal = std::max(top, bottom) / std::max(1.f, std::min(top, bottom));
        const float vertical = std::max(left, right) / std::max(1.f, std::min(left, right));
        if (horizontal > 1.6f || vertical > 1.6f) continue;

        *out = quad;
        return true;
    }
    return false;
}

float EstimateSkewDegrees(const RgbBuffer& page, const GeometryParams& params, float* confidence) {
    if (confidence != nullptr) *confidence = 0.f;
    if (!page.Valid()) return 0.f;

    const GrayImage gray = DownscaleGray(page, std::min(params.work_side, 640));
    if (gray.width < 32 || gray.height < 32) return 0.f;

    const int threshold = OtsuThreshold(gray.data);

    // 墨迹点一次性收集（深色为墨），过多时等步长抽样，保证 65 个角度也能在端上跑完。
    std::vector<float> points;
    points.reserve(static_cast<size_t>(gray.width) * gray.height / 4);
    for (int y = 0; y < gray.height; y++) {
        for (int x = 0; x < gray.width; x++) {
            if (gray.data[static_cast<size_t>(y) * gray.width + x] <= threshold) {
                points.push_back(static_cast<float>(x));
                points.push_back(static_cast<float>(y));
            }
        }
    }
    const size_t point_count = points.size() / 2;
    if (point_count < 64) return 0.f;

    const size_t max_points = 60000;
    size_t stride = 1;
    if (point_count > max_points) stride = (point_count + max_points - 1) / max_points;

    const float max_degrees = std::max(0.5f, params.max_skew_degrees);
    const float step = std::max(0.05f, params.skew_step_degrees);
    const int samples = static_cast<int>(std::lround(2.f * max_degrees / step)) + 1;
    if (samples < 3) return 0.f;

    // 行投影的 bin 数：旋转后 y 的范围是 [-(w), h]，居中偏移即可覆盖。
    const int margin = gray.width;
    const int bin_count = gray.height + 2 * margin;
    std::vector<double> bins(static_cast<size_t>(bin_count), 0.0);

    double best_score = -1.0;
    float best_angle = 0.f;
    std::vector<double> scores(static_cast<size_t>(samples), 0.0);

    for (int s = 0; s < samples; s++) {
        const float angle = -max_degrees + step * static_cast<float>(s);
        const float radians = angle * kPi / 180.f;
        const float cos_a = std::cos(radians);
        const float sin_a = std::sin(radians);

        std::fill(bins.begin(), bins.end(), 0.0);
        for (size_t i = 0; i < point_count; i += stride) {
            const float x = points[i * 2];
            const float y = points[i * 2 + 1];
            // 矫正方向：y' = -x·sin + y·cos（文字行水平时最集中）。
            const float projected = -x * sin_a + y * cos_a;
            int bin = static_cast<int>(std::lround(projected)) + margin;
            if (bin < 0) bin = 0;
            if (bin >= bin_count) bin = bin_count - 1;
            bins[static_cast<size_t>(bin)] += 1.0;
        }

        double score = 0.0;
        for (double value : bins) score += value * value;
        scores[static_cast<size_t>(s)] = score;
        if (score > best_score) {
            best_score = score;
            best_angle = angle;
        }
    }

    // 贴住搜索边界 = 真实倾角可能更大，此时宁可不动（由方向分类/重拍处理）。
    if (std::fabs(best_angle) >= max_degrees - step * 1.5f) {
        LogLine(kLogWarn, "倾角估计贴住搜索上限（" + Number(best_angle, 2) + "°），本次不做倾斜矫正");
        return 0.f;
    }

    if (confidence != nullptr) {
        std::vector<double> sorted = scores;
        std::sort(sorted.begin(), sorted.end());
        const double median = sorted[sorted.size() / 2];
        const double contrast = median > 0.0 ? (best_score - median) / median : 0.0;
        *confidence = static_cast<float>(std::min(1.0, contrast * 4.0));
    }
    return best_angle;
}

RgbBuffer RotateOrthogonal(const RgbBuffer& image, int counter_clockwise_degrees) {
    const int degrees = ((counter_clockwise_degrees % 360) + 360) % 360;
    if (!image.Valid() || degrees == 0) return image;

    RgbBuffer out;
    const int w = image.width;
    const int h = image.height;
    out.width = (degrees == 180) ? w : h;
    out.height = (degrees == 180) ? h : w;
    out.pixels.resize(static_cast<size_t>(out.width) * out.height * 3);

    for (int y = 0; y < out.height; y++) {
        for (int x = 0; x < out.width; x++) {
            int sx = 0;
            int sy = 0;
            // 与 np.rot90 同源（逆时针）：out(x,y) 取源图的哪个像素。
            if (degrees == 90) {
                sx = w - 1 - y;
                sy = x;
            } else if (degrees == 180) {
                sx = w - 1 - x;
                sy = h - 1 - y;
            } else {  // 270
                sx = y;
                sy = h - 1 - x;
            }
            const uint8_t* src = image.pixels.data() + (static_cast<size_t>(sy) * w + sx) * 3;
            uint8_t* dst = out.pixels.data() + (static_cast<size_t>(y) * out.width + x) * 3;
            dst[0] = src[0];
            dst[1] = src[1];
            dst[2] = src[2];
        }
    }
    return out;
}

RgbBuffer WarpPage(const RgbBuffer& page, const Quad& quad, float extra_degrees, int max_output_side) {
    RgbBuffer out;
    if (!page.Valid()) return out;

    double rect_width = std::max(Distance(quad.p[0], quad.p[1]), Distance(quad.p[3], quad.p[2]));
    double rect_height = std::max(Distance(quad.p[0], quad.p[3]), Distance(quad.p[1], quad.p[2]));
    if (rect_width < 8.0 || rect_height < 8.0) return out;

    if (max_output_side > 0) {
        const double longest = std::max(rect_width, rect_height);
        if (longest > max_output_side) {
            const double factor = max_output_side / longest;
            rect_width *= factor;
            rect_height *= factor;
        }
    }

    const int grid_w = std::max(8, static_cast<int>(std::lround(rect_width)));
    const int grid_h = std::max(8, static_cast<int>(std::lround(rect_height)));

    const Point2f dst[4] = {{0.f, 0.f},
                            {static_cast<float>(grid_w), 0.f},
                            {static_cast<float>(grid_w), static_cast<float>(grid_h)},
                            {0.f, static_cast<float>(grid_h)}};

    Mat3 src_to_rect;
    if (!SolveHomography(quad.p, dst, &src_to_rect)) return out;
    Mat3 rect_to_src;
    if (!Invert(src_to_rect, &rect_to_src)) return out;

    const double radians = static_cast<double>(extra_degrees) * kPi / 180.0;
    const double cos_a = std::cos(radians);
    const double sin_a = std::sin(radians);
    const double cos_abs = std::fabs(cos_a);
    const double sin_abs = std::fabs(sin_a);

    int out_width = static_cast<int>(std::lround(grid_w * cos_abs + grid_h * sin_abs));
    int out_height = static_cast<int>(std::lround(grid_w * sin_abs + grid_h * cos_abs));
    if (max_output_side > 0) {
        const int longest = std::max(out_width, out_height);
        if (longest > max_output_side) {
            const double factor = static_cast<double>(max_output_side) / longest;
            out_width = std::max(8, static_cast<int>(std::lround(out_width * factor)));
            out_height = std::max(8, static_cast<int>(std::lround(out_height * factor)));
        }
    }

    out.width = out_width;
    out.height = out_height;
    out.pixels.resize(static_cast<size_t>(out_width) * out_height * 3);

    const double rect_cx = grid_w * 0.5;
    const double rect_cy = grid_h * 0.5;
    const double out_cx = out_width * 0.5;
    const double out_cy = out_height * 0.5;

    for (int y = 0; y < out_height; y++) {
        for (int x = 0; x < out_width; x++) {
            // 输出像素 → 以画布中心为原点 → 反向旋转回矫正矩形 → 单应回原图
            const double px = x + 0.5 - out_cx;
            const double py = y + 0.5 - out_cy;
            const double qx = px * cos_a - py * sin_a + rect_cx;
            const double qy = px * sin_a + py * cos_a + rect_cy;
            double sx = 0;
            double sy = 0;
            Transform(rect_to_src, qx, qy, &sx, &sy);

            uint8_t* pixel = out.pixels.data() + (static_cast<size_t>(y) * out_width + x) * 3;
            if (sx < -0.5 || sy < -0.5 || sx > page.width - 0.5 || sy > page.height - 0.5) {
                pixel[0] = pixel[1] = pixel[2] = 255;
            } else {
                SampleRgb(page, static_cast<float>(sx), static_cast<float>(sy), pixel);
            }
        }
    }
    return out;
}

bool NormalizePage(const RgbBuffer& page, const GeometryParams& params, OrientationEngine* orientation,
                   GeometryResult* out) {
    if (out == nullptr || !page.Valid()) return false;

    out->image = RgbBuffer{};
    out->width = page.width;
    out->height = page.height;
    out->transformed = false;
    out->orientation_degrees = 0;
    out->skew_degrees = 0.f;
    out->rectified = false;
    out->quad = PageQuad(page.width, page.height);

    std::string note;

    // ① 方向：倒置/侧放的页面必须先转正，否则后续四边形的「左上角」语义全错。
    const RgbBuffer* work = &page;
    RgbBuffer rotated;
    if (params.enable_orientation && orientation != nullptr) {
        int degrees = 0;
        float confidence = 0.f;
        std::string error;
        if (orientation->Classify(*work, &degrees, &confidence, &error)) {
            if (degrees != 0 && confidence >= 0.6f) {
                rotated = RotateOrthogonal(*work, degrees);
                if (rotated.Valid()) {
                    work = &rotated;
                    out->orientation_degrees = degrees;
                    note += "方向矫正（逆时针 " + std::to_string(degrees) + "°，置信度 " +
                            Number(confidence, 2) + "）";
                }
            } else {
                note += "方向判断为正立";
            }
        } else {
            LogLine(kLogWarn, "方向分类失败，跳过：" + (error.empty() ? std::string("未知原因") : error));
        }
    }

    // ② 倾角：在透视矫正之前估，投影法对透视不敏感，且能省掉第二次全图重采样。
    float skew = 0.f;
    if (params.enable_deskew) {
        float confidence = 0.f;
        const float estimated = EstimateSkewDegrees(*work, params, &confidence);
        if (std::fabs(estimated) >= params.skip_below_degrees) {
            skew = estimated;
            out->skew_degrees = skew;
            if (!note.empty()) note += "，";
            note += "倾角 " + Number(skew, 2) + "°";
        }
    }

    // ③ 透视：只有四边形明显不等于整幅画布时才真正重采样（扫描件零开销）。
    Quad quad = PageQuad(work->width, work->height);
    bool rectify = false;
    if (params.enable_rectify) {
        Quad detected;
        if (DetectDocumentQuad(*work, params, &detected)) {
            const double page_area = static_cast<double>(work->width) * work->height;
            const double area = QuadArea(detected);
            const float deviation = QuadDeviation(detected, work->width, work->height);
            if (page_area > 0 && area / page_area >= params.min_doc_area_ratio && deviation > 0.01f) {
                quad = detected;
                rectify = true;
            }
        }
    }

    const bool need_warp = rectify || std::fabs(skew) >= params.skip_below_degrees;
    if (!need_warp) {
        // 没有变换：镜像尺寸即可。旋转过的页面已经有独立缓冲，交给 image 一起带出去。
        out->width = work->width;
        out->height = work->height;
        if (work == &rotated) {
            out->image = std::move(rotated);
            out->transformed = true;
        }
        out->note = note.empty() ? "页面已正立且水平，未做几何矫正" : note;
        return true;
    }

    RgbBuffer warped = WarpPage(*work, quad, skew, params.max_output_side);
    if (!warped.Valid()) {
        out->width = work->width;
        out->height = work->height;
        if (work == &rotated) {
            out->image = std::move(rotated);
            out->transformed = true;
        }
        out->note = note.empty() ? "几何矫正失败，按原图识别" : note + "，几何矫正失败，按原图识别";
        LogLine(kLogWarn, "几何矫正失败（单应矩阵不可逆或图像过小），按原图继续");
        return true;
    }

    out->image = std::move(warped);
    out->width = out->image.width;
    out->height = out->image.height;
    out->transformed = true;
    out->rectified = rectify;
    out->quad = quad;
    if (rectify) {
        const double page_area = static_cast<double>(work->width) * work->height;
        const double area = QuadArea(quad);
        note += (note.empty() ? "" : "，");
        note += "透视矫正（占页 " + Number(static_cast<float>(area / page_area * 100.0), 0) + "%）";
    }
    out->note = note.empty() ? "几何矫正完成" : note;
    return true;
}

}  // namespace vlcore
