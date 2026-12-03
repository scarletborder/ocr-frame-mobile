// 扫描前置三引擎的 ONNX Runtime 实现（iOS / Android / 桌面共用）。
//
//   docaligner-lcnet100 : img[1,3,256,256] -> heatmap[1,4,128,128]  四角点 tl/tr/br/bl
//   UVDoc_grid          : image[1,3,720,496] -> grid_2d[1,2,45,31]  归一化 [-1,1] 采样网格
//   docres              : input[1,6,H,W] -> [1,3,8*(H//8),8*(W//8)]  BGR + 3ch prompt
//
// 预处理/后处理契约由 mobile/impl/ios/tools/pipeline_reference.py 在 Windows 上验证过，
// 本文件是同一套约定的 C++ 移植；改这里必须同步那份参考实现。
#include "vlcore/engines.hpp"

#if defined(VLCORE_WITH_ORT)
#define VLCORE_ORT_ENABLED 1
#elif !defined(VLCORE_WITHOUT_ORT) && \
    (__has_include(<onnxruntime/onnxruntime_c_api.h>) || \
     __has_include(<onnxruntime/core/session/onnxruntime_c_api.h>) || \
     __has_include(<onnxruntime_c_api.h>))
#define VLCORE_ORT_ENABLED 1
#endif

#if defined(VLCORE_ORT_ENABLED)
#if defined(_WIN32) && !defined(_MSC_VER)
#undef _stdcall
#define _stdcall
#endif
#if __has_include(<onnxruntime/onnxruntime_c_api.h>)
#include <onnxruntime/onnxruntime_c_api.h>
#elif __has_include(<onnxruntime/core/session/onnxruntime_c_api.h>)
#include <onnxruntime/core/session/onnxruntime_c_api.h>
#else
#include <onnxruntime_c_api.h>
#endif

// CoreML EP：只探测头文件是否存在（判断 xcframework 是否带 CoreML），不直接 include——
// 该头内部用 #include "onnxruntime_c_api.h"，依赖 include 路径布局，在 Xcode 工程里容易失败。
#if defined(__has_include)
#if __has_include(<coreml_provider_factory.h>) || \
    __has_include(<onnxruntime/core/providers/coreml/coreml_provider_factory.h>)
#define VLCORE_HAS_COREML_EP 1
#endif
#endif

#if defined(VLCORE_HAS_COREML_EP) && !defined(VLCORE_WITHOUT_COREML)
// 与 onnxruntime coreml_provider_factory.h 的声明保持一致；只声明、不 include。
extern "C" OrtStatus* ORT_API_CALL OrtSessionOptionsAppendExecutionProvider_CoreML(
    OrtSessionOptions* options, uint32_t coreml_flags);
#endif

#if defined(VLCORE_HAS_COREML_EP) && !defined(COREML_FLAG_ENABLE_ON_SUBGRAPH)
#define COREML_FLAG_ENABLE_ON_SUBGRAPH 0x002
#endif
#endif

#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

#if defined(__APPLE__)
#include <TargetConditionals.h>
#if TARGET_OS_IOS
#include <os/proc.h>
#endif
#endif

#if defined(_WIN32)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#endif

