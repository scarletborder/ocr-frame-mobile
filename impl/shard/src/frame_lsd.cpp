// 传统 OpenCV LSD 兜底：任何「文档边缘检测」方案连续 2 秒拿不到有效边框时启用。
//
// 为什么是 LSD 而不是 Hough / Canny：
//   · Canny+Hough 需要先调阈值，页边在弱光/阴影下经常整条消失；
//   · LSD 是无参数线段检测器（Grompone von Gioi 2010），对低对比度长直线最稳；
//   · OpenCV 4.x 的 `cv::createLineSegmentDetector` 就在 imgproc 里，不需要 contrib
//     （FLD / EDLines 都在 ximgproc 或第三方库里，端上多一个依赖不值得）。
// 速度上 LSD 比 FLD 慢，但这里只是**兜底**：只在原方案 2 秒没结果时按 2 Hz 跑，够用。
//
// 线段 → 四边形的后处理与 M-LSD 完全一致（src/frame_lines.cpp），所以两条路径的口径
// 不会漂移。OpenCV 是可选依赖：没链接时本文件只剩「不可用」的桩。
#include "vlcore/engines.hpp"

#if defined(VLCORE_WITH_OPENCV)
#define VLCORE_OPENCV_ENABLED 1
#elif !defined(VLCORE_WITHOUT_OPENCV) && \
    (__has_include(<opencv2/imgproc.hpp>) || __has_include(<opencv2/core.hpp>))
#define VLCORE_OPENCV_ENABLED 1
#endif

#if defined(VLCORE_OPENCV_ENABLED)
#include <opencv2/imgproc.hpp>
#endif

#include <algorithm>
#include <cmath>
#include <string>
#include <vector>

#include "vlcore/frame_lines.hpp"

namespace vlcore {
namespace {

/// 兜底画布边长：与 M-LSD 的 512 档对齐，既够看清页边，LSD 也不会太慢。
constexpr int kLsdCanvas = 512;
/// 太短的线段对边框没意义，先丢掉能省一半合并开销。
constexpr float kMinSegmentLength = 12.f;

#if defined(VLCORE_OPENCV_ENABLED)

bool BuildGrayCanvas(const RgbBuffer& image, int side, cv::Mat* out) {
    out->create(side, side, CV_8UC1);
    for (int y = 0; y < side; ++y) {
        const float sy = (y + 0.5f) * image.height / side - 0.5f;
        uint8_t* row = out->ptr<uint8_t>(y);
        for (int x = 0; x < side; ++x) {
            const float sx = (x + 0.5f) * image.width / side - 0.5f;
            uint8_t rgb[3];
            SampleRgb(image, sx, sy, rgb);
            // 与 OpenCV 的 cvtColor(BGR2GRAY) 同系数（0.114 / 0.587 / 0.299）。
            row[x] = static_cast<uint8_t>(
                std::min(255.f, 0.299f * rgb[0] + 0.587f * rgb[1] + 0.114f * rgb[2] + 0.5f));
        }
    }
    return true;
}

#endif

}  // namespace

bool LsdQuadBuilt() {
#if defined(VLCORE_OPENCV_ENABLED)
    return true;
#else
    return false;
#endif
}

bool DetectQuadWithLsd(const RgbBuffer& image, QuadNorm* quad, std::string* error) {
#if !defined(VLCORE_OPENCV_ENABLED)
    (void)image;
    (void)quad;
    if (error != nullptr) {
        *error = "当前构建未链接 OpenCV，传统 LSD 兜底不可用（编译时加 VLCORE_WITH_OPENCV）。";
    }
    return false;
#else
    if (quad == nullptr) {
        if (error != nullptr) *error = "四边形输出为空。";
        return false;
    }
    if (!image.Valid()) {
        if (error != nullptr) *error = "待检测图像为空。";
        return false;
    }

    cv::Mat gray;
    BuildGrayCanvas(image, kLsdCanvas, &gray);

    std::vector<cv::Vec4f> detected;
    try {
        cv::Ptr<cv::LineSegmentDetector> lsd = cv::createLineSegmentDetector(cv::LSD_REFINE_STD);
        if (!lsd) {
            if (error != nullptr) *error = "OpenCV 未提供 LSD 实现。";
            return false;
        }
        lsd->detect(gray, detected);
    } catch (const cv::Exception& exception) {
        if (error != nullptr) *error = std::string("LSD 检测失败：") + exception.what();
        return false;
    }

    std::vector<LineSegment> segments;
    segments.reserve(detected.size());
    for (const auto& line : detected) {
        const float dx = line[2] - line[0];
        const float dy = line[3] - line[1];
        if (std::hypot(dx, dy) < kMinSegmentLength) continue;
        LineSegment segment;
        segment.x0 = line[0];
        segment.y0 = line[1];
        segment.x1 = line[2];
        segment.y1 = line[3];
        segments.push_back(segment);
    }
    if (segments.size() < 4) {
        if (error != nullptr) *error = "LSD 未检出足够长的线段。";
        return false;
    }

    const auto lines = MergeCollinearSegments(segments);
    if (!FitDocumentQuad(lines, kLsdCanvas, quad, error)) return false;
    LogLine(kLogInfo, "LSD 兜底：线段 " + std::to_string(segments.size()) + " 条，合并后 " +
                          std::to_string(lines.size()) + " 条");
    return true;
#endif
}

}  // namespace vlcore
