// 页面级几何归一化（VL 线缺失的「层 ②」）。
//
// 为什么要有这一层：版面模型只出**块级**轴对齐矩形，VLM 拿到的也是整块裁剪。
// 拍歪的页面里有三件事会同时坏掉 ——
//   1. 版面框歪着裁进邻行与背景，VLM 只能硬猜；
//   2. 倾斜让同一行被切碎成多个 text 块；
//   3. 透视让块内文字梯形化，识别率明显低于传统线（行级 minAreaRect + 逐行旋转裁剪）。
// 先把整页变成「文字行水平、页面铺正」的规则图像，上面三个问题同时缓解；
// 剩下真正弯折的页才需要四边形裁剪或去弯折模型（后续层）。
//
// 全部实现是纯 C++17，不依赖 OpenCV / 推理库，桌面可直接单测。
// 算法参照 impl/ocr_core/stages/preprocess.py 的 estimate_skew / border_bounds 思路，
// 但服务端没有页面级最大四边形检测（那边只有行级四点 warp），所以这里是新增实现。
#pragma once

#include <string>
#include <vector>

#include "vlcore/core.hpp"

namespace vlcore {

class OrientationEngine;

/// 图像平面上的点（原图或归一化图像素坐标）。
struct Point2f {
    float x{0};
    float y{0};
};

/// 文档四边形，顺序固定：**左上 → 右上 → 右下 → 左下**（逆时针绕行）。
struct Quad {
    Point2f p[4];
};

struct GeometryParams {
    /// 整页方向分类（需要 OrientationEngine；未加载时自动跳过）。
    bool enable_orientation{true};
    /// 最大四边形检测 + 透视矫正。
    bool enable_rectify{true};
    /// 残余倾角精修（投影法）。
    bool enable_deskew{true};

    /// 四边形面积 / 页面面积 的下限：低于它视为「没找到纸张」，不做透视。
    /// 0.30 是保守值——宁可少校正，也不能把内容裁掉。
    float min_doc_area_ratio{0.30f};
    /// 倾角搜索范围（度）。超过 ±8° 的整页旋转由方向分类/人工重拍处理。
    float max_skew_degrees{8.f};
    float skew_step_degrees{0.25f};
    /// 残余倾角小于该值不旋转，避免对扫描件做无谓重采样。
    float skip_below_degrees{0.3f};

    /// 检测/倾角估计的工作图长边（只影响分析，不影响输出分辨率）。
    int work_side{720};
    /// 归一化输出长边上限（内存与耗时护栏；块级 VLM 输入另有 1M 像素上限）。
    int max_output_side{3200};
};

struct GeometryResult {
    /// 归一化后的页面。**只有 transformed=true 时才填充**（不为 true 时这里是空缓冲，
    /// 调用方直接用输入图像即可）—— 这样扫描件走的是零拷贝、零重采样路径。
    RgbBuffer image;
    /// 归一化页面的尺寸。无论是否做过变换都有效（版面 / 块框都用这个坐标系）。
    int width{0};
    int height{0};
    /// 是否真的动过像素。false 时归一化页面就是输入原图（尺寸与宽高字段一致）。
    bool transformed{false};
    /// 方向分类给出的**逆时针**修正角（0 / 90 / 180 / 270）。
    /// 语义与 PaddleX `doc_preprocessor` 一致：`rotate_image(img, label)` 用
    /// `cv2.getRotationMatrix2D`（正角 = 逆时针），等价 `np.rot90(img, label/90)`。
    int orientation_degrees{0};
    /// 实际用于矫正的残余倾角（度，顺时针为正；矫正时反向旋转同样的角度）。
    float skew_degrees{0};
    /// 是否做了透视矫正。
    bool rectified{false};
    /// 原图（方向矫正之后）坐标系下的文档四边形，rectified=true 时有意义。
    Quad quad{};
    /// 人话说明，直接进日志与结果 JSON。
    std::string note;
};

/// 整页几何归一化：方向 → 透视 → 倾角。
///
/// 任何一步置信度不足都会**安全跳过**并原样返回：这一层的目标是提升识别率，
/// 不是为了「看起来正」而牺牲内容。orientation 可以传 nullptr（未加载该模型）。
///
/// 返回 false 只在输入图像无效时发生。
bool NormalizePage(const RgbBuffer& page, const GeometryParams& params, OrientationEngine* orientation,
                   GeometryResult* out);

/// **逆时针**旋转 90 的整数倍（方向分类结果落地用）。deg=0 时原样返回。
///
/// 方向必须与 PaddleX 一致（正角 = 逆时针）：`impl/ocr_core/stages/preprocess.py`
/// 的 `resolve_page_orientation` 明确按 CCW 解释 doc_ori 的 label，并用
/// `np.rot90(img, label/90)` 落地。写成顺时针会把 90 与 270 对调，等于主动把页面转歪。
RgbBuffer RotateOrthogonal(const RgbBuffer& image, int counter_clockwise_degrees);

/// 只做文档四边形检测（供单测 / 调试）。失败返回 false。
bool DetectDocumentQuad(const RgbBuffer& page, const GeometryParams& params, Quad* out);

/// 投影法估计残余倾角（度，顺时针为正 = 文字行向右下滑）。
///
/// 做法与服务端 `ocr_core/stages/preprocess.py::estimate_skew` 同源：
/// 缩图 → Otsu → 每个候选角度把墨迹点投影到行方向 → 行投影方差最大者即最正。
/// confidence 可传 nullptr；边界解（贴住搜索范围）视为不可信，返回 0。
float EstimateSkewDegrees(const RgbBuffer& page, const GeometryParams& params,
                          float* confidence = nullptr);

/// 把 quadruple（源图四边形）矫正成轴对齐矩形，再叠加 extra_degrees 旋转。
///
/// 输出尺寸取四边形对边长度均值，受 max_output_side 限制；旋转后画布取外接矩形。
/// 落在源图之外的像素填白（拍照时的桌面背景不该变成黑边喂给 VLM）。
RgbBuffer WarpPage(const RgbBuffer& page, const Quad& quad, float extra_degrees,
                   int max_output_side);

/// 整页（整幅图像）对应的四边形，顺序同上。
Quad PageQuad(int width, int height);

}  // namespace vlcore