namespace vlcore {
namespace {

void SetError(std::string* error, const std::string& message) {
    if (error != nullptr) *error = message;
}

#if defined(_WIN32)
std::wstring ToOrtPath(const std::string& path) {
    if (path.empty()) return std::wstring();
    const int length = static_cast<int>(path.size());
    const int size = ::MultiByteToWideChar(CP_UTF8, 0, path.c_str(), length, nullptr, 0);
    if (size <= 0) return std::wstring();
    std::wstring wide(static_cast<size_t>(size), L'\0');
    ::MultiByteToWideChar(CP_UTF8, 0, path.c_str(), length, wide.data(), size);
    return wide;
}
#endif

#if defined(VLCORE_ORT_ENABLED)

bool Ok(const OrtApi* api, OrtStatus* status, std::string* error) {
    if (status == nullptr) return true;
    const char* raw = api->GetErrorMessage(status);
    SetError(error, raw != nullptr ? std::string(raw) : std::string("ONNX Runtime 调用失败"));
    api->ReleaseStatus(status);
    return false;
}

/// 外部权重（.onnx.data）缺失或被截断时，ORT 会抛 tensorprotoutils 的原始错误。
/// 这类错误对用户不可读，统一翻译成「重新导入完整模型」。
bool IsExternalDataError(const std::string& message) {
    return message.find("External initializer") != std::string::npos ||
           message.find("out of bounds") != std::string::npos ||
           message.find("file_length") != std::string::npos ||
           message.find("GetExtDataFromTensorProto") != std::string::npos;
}

// ---------------------------------------------------------------- 图像工具

RgbBuffer ResizeRgb(const RgbBuffer& src, int dst_w, int dst_h) {
    RgbBuffer out;
    out.width = dst_w;
    out.height = dst_h;
    out.pixels.resize(static_cast<size_t>(dst_w) * dst_h * 3);
    for (int y = 0; y < dst_h; y++) {
        const float sy = (y + 0.5f) * src.height / dst_h - 0.5f;
        for (int x = 0; x < dst_w; x++) {
            const float sx = (x + 0.5f) * src.width / dst_w - 0.5f;
            SampleRgb(src, sx, sy, &out.pixels[(static_cast<size_t>(y) * dst_w + x) * 3]);
        }
    }
    return out;
}

/// RGB -> CHW float，value = (px * scale - mean[c]) / std[c]。
std::vector<float> ToChw(const RgbBuffer& img, const float mean[3], const float stdv[3], float scale) {
    const size_t plane = static_cast<size_t>(img.width) * img.height;
    std::vector<float> chw(plane * 3);
    for (int y = 0; y < img.height; y++) {
        for (int x = 0; x < img.width; x++) {
            const uint8_t* p = &img.pixels[(static_cast<size_t>(y) * img.width + x) * 3];
            const size_t idx = static_cast<size_t>(y) * img.width + x;
            for (int c = 0; c < 3; c++) {
                chw[c * plane + idx] = (p[c] * scale - mean[c]) / stdv[c];
            }
        }
    }
    return chw;
}

void PadEdge(const RgbBuffer& src, int pad_w, int pad_h, RgbBuffer* out) {
    out->width = src.width + pad_w;
    out->height = src.height + pad_h;
    out->pixels.resize(static_cast<size_t>(out->width) * out->height * 3);
    for (int y = 0; y < out->height; y++) {
        const int sy = std::min(y, src.height - 1);
        for (int x = 0; x < out->width; x++) {
            const int sx = std::min(x, src.width - 1);
            const uint8_t* s = &src.pixels[(static_cast<size_t>(sy) * src.width + sx) * 3];
            uint8_t* d = &out->pixels[(static_cast<size_t>(y) * out->width + x) * 3];
            d[0] = s[0]; d[1] = s[1]; d[2] = s[2];
        }
    }
}

// ---------------------------------------------------------------- ORT 会话

struct OrtRunner {
    const OrtApi* api{nullptr};
    OrtEnv* env{nullptr};
    OrtSessionOptions* options{nullptr};
    OrtSession* session{nullptr};
    OrtMemoryInfo* memory{nullptr};
    std::string input_name;
    std::string output_name;

    ~OrtRunner() {
        if (api == nullptr) return;
        if (session != nullptr) api->ReleaseSession(session);
        if (options != nullptr) api->ReleaseSessionOptions(options);
        if (memory != nullptr) api->ReleaseMemoryInfo(memory);
        if (env != nullptr) api->ReleaseEnv(env);
    }

    bool Init(const std::string& path, const char* tag, std::string* error, bool low_memory = false,
              int threads = 0, bool use_coreml = true) {
        api = OrtGetApiBase()->GetApi(ORT_API_VERSION);
        if (api == nullptr) {
            SetError(error, "ONNX Runtime 版本不兼容（GetApi 失败）。");
            return false;
        }
        if (!Ok(api, api->CreateEnv(ORT_LOGGING_LEVEL_WARNING, tag, &env), error)) return false;
        if (!Ok(api, api->CreateSessionOptions(&options), error)) return false;
        const int intra_threads = threads > 0 ? threads : (low_memory ? 2 : 4);
        if (!Ok(api, api->SetIntraOpNumThreads(options, intra_threads), error) ||
            !Ok(api, api->SetSessionGraphOptimizationLevel(options, ORT_ENABLE_ALL), error)) return false;
#if defined(VLCORE_HAS_COREML_EP) && !defined(VLCORE_WITHOUT_COREML)
        if (use_coreml) {
            OrtStatus* coreml_status = OrtSessionOptionsAppendExecutionProvider_CoreML(
                options, COREML_FLAG_ENABLE_ON_SUBGRAPH);
            if (coreml_status != nullptr) {
                // CoreML 不可用时回退 CPU，不阻断模型加载。
                api->ReleaseStatus(coreml_status);
            }
        }
#endif
        if (low_memory && (!Ok(api, api->DisableCpuMemArena(options), error) ||
                           !Ok(api, api->DisableMemPattern(options), error))) return false;
#if defined(_WIN32)
        const std::wstring wide_path = ToOrtPath(path);
        OrtStatus* create_status = api->CreateSession(env, wide_path.c_str(), options, &session);
#else
        OrtStatus* create_status = api->CreateSession(env, path.c_str(), options, &session);
#endif
        if (!Ok(api, create_status, error)) {
            if (error != nullptr && IsExternalDataError(*error)) {
                *error = "模型权重文件不完整：.onnx 与同目录 .data 大小不匹配或被截断。请重新导入完整的 .onnx 及其 .data 文件。";
            }
            return false;
        }
        if (!Ok(api, api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &memory), error)) return false;
        return ReadIoSpec(error);
    }

