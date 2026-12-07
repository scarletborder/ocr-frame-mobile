// 文档边缘检测后处理的桌面单测：不需要任何模型。
//   覆盖 MergeCollinearSegments（共线并簇）与 FitDocumentQuad（四边形拟合 + 打分）。
//   M-LSD 与 OpenCV LSD 两条前端口径一致，所以这里锁住的是「两边共用」的那份逻辑。
#include <cmath>
#include <cstdio>
#include <string>
#include <vector>

#include "vlcore/engines.hpp"
#include "vlcore/frame_lines.hpp"

namespace {

int g_failures = 0;

void Expect(bool condition, const std::string& message) {
    if (!condition) {
        std::printf("FAIL: %s\n", message.c_str());
        g_failures++;
    }
}

void ExpectNear(float actual, float expected, float tolerance, const std::string& message) {
    Expect(std::fabs(actual - expected) <= tolerance,
           message + "（actual=" + std::to_string(actual) + " expected=" + std::to_string(expected) + "）");
}

constexpr int kSide = 512;

vlcore::FrameLine MakeLine(float x0, float y0, float x1, float y1) {
    vlcore::FrameLine line;
    line.x0 = x0;
    line.y0 = y0;
    line.x1 = x1;
    line.y1 = y1;
    line.length = std::sqrt((x1 - x0) * (x1 - x0) + (y1 - y0) * (y1 - y0));
    return line;
}

/// 四个角点连成的四条边（tl → tr → br → bl）。
std::vector<vlcore::FrameLine> QuadLines(float tlx, float tly, float trx, float try_,
                                         float brx, float bry, float blx, float bly) {
    return {
        MakeLine(tlx, tly, trx, try_),
        MakeLine(trx, try_, brx, bry),
        MakeLine(brx, bry, blx, bly),
        MakeLine(blx, bly, tlx, tly),
    };
}

void ExpectQuad(const vlcore::QuadNorm& quad, const float expected[8], const std::string& name) {
    for (int i = 0; i < 4; ++i) {
        ExpectNear(quad.x[i], expected[i * 2], 0.01f, name + " 角点 " + std::to_string(i) + " x");
        ExpectNear(quad.y[i], expected[i * 2 + 1], 0.01f, name + " 角点 " + std::to_string(i) + " y");
    }
}

void TestMergeCollinear() {
    std::vector<vlcore::LineSegment> segments = {
        {10.f, 10.f, 50.f, 10.f},   // 与下一条共线
        {60.f, 10.f, 100.f, 10.f},  // 同一条横线，间隔 10 px
        {10.f, 20.f, 10.f, 60.f},   // 竖线，不能并进来
        {10.f, 200.f, 100.f, 200.f},  // 平行但法向距离 190 px，不能并进来
    };
    const auto merged = vlcore::MergeCollinearSegments(segments);
    Expect(merged.size() == 3, "共线合并后应剩 3 条（合并前 4 条）");

    bool found = false;
    for (const auto& line : merged) {
        if (std::fabs(line.y0 - 10.f) > 1.f || std::fabs(line.y1 - 10.f) > 1.f) continue;
        found = true;
        ExpectNear(line.length, 90.f, 1.5f, "合并后的横线长度应覆盖两段端点");
        Expect(std::fabs(std::min(line.x0, line.x1) - 10.f) < 1.f, "合并后的横线起点应是 10");
        Expect(std::fabs(std::max(line.x0, line.x1) - 100.f) < 1.f, "合并后的横线终点应是 100");
    }
    Expect(found, "应能合并出 y=10 的长横线");
    // 按长度降序：最长的在前，FitDocumentQuad 只看前 25 条。
    for (size_t i = 1; i < merged.size(); ++i) {
        Expect(merged[i - 1].length >= merged[i].length, "合并结果按长度降序");
    }
}

void TestFitAxisAlignedRect() {
    const auto lines = QuadLines(128.f, 128.f, 384.f, 128.f, 384.f, 384.f, 128.f, 384.f);
    vlcore::QuadNorm quad;
    std::string error;
    const bool ok = vlcore::FitDocumentQuad(lines, kSide, &quad, &error);
    Expect(ok, "正放矩形应能拟合出四边形：" + error);
    const float expected[8] = {0.25f, 0.25f, 0.75f, 0.25f, 0.75f, 0.75f, 0.25f, 0.75f};
    ExpectQuad(quad, expected, "正放矩形");
}

void TestFitPerspectiveQuad() {
    const auto lines = QuadLines(150.f, 120.f, 400.f, 140.f, 380.f, 400.f, 130.f, 380.f);
    vlcore::QuadNorm quad;
    std::string error;
    const bool ok = vlcore::FitDocumentQuad(lines, kSide, &quad, &error);
    Expect(ok, "透视四边形应能拟合：" + error);
    const float expected[8] = {150.f / kSide, 120.f / kSide, 400.f / kSide, 140.f / kSide,
                               380.f / kSide, 400.f / kSide, 130.f / kSide, 380.f / kSide};
    ExpectQuad(quad, expected, "透视四边形");
    // 顺序约定：tl/tr/br/bl，tl 的 x+y 最小。
    Expect(quad.x[0] + quad.y[0] < quad.x[2] + quad.y[2], "左上角应是 x+y 最小的角");
}

void TestDocumentBeatsBackgroundFrame() {
    // 文档四边线（止于自己的角点）+ 两条贯穿画布的背景横线（显示器边框 / 桌面边缘）。
    // 背景线与文档竖线也能围出一个更大的四边形，但它的边「外延」严重，必须输给文档。
    auto lines = QuadLines(128.f, 128.f, 384.f, 128.f, 384.f, 384.f, 128.f, 384.f);
    lines.push_back(MakeLine(0.f, 64.f, 512.f, 64.f));
    lines.push_back(MakeLine(0.f, 448.f, 512.f, 448.f));

    vlcore::QuadNorm quad;
    std::string error;
    const bool ok = vlcore::FitDocumentQuad(lines, kSide, &quad, &error);
    Expect(ok, "带背景干扰线时应仍能拟合：" + error);
    const float expected[8] = {0.25f, 0.25f, 0.75f, 0.25f, 0.75f, 0.75f, 0.25f, 0.75f};
    ExpectQuad(quad, expected, "文档优先");
}

void TestRejectDegenerate() {
    vlcore::QuadNorm quad;
    std::string error;

    // 不足 4 条线
    std::vector<vlcore::FrameLine> few = {MakeLine(0.f, 10.f, 100.f, 10.f), MakeLine(0.f, 90.f, 100.f, 90.f),
                                          MakeLine(10.f, 0.f, 10.f, 100.f)};
    Expect(!vlcore::FitDocumentQuad(few, kSide, &quad, &error), "3 条线不能拟合");
    Expect(!error.empty(), "失败时必须给出可读原因");

    // 贴边的四边形（角点落在 3% 安全边距之外）必须拒绝：整幅画面不是文档
    const auto border = QuadLines(0.f, 0.f, 512.f, 0.f, 512.f, 512.f, 0.f, 512.f);
    error.clear();
    Expect(!vlcore::FitDocumentQuad(border, kSide, &quad, &error), "贴边四边形应被拒绝");

    // 面积过小（< 5%）必须拒绝
    const auto tiny = QuadLines(200.f, 200.f, 240.f, 200.f, 240.f, 240.f, 200.f, 240.f);
    error.clear();
    Expect(!vlcore::FitDocumentQuad(tiny, kSide, &quad, &error), "过小的四边形应被拒绝");

    // 画布尺寸非法
    error.clear();
    Expect(!vlcore::FitDocumentQuad(tiny, 0, &quad, &error), "画布尺寸为 0 应被拒绝");
}

}  // namespace

int main() {
    TestMergeCollinear();
    TestFitAxisAlignedRect();
    TestFitPerspectiveQuad();
    TestDocumentBeatsBackgroundFrame();
    TestRejectDegenerate();

    if (g_failures == 0) {
        std::printf("PASS: 文档边缘检测后处理用例全部通过\n");
        return 0;
    }
    std::printf("FAILED: %d 个断言失败\n", g_failures);
    return 1;
}
