// 三个推理引擎的抽象。实现由编译开关决定：
//   VLCORE_WITH_ORT    → src/engines/ort_layout.cpp + src/engines/ort_orientation.cpp
//                        （ONNX Runtime C API）
//   VLCORE_WITH_LLAMA  → src/engines/mtmd_vlm.cpp（llama.cpp + libmtmd）
// 未开启时工厂返回 nullptr 并给出可读错误，核心逻辑仍可编译、可单测。
#pragma once

#include <functional>
#include <string>
#include <vector>

#include "vlcore/core.hpp"

namespace vlcore {

class LayoutEngine {
public:
    virtual ~LayoutEngine() = default;

    /// rows 输出 N*7 = [class_id, score, x1, y1, x2, y2, order_key]（坐标已是原图像素）。
    virtual bool Run(const LayoutInput& input, int image_width, int image_height,
                     std::vector<float>* rows, std::string* error) = 0;
};

/// 文档图像方向分类（PP-LCNet_x1_0_doc_ori）：0 / 90 / 180 / 270。
///
/// 版面和 VLM 都对「整页倒过来」无能为力：倒置页的版面块会整体错位，
/// 送进 VLM 的裁剪是倒的，识别会退化成乱码。这一层在几何归一化里最先执行。
class OrientationEngine {
public:
    virtual ~OrientationEngine() = default;

    /// ccw_degrees：把整页**逆时针**旋转多少度才能正立（0/90/180/270）。
    ///
    /// 方向语义与 PaddleX `doc_preprocessor` 一致（正角 = 逆时针）；实现里还要负责
    /// 「黑边裁切后的分类输入」与「低置信时反查对向 90°」这两个已知的 90↔270 误判对策。
    virtual bool Classify(const RgbBuffer& page, int* ccw_degrees, float* confidence,
                          std::string* error) = 0;
};

class VlmEngine {
public:
    virtual ~VlmEngine() = default;

    /// 单张已裁剪块图 + 提示词 → 生成文本（贪心解码）。
    virtual bool Generate(const RgbBuffer& image, const std::string& prompt, int max_tokens,
                          std::string* text, std::string* error) = 0;
};

/// 归一化四角（左上原点，顺序 左上/右上/右下/左下），值域 0..1。
struct QuadNorm {
    float x[4]{0.f, 0.f, 0.f, 0.f};
    float y[4]{0.f, 0.f, 0.f, 0.f};
};

/// 拍摄/选图时的文档四角检测（docaligner-lcnet100）。
class DocAlignerEngine {
public:
    virtual ~DocAlignerEngine() = default;
    virtual bool Detect(const RgbBuffer& image, QuadNorm* quad, std::string* error) = 0;
};

/// 曲面展平（UVDoc_grid）：输出网格 + 双线性 remap。
class UvdocEngine {
public:
    virtual ~UvdocEngine() = default;
    virtual bool Flatten(const RgbBuffer& image, RgbBuffer* out, std::string* error) = 0;
};

/// 图像增强（DocRes）：一个模型 + 不同 prompt 覆盖 appearance / deshadowing / deblurring。
class DocResEngine {
public:
    static constexpr int kMaxSide = 768;
    virtual ~DocResEngine() = default;
    virtual bool UsesCoreML() const { return false; }
    virtual bool Enhance(const RgbBuffer& image, const std::string& task, RgbBuffer* out,
                         std::string* error, const std::function<bool()>& canceled = {}) = 0;
    /// 可选：覆盖分块与内存阈值。tile<=0 表示自动；memory_mb<=0 表示默认。
    virtual void Configure(int tile, int halo, int memory_mb) {
        (void)tile;
        (void)halo;
        (void)memory_mb;
    }
    /// 加载期选项（必须在 Init 之前调用）：推理线程数与是否挂 CoreML EP。
    virtual void SetLoadOptions(int threads, bool use_coreml) {
        (void)threads;
        (void)use_coreml;
    }
};

/// 远程识别回调：平台侧把 (rgb, prompt) 发给自己选择的服务，返回 malloc 的文本（核心负责 free）。
using RemoteRecognizeFn = char* (*)(const uint8_t* rgb, int width, int height,
                                    const char* prompt, void* user, char** error);

LayoutEngine* CreateOrtLayoutEngine(const std::string& model_path, std::string* error);
OrientationEngine* CreateOrtOrientationEngine(const std::string& model_path, std::string* error);
VlmEngine* CreateMtmdEngine(const std::string& model_path, const std::string& mmproj_path,
                            int n_ctx, int n_threads, std::string* error);
DocAlignerEngine* CreateOrtDocAlignerEngine(const std::string& model_path, std::string* error);
UvdocEngine* CreateOrtUvdocEngine(const std::string& model_path, std::string* error);
DocResEngine* CreateOrtDocResEngine(const std::string& model_path, std::string* error);
/// threads<=0 用默认（6）；use_coreml=false 时强制 CPU。
DocResEngine* CreateOrtDocResEngineWithOptions(const std::string& model_path, int threads,
                                               bool use_coreml, std::string* error);

/// 该引擎是否被编译进本次构建（UI 用来区分「没选模型」与「没链接库」）。
bool LayoutEngineBuilt();
bool OrientationEngineBuilt();
bool VlmEngineBuilt();
bool DocAlignerEngineBuilt();
bool UvdocEngineBuilt();
bool DocResEngineBuilt();

}  // namespace vlcore