    bool Run(const std::vector<float>& input, const std::vector<int64_t>& dims,
             std::vector<float>* output, std::string* error) {
        OrtValue* value = nullptr;
        OrtValue* result = nullptr;
        const auto release = [this](OrtValue* tensor) { if (tensor != nullptr) api->ReleaseValue(tensor); };
        bool success = false;
        do {
            OrtStatus* input_status = api->CreateTensorWithDataAsOrtValue(
                memory, const_cast<float*>(input.data()), input.size() * sizeof(float), dims.data(), dims.size(),
                ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &value);
            const std::unique_ptr<OrtValue, decltype(release)> input_guard(value, release);
            if (!Ok(api, input_status, error)) break;
            const char* in_names[1] = {input_name.c_str()};
            const OrtValue* in_values[1] = {value};
            const char* out_name = output_name.c_str();
            OrtStatus* run_status = api->Run(session, nullptr, in_names, in_values, 1, &out_name, 1, &result);
            const std::unique_ptr<OrtValue, decltype(release)> output_guard(result, release);
            if (!Ok(api, run_status, error)) break;

            OrtTensorTypeAndShapeInfo* info = nullptr;
            if (!Ok(api, api->GetTensorTypeAndShape(result, &info), error)) break;
            size_t count = 0;
            ONNXTensorElementDataType element{};
            OrtStatus* type_status = api->GetTensorElementType(info, &element);
            OrtStatus* count_status = api->GetTensorShapeElementCount(info, &count);
            api->ReleaseTensorTypeAndShapeInfo(info);
            const bool type_ok = Ok(api, type_status, error);
            if (!Ok(api, count_status, error) || !type_ok) break;
            if (element != ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT || count == 0) {
                SetError(error, "ONNX 输出不是有效的 float32 张量。");
                break;
            }

            void* raw = nullptr;
            if (!Ok(api, api->GetTensorMutableData(result, &raw), error)) break;
            const float* data = static_cast<const float*>(raw);
            output->assign(data, data + count);
            success = true;
        } while (false);

        return success;
    }

    bool MatchesTensor(bool input, const std::vector<int64_t>& expected, std::string* error) {
        size_t count = 0;
        auto* count_status = input ? api->SessionGetInputCount(session, &count)
                                   : api->SessionGetOutputCount(session, &count);
        if (!Ok(api, count_status, error) || count != 1) return false;
        OrtTypeInfo* type = nullptr;
        auto* status = input ? api->SessionGetInputTypeInfo(session, 0, &type)
                             : api->SessionGetOutputTypeInfo(session, 0, &type);
        if (!Ok(api, status, error)) return false;
        const OrtTensorTypeAndShapeInfo* tensor = nullptr;
        size_t rank = 0;
        ONNXTensorElementDataType element;
        std::vector<int64_t> dims(expected.size());
        const bool matches = Ok(api, api->CastTypeInfoToTensorInfo(type, &tensor), error) && tensor != nullptr &&
            Ok(api, api->GetTensorElementType(tensor, &element), error) && element == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT &&
            Ok(api, api->GetDimensionsCount(tensor, &rank), error) && rank == expected.size() &&
            Ok(api, api->GetDimensions(tensor, dims.data(), dims.size()), error) && dims == expected;
        api->ReleaseTypeInfo(type);
        return matches;
    }

private:
    bool ReadIoSpec(std::string* error) {
        OrtAllocator* allocator = nullptr;
        if (!Ok(api, api->GetAllocatorWithDefaultOptions(&allocator), error)) return false;
        char* name = nullptr;
        if (!Ok(api, api->SessionGetInputName(session, 0, allocator, &name), error)) return false;
        input_name = name;
        allocator->Free(allocator, name);
        if (!Ok(api, api->SessionGetOutputName(session, 0, allocator, &name), error)) return false;
        output_name = name;
        allocator->Free(allocator, name);
        return true;
    }
};

// ---------------------------------------------------------------- docaligner

class OrtDocAlignerEngine final : public DocAlignerEngine {
public:
    bool Init(const std::string& path, std::string* error) {
        if (!runner_.Init(path, "vlcore-docaligner", error)) return false;
        if (!runner_.MatchesTensor(true, {1, 3, 256, 256}, error) ||
            !runner_.MatchesTensor(false, {1, 4, 128, 128}, error)) {
            SetError(error, "框图模型不兼容：需要 float32 [1,3,256,256] → [1,4,128,128]。");
            return false;
        }
        return true;
    }

