// 三阶段编排：几何归一化 → 版面 → 逐块（本地 VLM 或远程回调）→ 按阅读顺序合并 Markdown。
// 与 impl/ocr_core/vl/pipeline.py + adapter.py 的职责一一对应；几何归一化对应服务端
// `ocr_core/stages/preprocess.py` 的文档方向分类 / 倾斜校正（页面级四边形矫正为新增）。
#pragma once

#include <functional>
#include <memory>
#include <string>
#include <vector>

#include "vlcore/core.hpp"
#include "vlcore/engines.hpp"
#include "vlcore/geometry.hpp"

namespace vlcore {

class Pipeline {
public:
    /// orientation 可以为空（未加载方向分类模型时跳过该步）。
    /// profile 决定阶段二用哪一族 VLM、生成多长、是否跳过版面（整页一次生成）。
    Pipeline(std::unique_ptr<LayoutEngine> layout, std::unique_ptr<OrientationEngine> orientation,
             std::unique_ptr<VlmEngine> vlm, VlmProfile profile = VlmProfile{});

    bool has_layout() const { return layout_ != nullptr; }
    /// 整页模式：没装版面模型，或预设里显式跳过版面。
    bool page_mode() const { return layout_ == nullptr || profile_.skip_layout; }
    const VlmProfile& profile() const { return profile_; }
    bool has_orientation() const { return orientation_ != nullptr; }
    bool has_vlm() const { return vlm_ != nullptr || remote_ != nullptr; }

    /// 平台侧注册远程识别回调（例如 llama.cpp server / mlx-vlm 的 OpenAI 兼容接口）。
    void set_remote(RemoteRecognizeFn fn, void* user);

    /// 几何归一化参数（默认全开、保守阈值，见 GeometryParams）。
    void set_geometry_params(const GeometryParams& params) { geometry_ = params; }
    const GeometryParams& geometry_params() const { return geometry_; }

    /// 只做几何归一化（「只做版面」模式也用它，保证坐标与整页识别同源）。
    bool Normalize(const RgbBuffer& page, GeometryResult* geometry) const;

    /// 只做版面分析（**在传入的图像上**跑，几何归一化由 Normalize 单独完成）。
    bool Detect(const RgbBuffer& page, std::vector<Block>* blocks, std::string* error) const;

    /// 单块识别：本地 VLM 或远程回调，二者都没有时返回 false。
    bool Recognize(const RgbBuffer& block_image, const std::string& label,
                   std::string* text, std::string* error);

    /// 整页：几何归一化 → 版面 → 逐块识别 → Markdown。单块失败不拖垮整页。
    ///
    /// geometry 出参回传**实际用于识别的**归一化页面：块框坐标是它的坐标系。
    /// 端上必须拿这张图当展示底图，否则叠加层会与 bbox 错位（原图尺寸还可能被降采样）。
    bool Run(const RgbBuffer& page, const std::function<void(int, int)>& progress,
             std::string* markdown, std::vector<Block>* blocks, double* seconds,
             GeometryResult* geometry, std::string* error, bool scan_prepared = false);

private:
    std::unique_ptr<LayoutEngine> layout_;
    std::unique_ptr<OrientationEngine> orientation_;
    std::unique_ptr<VlmEngine> vlm_;
    RemoteRecognizeFn remote_{nullptr};
    void* remote_user_{nullptr};
    LayoutParams params_;
    GeometryParams geometry_;
    VlmProfile profile_{};
};

}  // namespace vlcore
