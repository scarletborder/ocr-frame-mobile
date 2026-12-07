// 线段 → 文档四边形（M-LSD 与 OpenCV LSD 共用）。
//
// 与 `impl/ios/tools/verify_mlsd_onnx.py` 同源：改这里必须同步那份参考实现。
#include "vlcore/frame_lines.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <numeric>
#include <vector>

namespace vlcore {
namespace {

constexpr float kPi = 3.14159265358979323846f;
constexpr float kMergeAngleTol = 3.0f;    // 度
constexpr float kMergeDistTol = 4.0f;     // 画布像素
constexpr int kTopLines = 25;
constexpr float kMinAreaRatio = 0.05f;
constexpr float kMarginRatio = 0.03f;
constexpr float kParallelTol = 20.0f;     // 同族两条线的夹角上限（透视下不严格平行）
constexpr float kOrthoMin = 40.0f;
constexpr float kOrthoMax = 140.0f;
constexpr float kSideAngleTol = 6.0f;
constexpr float kSideDistTol = 3.0f;
constexpr float kRightAngleTol = 60.0f;   // 直角性打分：偏离 90° 超过它就算 0

struct Vec2 {
    float x{0.f};
    float y{0.f};
};

Vec2 operator+(Vec2 a, Vec2 b) { return {a.x + b.x, a.y + b.y}; }
Vec2 operator-(Vec2 a, Vec2 b) { return {a.x - b.x, a.y - b.y}; }
Vec2 operator*(Vec2 a, float s) { return {a.x * s, a.y * s}; }
float Dot(Vec2 a, Vec2 b) { return a.x * b.x + a.y * b.y; }
float Cross(Vec2 a, Vec2 b) { return a.x * b.y - a.y * b.x; }
float Length(Vec2 a) { return std::sqrt(Dot(a, a)); }

struct LineGeom {
    float theta{0.f};  // 0..180 度
    float a{0.f};      // 直线一般式 a*x + b*y = c
    float b{0.f};
    float c{0.f};
};

LineGeom GeometryOf(const LineSegment& s) {
    const float dx = s.x1 - s.x0;
    const float dy = s.y1 - s.y0;
    const float len = std::sqrt(dx * dx + dy * dy) + 1e-6f;
    LineGeom g;
    g.theta = std::fmod(std::atan2(dy, dx) * 180.f / kPi + 180.f, 180.f);
    g.a = dy / len;
    g.b = -dx / len;
    g.c = g.a * s.x0 + g.b * s.y0;
    return g;
}

float AngleBetween(const FrameLine& l1, const FrameLine& l2) {
    const Vec2 d1{l1.x1 - l1.x0, l1.y1 - l1.y0};
    const Vec2 d2{l2.x1 - l2.x0, l2.y1 - l2.y0};
    const float denom = Length(d1) * Length(d2);
    if (denom < 1e-9f) return 90.f;
    float cosine = std::fabs(Dot(d1, d2)) / denom;
    cosine = std::min(1.f, std::max(-1.f, cosine));
    return std::acos(cosine) * 180.f / kPi;
}

/// 两直线交点；近似平行时返回 false（与 Python 版一致：|denom| < 1e-9 视为无交点）。
bool Intersect(const FrameLine& l1, const FrameLine& l2, Vec2* out) {
    const Vec2 p{l1.x0, l1.y0};
    const Vec2 r{l1.x1 - l1.x0, l1.y1 - l1.y0};
    const Vec2 q{l2.x0, l2.y0};
    const Vec2 s{l2.x1 - l2.x0, l2.y1 - l2.y0};
    const float denom = Cross(r, s);
    if (std::fabs(denom) < 1e-9f) return false;
    const float t = Cross(q - p, s) / denom;
    *out = p + r * t;
    return std::isfinite(out->x) && std::isfinite(out->y);
}

float QuadArea(const std::array<Vec2, 4>& quad) {
    float sum = 0.f;
    for (int i = 0; i < 4; ++i) {
        const Vec2& a = quad[i];
        const Vec2& b = quad[(i + 1) % 4];
        sum += a.x * b.y - a.y * b.x;
    }
    return 0.5f * std::fabs(sum);
}

std::array<float, 4> QuadAngles(const std::array<Vec2, 4>& quad) {
    std::array<float, 4> angles{};
    for (int m = 0; m < 4; ++m) {
        const Vec2 v1 = quad[(m + 3) % 4] - quad[m];
        const Vec2 v2 = quad[(m + 1) % 4] - quad[m];
        const float denom = Length(v1) * Length(v2);
        float cosine = denom < 1e-9f ? 0.f : -Dot(v1, v2) / denom;
        cosine = std::min(1.f, std::max(-1.f, cosine));
        angles[m] = std::acos(cosine) * 180.f / kPi;
    }
    return angles;
}

/// 按围绕质心的极角排序，再旋转到「左上角（x+y 最小）」开头，得到 tl/tr/br/bl。
std::array<Vec2, 4> OrderQuad(std::array<Vec2, 4> quad) {
    Vec2 center{0.f, 0.f};
    for (const auto& p : quad) center = center + p;
    center = center * 0.25f;
    std::array<int, 4> order{0, 1, 2, 3};
    std::sort(order.begin(), order.end(), [&](int a, int b) {
        const float ta = std::atan2(quad[a].y - center.y, quad[a].x - center.x);
        const float tb = std::atan2(quad[b].y - center.y, quad[b].x - center.x);
        return ta < tb;
    });
    std::array<Vec2, 4> sorted{quad[order[0]], quad[order[1]], quad[order[2]], quad[order[3]]};
    int start = 0;
    for (int i = 1; i < 4; ++i) {
        if (sorted[i].x + sorted[i].y < sorted[start].x + sorted[start].y) start = i;
    }
    std::array<Vec2, 4> rolled{};
    for (int i = 0; i < 4; ++i) rolled[i] = sorted[(start + i) % 4];
    return rolled;
}

/// 每条边：找平行且贴合的线，得分 = 覆盖比例 / (1 + 2 × 外延比例)。
///
/// 「外延」是关键判别量：文档的边框线止于自己的角点，而背景结构（显示器边框、
/// 桌面边缘、窗口分隔线）会一直延伸出候选四边形 —— 后者应当被扣分。
std::array<float, 4> SideSupport(const std::array<Vec2, 4>& quad,
                                 const std::vector<FrameLine>& lines) {
    std::array<float, 4> supports{0.f, 0.f, 0.f, 0.f};
    const float sin_tol = std::sin(kSideAngleTol * kPi / 180.f);
    for (int m = 0; m < 4; ++m) {
        const Vec2 a = quad[m];
        const Vec2 b = quad[(m + 1) % 4];
        const float length = Length(b - a);
        if (length < 1e-6f) continue;
        const Vec2 u = (b - a) * (1.f / length);
        const Vec2 normal{-u.y, u.x};
        float best = 0.f;
        for (const auto& line : lines) {
            const Vec2 p0{line.x0, line.y0};
            const Vec2 p1{line.x1, line.y1};
            const Vec2 d = p1 - p0;
            const float len = Length(d);
            if (len < 1e-6f) continue;
            const Vec2 du = d * (1.f / len);
            if (std::fabs(std::fabs(Dot(du, u)) - 1.f) > sin_tol) continue;
            if (std::fabs(Dot(p0 - a, normal)) > kSideDistTol) continue;
            const float s0 = Dot(p0 - a, u);
            const float s1 = Dot(p1 - a, u);
            const float lo = std::min(s0, s1);
            const float hi = std::max(s0, s1);
            const float cover = std::max(0.f, std::min(length, hi) - std::max(0.f, lo)) / length;
            const float extend = (std::max(0.f, -lo) + std::max(0.f, hi - length)) / length;
            best = std::max(best, cover / (1.f + 2.f * extend));
        }
        supports[m] = best;
    }
    return supports;
}

}  // namespace

std::vector<FrameLine> MergeCollinearSegments(const std::vector<LineSegment>& segments) {
    const int count = static_cast<int>(segments.size());
    std::vector<FrameLine> merged;
    if (count == 0) return merged;

    std::vector<int> parent(static_cast<size_t>(count));
    std::iota(parent.begin(), parent.end(), 0);
    const auto find = [&parent](int index) {
        int root = index;
        while (parent[static_cast<size_t>(root)] != root) root = parent[static_cast<size_t>(root)];
        while (parent[static_cast<size_t>(index)] != index) {
            const int next = parent[static_cast<size_t>(index)];
            parent[static_cast<size_t>(index)] = root;
            index = next;
        }
        return root;
    };

    std::vector<LineGeom> geom(static_cast<size_t>(count));
    for (int i = 0; i < count; ++i) geom[static_cast<size_t>(i)] = GeometryOf(segments[static_cast<size_t>(i)]);

    for (int i = 0; i < count; ++i) {
        for (int j = i + 1; j < count; ++j) {
            const LineGeom& gi = geom[static_cast<size_t>(i)];
            const LineGeom& gj = geom[static_cast<size_t>(j)];
            const float dtheta = std::fabs(gi.theta - gj.theta);
            if (std::min(dtheta, 180.f - dtheta) > kMergeAngleTol) continue;
            const LineSegment& si = segments[static_cast<size_t>(i)];
            const LineSegment& sj = segments[static_cast<size_t>(j)];
            const float mix = (si.x0 + si.x1) * 0.5f;
            const float miy = (si.y0 + si.y1) * 0.5f;
            const float mjx = (sj.x0 + sj.x1) * 0.5f;
            const float mjy = (sj.y0 + sj.y1) * 0.5f;
            if (std::fabs(gi.a * mjx + gi.b * mjy - gi.c) > kMergeDistTol) continue;
            if (std::fabs(gj.a * mix + gj.b * miy - gj.c) > kMergeDistTol) continue;
            const int ri = find(i);
            const int rj = find(j);
            if (ri != rj) parent[static_cast<size_t>(rj)] = ri;
        }
    }

    std::vector<int> group_of(static_cast<size_t>(count), -1);
    std::vector<std::vector<int>> groups;
    for (int i = 0; i < count; ++i) {
        const int root = find(i);
        if (group_of[static_cast<size_t>(root)] < 0) {
            group_of[static_cast<size_t>(root)] = static_cast<int>(groups.size());
            groups.emplace_back();
        }
        groups[static_cast<size_t>(group_of[static_cast<size_t>(root)])].push_back(i);
    }

    for (const auto& group : groups) {
        // 用协方差主方向做 PCA：端点取所有线段端点在主方向上的投影极值。
        double sx = 0, sy = 0;
        for (int index : group) {
            const LineSegment& s = segments[static_cast<size_t>(index)];
            sx += (s.x0 + s.x1) * 0.5;
            sy += (s.y0 + s.y1) * 0.5;
        }
        const double count2 = static_cast<double>(group.size());
        const double mx = sx / count2;
        const double my = sy / count2;
        double sxx = 0, sxy = 0, syy = 0;
        for (int index : group) {
            const LineSegment& s = segments[static_cast<size_t>(index)];
            for (int endpoint = 0; endpoint < 2; ++endpoint) {
                const double px = (endpoint == 0 ? s.x0 : s.x1) - mx;
                const double py = (endpoint == 0 ? s.y0 : s.y1) - my;
                sxx += px * px;
                sxy += px * py;
                syy += py * py;
            }
        }
        const double theta = 0.5 * std::atan2(2.0 * sxy, sxx - syy);
        const double dx = std::cos(theta);
        const double dy = std::sin(theta);
        double lo = 1e30, hi = -1e30;
        for (int index : group) {
            const LineSegment& s = segments[static_cast<size_t>(index)];
            for (int endpoint = 0; endpoint < 2; ++endpoint) {
                const double px = (endpoint == 0 ? s.x0 : s.x1) - mx;
                const double py = (endpoint == 0 ? s.y0 : s.y1) - my;
                const double proj = px * dx + py * dy;
                lo = std::min(lo, proj);
                hi = std::max(hi, proj);
            }
        }
        if (!(hi > lo)) continue;
        FrameLine line;
        line.x0 = static_cast<float>(mx + dx * lo);
        line.y0 = static_cast<float>(my + dy * lo);
        line.x1 = static_cast<float>(mx + dx * hi);
        line.y1 = static_cast<float>(my + dy * hi);
        line.length = static_cast<float>(hi - lo);
        merged.push_back(line);
    }

    std::stable_sort(merged.begin(), merged.end(),
                     [](const FrameLine& a, const FrameLine& b) { return a.length > b.length; });
    return merged;
}

bool FitDocumentQuad(const std::vector<FrameLine>& lines, int side, QuadNorm* quad, std::string* error) {
    if (quad == nullptr) {
        if (error != nullptr) *error = "四边形输出为空。";
        return false;
    }
    if (side <= 0) {
        if (error != nullptr) *error = "画布尺寸无效。";
        return false;
    }
    const int limit = std::min(static_cast<int>(lines.size()), kTopLines);
    if (limit < 4) {
        if (error != nullptr) *error = "有效线段不足 4 条，无法拟合边框。";
        return false;
    }

    const float size = static_cast<float>(side);
    const float margin = kMarginRatio * size;
    float best_score = -1.f;
    std::array<Vec2, 4> best_quad{};

    for (int i = 0; i < limit; ++i) {
        for (int j = i + 1; j < limit; ++j) {
            for (int k = j + 1; k < limit; ++k) {
                for (int l = k + 1; l < limit; ++l) {
                    const std::array<int, 4> index{i, j, k, l};
                    // 三种两两分组：四边形 = 两组近似平行线的交叉交点。
                    static const int kParts[3][4] = {{0, 1, 2, 3}, {0, 2, 1, 3}, {0, 3, 1, 2}};
                    for (const auto& part : kParts) {
                        const FrameLine& a1 = lines[static_cast<size_t>(index[part[0]])];
                        const FrameLine& a2 = lines[static_cast<size_t>(index[part[1]])];
                        const FrameLine& b1 = lines[static_cast<size_t>(index[part[2]])];
                        const FrameLine& b2 = lines[static_cast<size_t>(index[part[3]])];
                        if (AngleBetween(a1, a2) > kParallelTol) continue;
                        if (AngleBetween(b1, b2) > kParallelTol) continue;
                        const float cross = AngleBetween(a1, b1);
                        if (cross < kOrthoMin || cross > kOrthoMax) continue;

                        std::array<Vec2, 4> corners{};
                        if (!Intersect(a1, b1, &corners[0]) || !Intersect(a1, b2, &corners[1]) ||
                            !Intersect(a2, b2, &corners[2]) || !Intersect(a2, b1, &corners[3])) {
                            continue;
                        }
                        bool inside = true;
                        for (const auto& p : corners) {
                            if (p.x < margin || p.x > size - margin || p.y < margin || p.y > size - margin) {
                                inside = false;
                                break;
                            }
                        }
                        if (!inside) continue;

                        const std::array<Vec2, 4> candidate = OrderQuad(corners);
                        const float area_ratio = QuadArea(candidate) / (size * size);
                        if (area_ratio < kMinAreaRatio) continue;

                        const std::array<float, 4> angles = QuadAngles(candidate);
                        float maximum = 0.f, minimum = 180.f, rightness = 0.f;
                        for (float angle : angles) {
                            maximum = std::max(maximum, angle);
                            minimum = std::min(minimum, angle);
                            rightness += std::max(0.f, 1.f - std::fabs(angle - 90.f) / kRightAngleTol);
                        }
                        if (maximum > 150.f || minimum < 30.f) continue;
                        rightness *= 0.25f;

                        const std::array<float, 4> support = SideSupport(candidate, lines);
                        const float weakest = *std::min_element(support.begin(), support.end());
                        const float score = weakest * rightness * std::sqrt(area_ratio);
                        if (score > best_score) {
                            best_score = score;
                            best_quad = candidate;
                        }
                    }
                }
            }
        }
    }

    if (best_score < 0.f) {
        if (error != nullptr) *error = "线段不足以构成有效边框。";
        return false;
    }
    for (int i = 0; i < 4; ++i) {
        quad->x[i] = best_quad[static_cast<size_t>(i)].x / size;
        quad->y[i] = best_quad[static_cast<size_t>(i)].y / size;
    }
    return true;
}

}  // namespace vlcore