    bool Detect(const RgbBuffer& image, QuadNorm* quad, std::string* error) override {
        if (!image.Valid()) { SetError(error, "待检测图像为空。"); return false; }
        RgbBuffer resized = ResizeRgb(image, 256, 256);
        static const float mean[3] = {0.485f, 0.456f, 0.406f};
        static const float stdv[3] = {0.229f, 0.224f, 0.225f};
        std::vector<float> chw = ToChw(resized, mean, stdv, 1.f / 255.f);
        std::vector<float> out;
        if (!runner_.Run(chw, {1, 3, 256, 256}, &out, error)) return false;

        const int side = 128;
        if (out.size() != static_cast<size_t>(4 * side * side)) {
            SetError(error, "docaligner 输出维度不符合预期（期望 [1,4,128,128]）。");
            return false;
        }
        for (int c = 0; c < 4; c++) {
            const float* plane = out.data() + static_cast<size_t>(c) * side * side;
            int best = 0;
            float bestv = plane[0];
            for (int i = 1; i < side * side; i++) {
                if (plane[i] > bestv) { bestv = plane[i]; best = i; }
            }
            if (!std::isfinite(bestv) || bestv < 0.2f) {
                SetError(error, "框图置信度不足，未找到可靠四角。");
                return false;
            }
            quad->x[c] = (best % side + 0.5f) / side;
            quad->y[c] = (best / side + 0.5f) / side;
        }
        return true;
    }

private:
    OrtRunner runner_;
};

// ---------------------------------------------------------------- UVDoc

float SamplePlane(const std::vector<float>& plane, int w, int h, float fx, float fy) {
    fx = std::min(std::max(fx, 0.f), static_cast<float>(w - 1));
    fy = std::min(std::max(fy, 0.f), static_cast<float>(h - 1));
    const int x0 = static_cast<int>(fx), y0 = static_cast<int>(fy);
    const int x1 = std::min(x0 + 1, w - 1), y1 = std::min(y0 + 1, h - 1);
    const float wx = fx - x0, wy = fy - y0;
    const float v00 = plane[static_cast<size_t>(y0) * w + x0];
    const float v10 = plane[static_cast<size_t>(y0) * w + x1];
    const float v01 = plane[static_cast<size_t>(y1) * w + x0];
    const float v11 = plane[static_cast<size_t>(y1) * w + x1];
    return v00 * (1 - wx) * (1 - wy) + v10 * wx * (1 - wy) + v01 * (1 - wx) * wy + v11 * wx * wy;
}

class OrtUvdocEngine final : public UvdocEngine {
public:
    bool Init(const std::string& path, std::string* error) { return runner_.Init(path, "vlcore-uvdoc", error); }

    bool Flatten(const RgbBuffer& image, RgbBuffer* out, std::string* error) override {
        if (!image.Valid()) { SetError(error, "待展平图像为空。"); return false; }
        const int in_w = 496, in_h = 720;
        RgbBuffer resized = ResizeRgb(image, in_w, in_h);
        static const float mean[3] = {0.f, 0.f, 0.f};
        static const float stdv[3] = {1.f, 1.f, 1.f};
        std::vector<float> chw = ToChw(resized, mean, stdv, 1.f / 255.f);
        std::vector<float> grid;
        if (!runner_.Run(chw, {1, 3, in_h, in_w}, &grid, error)) return false;

        const int gw = 31, gh = 45;  // grid_2d [1,2,45,31]
        if (grid.size() < static_cast<size_t>(2 * gh * gw)) {
            SetError(error, "UVDoc 输出维度不符合预期（期望 [1,2,45,31]）。");
            return false;
        }
        const std::vector<float> gx(grid.begin(), grid.begin() + static_cast<size_t>(gh) * gw);
        const std::vector<float> gy(grid.begin() + static_cast<size_t>(gh) * gw, grid.begin() + static_cast<size_t>(2 * gh * gw));

        const int W = image.width, H = image.height;
        out->width = W;
        out->height = H;
        out->pixels.resize(static_cast<size_t>(W) * H * 3);
        for (int y = 0; y < H; y++) {
            const float fy = H > 1 ? static_cast<float>(y) * (gh - 1) / (H - 1) : 0.f;
            for (int x = 0; x < W; x++) {
                const float fx = W > 1 ? static_cast<float>(x) * (gw - 1) / (W - 1) : 0.f;
                const float nx = SamplePlane(gx, gw, gh, fx, fy);
                const float ny = SamplePlane(gy, gw, gh, fx, fy);
                const float u = (nx + 1.f) * 0.5f * (W - 1);
                const float v = (ny + 1.f) * 0.5f * (H - 1);
                SampleRgb(image, u, v, &out->pixels[(static_cast<size_t>(y) * W + x) * 3]);
            }
        }
        LogLine(kLogInfo, "UVDoc 展平完成：" + std::to_string(W) + "x" + std::to_string(H));
        return true;
    }

private:
    OrtRunner runner_;
};

// ---------------------------------------------------------------- DocRes prompt

void DilatePlane(const uint8_t* src, uint8_t* dst, int w, int h, int r) {
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            uint8_t m = 0;
            for (int dy = -r; dy <= r; dy++) {
                const int yy = std::min(std::max(y + dy, 0), h - 1);
                for (int dx = -r; dx <= r; dx++) {
                    const int xx = std::min(std::max(x + dx, 0), w - 1);
                    m = std::max(m, src[static_cast<size_t>(yy) * w + xx]);
                }
            }
            dst[static_cast<size_t>(y) * w + x] = m;
        }
    }
}

