// 线段 → 文档四边形的共用后处理。
//
// 两条前端都产出「线段列表」：
//   · M-LSD  ONNX（src/engines/ort_mlsd.cpp）：模型给的位移场解码出的线段；
//   · OpenCV LSD（src/frame_lsd.cpp）：传统线段检测器给的线段。
// 之后的「合并共线 → 两两分组求交 → 打分挑最优四边形」完全一致，所以放在这里，
// 避免两套实现打分口径漂移。
//
// 与 `impl/ios/tools/verify_mlsd_onnx.py` 同源：改这里必须同步那份参考实现。
#pragma once

#include <string>
#include <vector>

#include "vlcore/engines.hpp"

namespace vlcore {

/// 一条检测到的线段（输入像素坐标）。
struct LineSegment {
    float x0{0.f};
    float y0{0.f};
    float x1{0.f};
    float y1{0.f};
};

/// 合并共线线段之后的一条长线。
struct FrameLine {
    float x0{0.f};
    float y0{0.f};
    float x1{0.f};
    float y1{0.f};
    float length{0.f};
};

/// 把共线（夹角 < 3°、法向距离 < 4 px）的线段并成一条，端点取投影极值。
std::vector<FrameLine> MergeCollinearSegments(const std::vector<LineSegment>& segments);

/// 从线段里挑出最像「文档边框」的四边形（归一化 0..1，顺序 tl/tr/br/bl）。
///
/// 所有坐标都必须在同一个 **side × side 的正方形画布**上（M-LSD 的输入就是正方形；
/// OpenCV LSD 那条路径也先把图压成正方形，保证两条前端口径一致）。
///
/// 打分 = min(四边线支撑度) × 直角性 × sqrt(面积占比)：
/// 要求四条边各自都被一条**止于角点**的线支撑（背景结构线会一直延伸出去，被扣分），
/// 因此画面里的显示器边框 / 桌面边缘不会盖过居中的文档。
bool FitDocumentQuad(const std::vector<FrameLine>& lines, int side,
                     QuadNorm* quad, std::string* error);

}  // namespace vlcore