void MedianPlane(const uint8_t* src, uint8_t* dst, int w, int h, int r) {
    const int side = 2 * r + 1;
    const int mid = (side * side) / 2;
    for (int y = 0; y < h; y++) {
        std::array<int, 256> frequency{};
        std::array<int, 16> groups{};
        auto update = [&](int column, int delta) {
            column = std::clamp(column, 0, w - 1);
            for (int offset = -r; offset <= r; ++offset) {
                const auto row = static_cast<size_t>(std::clamp(y + offset, 0, h - 1));
                const auto value = src[row * w + column];
                frequency[value] += delta;
                groups[value / 16] += delta;
            }
        };
        for (int column = -r; column <= r; ++column) update(column, 1);
        for (int x = 0; x < w; ++x) {
            int rank = mid;
            int group = 0;
            while (rank >= groups[group]) rank -= groups[group++];
            int value = group * 16;
            while (rank >= frequency[value]) rank -= frequency[value++];
            dst[static_cast<size_t>(y) * w + x] = static_cast<uint8_t>(value);
            if (x + 1 < w) {
                update(x - r, -1);
                update(x + r + 1, 1);
            }
        }
    }
}

void SobelPlane(const uint8_t* src, uint8_t* dst, int w, int h, bool dx) {
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            int sum = 0;
            for (int dy = -1; dy <= 1; dy++) {
                const int yy = std::min(std::max(y + dy, 0), h - 1);
                for (int dxo = -1; dxo <= 1; dxo++) {
                    const int xx = std::min(std::max(x + dxo, 0), w - 1);
                    const int k = dx ? (dxo * (dy + 2)) : (dy * (dxo + 2));
                    sum += src[static_cast<size_t>(yy) * w + xx] * k;
                }
            }
            dst[static_cast<size_t>(y) * w + x] = static_cast<uint8_t>(std::min(std::abs(sum), 255));
        }
    }
}

/// 输出 3 通道 BGR prompt（与输入拼接顺序一致）。
void BuildPrompt(const RgbBuffer& img, const std::string& task, std::vector<uint8_t>* prompt) {
    const int w = img.width, h = img.height;
    const size_t plane = static_cast<size_t>(w) * h;
    prompt->assign(plane * 3, 0);

    // 提取 BGR 三通道
    std::vector<uint8_t> ch[3];
    for (int c = 0; c < 3; c++) ch[c].resize(plane);
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            const uint8_t* p = &img.pixels[(static_cast<size_t>(y) * w + x) * 3];
            const size_t idx = static_cast<size_t>(y) * w + x;
            ch[0][idx] = p[2];  // B
            ch[1][idx] = p[1];  // G
            ch[2][idx] = p[0];  // R
        }
    }

    if (task == "deblurring") {
        std::vector<uint8_t> gx(plane), gy(plane);
        std::vector<float> gray(plane, 0.f);
        for (int c = 0; c < 3; c++) {
            SobelPlane(ch[c].data(), gx.data(), w, h, true);
            SobelPlane(ch[c].data(), gy.data(), w, h, false);
            const float weight = (c == 0) ? 0.114f : (c == 1 ? 0.587f : 0.299f);
            for (size_t i = 0; i < plane; i++) {
                gray[i] += weight * 0.5f * (gx[i] + gy[i]);
            }
        }
        for (size_t i = 0; i < plane; i++) {
            const uint8_t v = static_cast<uint8_t>(std::min(std::max(gray[i], 0.f), 255.f));
            (*prompt)[i] = v;
            (*prompt)[plane + i] = v;
            (*prompt)[2 * plane + i] = v;
        }
        return;
    }

    std::vector<uint8_t> dil(plane), bg(plane);
    for (int c = 0; c < 3; c++) {
        DilatePlane(ch[c].data(), dil.data(), w, h, 3);
        MedianPlane(dil.data(), bg.data(), w, h, 10);
        if (task == "deshadowing") {
            std::memcpy(prompt->data() + c * plane, bg.data(), plane);
        } else {  // appearance
            std::vector<uint8_t> diff(plane);
            uint8_t lo = 255, hi = 0;
            for (size_t i = 0; i < plane; i++) {
                diff[i] = static_cast<uint8_t>(255 - std::abs(static_cast<int>(ch[c][i]) - static_cast<int>(bg[i])));
                lo = std::min(lo, diff[i]);
                hi = std::max(hi, diff[i]);
            }
            const float scale = hi > lo ? 255.f / (hi - lo) : 0.f;
            for (size_t i = 0; i < plane; i++) {
                (*prompt)[c * plane + i] = static_cast<uint8_t>(std::min(std::max((diff[i] - lo) * scale, 0.f), 255.f));
            }
        }
    }
}

constexpr int kDocResTile = 128;
constexpr int kDocResHalo = 16;
constexpr int kDocResFastTile = 256;
constexpr int kDocResFastHalo = 32;

/// 整页推理在 1024 长边上会被 Restormer 类模型的大中间激活撑爆（iOS 直接 Jetsam），
/// 所以固定走分块；这里只保留「可用内存是否够跑更大块」的探测。
bool HasDocResHeadroom(std::string* error, size_t required = 512ull * 1024 * 1024) {
#if defined(__APPLE__) && TARGET_OS_IOS
    const size_t available = os_proc_available_memory();
    if (available < required) {
        SetError(error, "设备可用内存不足，已安全跳过 DocRes（余量 " +
                            std::to_string(available / (1024 * 1024)) + " MiB）。");
        return false;
    }
#else
    (void)error;
    (void)required;
#endif
    return true;
}

class OrtDocResEngine final : public DocResEngine {
public:
    void SetLoadOptions(int threads, bool use_coreml) override {
        load_threads_ = threads;
        load_coreml_ = use_coreml;
    }

    bool Init(const std::string& path, std::string* error) {
        // 默认 6 线程喂满 iPhone 的 6 核；仍然保持低内存模式（关闭 arena）以控制峰值。
        const int threads = load_threads_ > 0 ? load_threads_ : 6;
        return HasDocResHeadroom(error) &&
               runner_.Init(path, "vlcore-docres", error, true, threads, load_coreml_);
    }

    void Configure(int tile, int halo, int memory_mb) override {
        tile_ = tile;
        halo_ = halo;
        memory_mb_ = memory_mb;
    }

    bool Enhance(const RgbBuffer& image, const std::string& task, RgbBuffer* out, std::string* error,
                 const std::function<bool()>& canceled) override {
        if (!image.Valid()) { SetError(error, "待增强图像为空。"); return false; }
        if (!HasDocResHeadroom(error)) return false;
        RgbBuffer work = image;
        const int max_side = std::max(image.width, image.height);
        if (canceled && canceled()) { SetError(error, "已取消图像增强。"); return false; }
        if (max_side > kMaxSide) {
            const auto scaled = [max_side](int side) {
                return std::max(1, static_cast<int>(static_cast<int64_t>(side) * kMaxSide / max_side));
            };
            work = ResizeRgb(image, scaled(image.width), scaled(image.height));
        }
        const int pad_w = (8 - work.width % 8) % 8;
        const int pad_h = (8 - work.height % 8) % 8;
        RgbBuffer padded;
        if (pad_w || pad_h) {
            PadEdge(work, pad_w, pad_h, &padded);
        } else {
            padded = work;
        }

        std::vector<uint8_t> prompt;
        BuildPrompt(padded, task, &prompt);

        // 整页推理在 1024 长边上会被 Restormer 类模型的大中间激活撑爆（iOS 直接 Jetsam，
        // 日志来不及落盘），因此固定分块；用重叠羽化融合消除拼接接缝。
        // 用户在设置里指定分块时直接照办；自动模式按可用内存选 256 或 128。
        if (tile_ > 0) {
            const int halo = halo_ > 0 ? halo_ : std::max(1, tile_ / 8);
            LogLine(kLogInfo, "DocRes 使用用户分块：" + std::to_string(tile_) + "x" + std::to_string(tile_) +
                                 "，halo " + std::to_string(halo));
            return EnhanceTiled(padded, work, prompt, task, out, error, canceled, tile_, halo);
        }
        // 256 块在 CPU 上实测比 128 慢 3.5 倍（cache 溢出），默认阈值抬到 4 GiB，
        // 让「自动」在手机上稳定落到 128；用户显式选「更快」才走 256。
        const size_t threshold = memory_mb_ > 0 ? static_cast<size_t>(memory_mb_) * 1024 * 1024
                                                : 4096ull * 1024 * 1024;
        if (HasDocResHeadroom(nullptr, threshold)) {
            std::string fast_error;
            if (EnhanceTiled(padded, work, prompt, task, out, &fast_error, canceled,
                             kDocResFastTile, kDocResFastHalo)) {
                return true;
            }
            if (canceled && canceled()) { SetError(error, "已取消图像增强。"); return false; }
            LogLine(kLogWarn, "DocRes 256 分块未成功，回退 128：" + fast_error);
        }
        return EnhanceTiled(padded, work, prompt, task, out, error, canceled, kDocResTile, kDocResHalo);
    }

private:
    /// 窗权重：中心 1，向 tile 边缘在 halo 内衰减到 0.05（避免页面最外缘权重为 0）。
    static float WindowWeight(int pos, int size, int fade) {
        if (fade <= 0) return 1.f;
        const int edge = std::min(pos, size - 1 - pos);
        const float t = static_cast<float>(edge + 1) / static_cast<float>(fade + 1);
        return std::clamp(t, 0.05f, 1.f);
    }

    /// 分块推理 + 羽化融合：重叠区由相邻块按窗权重平滑加权，不再硬拼接。
    bool EnhanceTiled(const RgbBuffer& padded, const RgbBuffer& work, const std::vector<uint8_t>& prompt,
                      const std::string& task, RgbBuffer* out, std::string* error,
                      const std::function<bool()>& canceled, int tile, int halo) {
        const int W = padded.width, H = padded.height;
        const size_t plane = static_cast<size_t>(W) * H;
        const int tile_width = std::min(W, tile);
        const int tile_height = std::min(H, tile);
        const int step_x = W == tile_width ? W : std::max(1, tile_width - 2 * halo);
        const int step_y = H == tile_height ? H : std::max(1, tile_height - 2 * halo);
        const size_t tile_plane = static_cast<size_t>(tile_width) * tile_height;

        LogLine(kLogInfo, "DocRes 开始分块增强：" + task + "，页面 " + std::to_string(work.width) + "x" +
                             std::to_string(work.height) + "，推理块 " + std::to_string(tile_width) +
                             "x" + std::to_string(tile_height));

        std::vector<float> six(tile_plane * 6);
        std::vector<float> result;
        std::vector<float> accum(plane * 3, 0.f);
        std::vector<float> weight(plane, 0.f);
        const int out_w = work.width;
        const int out_h = work.height;
        for (int top = 0; top < out_h;) {
            const int origin_y = std::clamp(top - halo, 0, H - tile_height);
            const int bottom = origin_y + tile_height == H ? out_h : top + step_y;
            for (int left = 0; left < out_w;) {
                if (canceled && canceled()) { SetError(error, "已取消图像增强。"); return false; }
                if (!HasDocResHeadroom(error)) return false;
                const int origin_x = std::clamp(left - halo, 0, W - tile_width);
                const int right = origin_x + tile_width == W ? out_w : left + step_x;
                for (int row = 0; row < tile_height; ++row) {
                    for (int column = 0; column < tile_width; ++column) {
                        const size_t src = static_cast<size_t>(origin_y + row) * W + origin_x + column;
                        const size_t dst = static_cast<size_t>(row) * tile_width + column;
                        for (int channel = 0; channel < 3; ++channel) {
                            six[channel * tile_plane + dst] = padded.pixels[src * 3 + 2 - channel] / 255.f;
                            six[(channel + 3) * tile_plane + dst] = prompt[channel * plane + src] / 255.f;
                        }
                    }
                }
                if (!runner_.Run(six, {1, 6, tile_height, tile_width}, &result, error)) return false;
                if (result.size() != tile_plane * 3) {
                    SetError(error, "DocRes 输出维度不符合预期。");
                    return false;
                }
                // 整块按窗权重累加，重叠区由相邻块平滑过渡。
                for (int row = 0; row < tile_height; ++row) {
                    const int gy = origin_y + row;
                    if (gy >= H) continue;
                    const float wy = WindowWeight(row, tile_height, halo);
                    for (int column = 0; column < tile_width; ++column) {
                        const int gx = origin_x + column;
                        if (gx >= W) continue;
                        const float w = wy * WindowWeight(column, tile_width, halo);
                        const size_t src = static_cast<size_t>(row) * tile_width + column;
                        const size_t dst = static_cast<size_t>(gy) * W + gx;
                        for (int channel = 0; channel < 3; ++channel) {
                            accum[dst * 3 + channel] += result[(2 - channel) * tile_plane + src] * w;
                        }
                        weight[dst] += w;
                    }
                }
                left = right;
            }
            top = bottom;
        }

        out->width = out_w;
        out->height = out_h;
        out->pixels.resize(static_cast<size_t>(out_w) * out_h * 3);
        for (int y = 0; y < out_h; ++y) {
            for (int x = 0; x < out_w; ++x) {
                const size_t idx = static_cast<size_t>(y) * W + x;
                const size_t dst = (static_cast<size_t>(y) * out_w + x) * 3;
                const float w = weight[idx];
                if (w > 0.f) {
                    for (int channel = 0; channel < 3; ++channel) {
                        const float value = accum[idx * 3 + channel] / w;
                        if (!std::isfinite(value)) { SetError(error, "DocRes 输出无效像素。"); return false; }
                        out->pixels[dst + channel] = static_cast<uint8_t>(std::clamp(value, 0.f, 1.f) * 255.f);
                    }
                } else {
                    for (int channel = 0; channel < 3; ++channel) {
                        out->pixels[dst + channel] = padded.pixels[idx * 3 + channel];
                    }
                }
            }
        }
        LogLine(kLogInfo, "DocRes 分块增强完成：" + task + "，" + std::to_string(out_w) + "x" +
                             std::to_string(out_h));
        return true;
    }

    int load_threads_ = 6;
    bool load_coreml_ = true;
    int tile_ = 0;
    int halo_ = 0;
    int memory_mb_ = 0;
    OrtRunner runner_;
};

#endif  // VLCORE_ORT_ENABLED

}  // namespace

bool DocAlignerEngineBuilt() {
#if defined(VLCORE_ORT_ENABLED)
    return true;
#else
    return false;
#endif
}

bool UvdocEngineBuilt() {
#if defined(VLCORE_ORT_ENABLED)
    return true;
#else
    return false;
#endif
}

bool DocResEngineBuilt() {
#if defined(VLCORE_ORT_ENABLED)
    return true;
#else
    return false;
#endif
}

DocAlignerEngine* CreateOrtDocAlignerEngine(const std::string& model_path, std::string* error) {
#if !defined(VLCORE_ORT_ENABLED)
    (void)model_path;
    SetError(error, "当前构建未编译 ONNX Runtime 扫描引擎（VLCORE_WITH_ORT）。");
    return nullptr;
#else
    if (model_path.empty()) { SetError(error, "尚未选择拍摄框图模型。"); return nullptr; }
    auto* engine = new OrtDocAlignerEngine();
    std::string init_error;
    if (!engine->Init(model_path, &init_error)) {
        SetError(error, init_error.empty() ? "拍摄框图模型加载失败。" : init_error);
        delete engine;
        return nullptr;
    }
    return engine;
#endif
}

UvdocEngine* CreateOrtUvdocEngine(const std::string& model_path, std::string* error) {
#if !defined(VLCORE_ORT_ENABLED)
    (void)model_path;
    SetError(error, "当前构建未编译 ONNX Runtime 扫描引擎（VLCORE_WITH_ORT）。");
    return nullptr;
#else
    if (model_path.empty()) { SetError(error, "尚未选择曲面展平模型。"); return nullptr; }
    auto* engine = new OrtUvdocEngine();
    std::string init_error;
    if (!engine->Init(model_path, &init_error)) {
        SetError(error, init_error.empty() ? "曲面展平模型加载失败。" : init_error);
        delete engine;
        return nullptr;
    }
    return engine;
#endif
}

DocResEngine* CreateOrtDocResEngineWithOptions(const std::string& model_path, int threads,
                                               bool use_coreml, std::string* error) {
#if !defined(VLCORE_ORT_ENABLED)
    (void)model_path;
    (void)threads;
    (void)use_coreml;
    SetError(error, "当前构建未编译 ONNX Runtime 扫描引擎（VLCORE_WITH_ORT）。");
    return nullptr;
#else
    if (model_path.empty()) { SetError(error, "尚未选择图像增强模型。"); return nullptr; }
    auto engine = std::make_unique<OrtDocResEngine>();
    engine->SetLoadOptions(threads, use_coreml);
    std::string init_error;
    if (!engine->Init(model_path, &init_error)) {
        SetError(error, init_error.empty() ? "图像增强模型加载失败。" : init_error);
        return nullptr;
    }
    return engine.release();
#endif
}

DocResEngine* CreateOrtDocResEngine(const std::string& model_path, std::string* error) {
    return CreateOrtDocResEngineWithOptions(model_path, 0, true, error);
}

}  // namespace vlcore
