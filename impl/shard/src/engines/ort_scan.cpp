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
#endif

#include <algorithm>
#include <cmath>
#include <cstring>
#include <string>
#include <vector>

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

    bool Init(const std::string& path, const char* tag, std::string* error) {
        api = OrtGetApiBase()->GetApi(ORT_API_VERSION);
        if (api == nullptr) {
            SetError(error, "ONNX Runtime 版本不兼容（GetApi 失败）。");
            return false;
        }
        if (!Ok(api, api->CreateEnv(ORT_LOGGING_LEVEL_WARNING, tag, &env), error)) return false;
        if (!Ok(api, api->CreateSessionOptions(&options), error)) return false;
        api->SetIntraOpNumThreads(options, 4);
        api->SetSessionGraphOptimizationLevel(options, ORT_ENABLE_ALL);
#if defined(_WIN32)
        const std::wstring wide_path = ToOrtPath(path);
        if (!Ok(api, api->CreateSession(env, wide_path.c_str(), options, &session), error)) return false;
#else
        if (!Ok(api, api->CreateSession(env, path.c_str(), options, &session), error)) return false;
#endif
        if (!Ok(api, api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &memory), error)) return false;
        return ReadIoSpec(error);
    }

    bool Run(const std::vector<float>& input, const std::vector<int64_t>& dims,
             std::vector<float>* output, std::string* error) {
        OrtValue* value = nullptr;
        OrtValue* result = nullptr;
        bool success = false;
        do {
            if (!Ok(api, api->CreateTensorWithDataAsOrtValue(
                             memory, const_cast<float*>(input.data()), input.size() * sizeof(float),
                             dims.data(), dims.size(), ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &value), error)) break;
            const char* in_names[1] = {input_name.c_str()};
            const OrtValue* in_values[1] = {value};
            const char* out_name = output_name.c_str();
            if (!Ok(api, api->Run(session, nullptr, in_names, in_values, 1, &out_name, 1, &result), error)) break;

            OrtTensorTypeAndShapeInfo* info = nullptr;
            if (!Ok(api, api->GetTensorTypeAndShape(result, &info), error)) break;
            size_t count = 0;
            OrtStatus* count_status = api->GetTensorShapeElementCount(info, &count);
            api->ReleaseTensorTypeAndShapeInfo(info);
            if (!Ok(api, count_status, error)) break;

            void* raw = nullptr;
            if (!Ok(api, api->GetTensorMutableData(result, &raw), error)) break;
            const float* data = static_cast<const float*>(raw);
            output->assign(data, data + count);
            success = true;
        } while (false);

        if (value != nullptr) api->ReleaseValue(value);
        if (result != nullptr) api->ReleaseValue(result);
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
    std::vector<uint8_t> window(static_cast<size_t>(side) * side);
    const int mid = (side * side) / 2;
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            int n = 0;
            for (int dy = -r; dy <= r; dy++) {
                const int yy = std::min(std::max(y + dy, 0), h - 1);
                for (int dx = -r; dx <= r; dx++) {
                    const int xx = std::min(std::max(x + dx, 0), w - 1);
                    window[n++] = src[static_cast<size_t>(yy) * w + xx];
                }
            }
            std::nth_element(window.begin(), window.begin() + mid, window.begin() + n);
            dst[static_cast<size_t>(y) * w + x] = window[mid];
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

class OrtDocResEngine final : public DocResEngine {
public:
    bool Init(const std::string& path, std::string* error) { return runner_.Init(path, "vlcore-docres", error); }

    bool Enhance(const RgbBuffer& image, const std::string& task, RgbBuffer* out, std::string* error) override {
        if (!image.Valid()) { SetError(error, "待增强图像为空。"); return false; }
        RgbBuffer work = image;
        const int max_side = std::max(image.width, image.height);
        if (max_side > 1024) {
            const float s = 1024.f / max_side;
            work = ResizeRgb(image, std::max(1, static_cast<int>(image.width * s)),
                             std::max(1, static_cast<int>(image.height * s)));
        }
        const int pad_w = (8 - work.width % 8) % 8;
        const int pad_h = (8 - work.height % 8) % 8;
        RgbBuffer padded;
        if (pad_w || pad_h) {
            PadEdge(work, pad_w, pad_h, &padded);
        } else {
            padded = work;
        }
        const int W = padded.width, H = padded.height;
        const size_t plane = static_cast<size_t>(W) * H;

        std::vector<uint8_t> prompt;
        BuildPrompt(padded, task, &prompt);

        // 6 通道：前 3 通道 BGR，后 3 通道 prompt（BGR）
        std::vector<float> six(plane * 6);
        for (int y = 0; y < H; y++) {
            for (int x = 0; x < W; x++) {
                const uint8_t* p = &padded.pixels[(static_cast<size_t>(y) * W + x) * 3];
                const size_t idx = static_cast<size_t>(y) * W + x;
                six[0 * plane + idx] = p[2] / 255.f;  // B
                six[1 * plane + idx] = p[1] / 255.f;  // G
                six[2 * plane + idx] = p[0] / 255.f;  // R
                six[3 * plane + idx] = prompt[idx] / 255.f;
                six[4 * plane + idx] = prompt[plane + idx] / 255.f;
                six[5 * plane + idx] = prompt[2 * plane + idx] / 255.f;
            }
        }

        std::vector<float> result;
        if (!runner_.Run(six, {1, 6, H, W}, &result, error)) return false;
        if (result.size() < plane * 3) {
            SetError(error, "DocRes 输出维度不符合预期。");
            return false;
        }

        const int out_w = std::max(1, W - pad_w);
        const int out_h = std::max(1, H - pad_h);
        out->width = out_w;
        out->height = out_h;
        out->pixels.resize(static_cast<size_t>(out_w) * out_h * 3);
        for (int y = 0; y < out_h; y++) {
            for (int x = 0; x < out_w; x++) {
                const size_t idx = static_cast<size_t>(y) * W + x;
                uint8_t* d = &out->pixels[(static_cast<size_t>(y) * out_w + x) * 3];
                auto clamp255 = [](float v) {
                    return static_cast<uint8_t>(std::min(std::max(v, 0.f), 1.f) * 255.f);
                };
                d[0] = clamp255(result[2 * plane + idx]);  // R
                d[1] = clamp255(result[1 * plane + idx]);  // G
                d[2] = clamp255(result[0 * plane + idx]);  // B
            }
        }
        LogLine(kLogInfo, "DocRes 增强完成：" + task + "，" + std::to_string(out_w) + "x" + std::to_string(out_h));
        return true;
    }

private:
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

DocResEngine* CreateOrtDocResEngine(const std::string& model_path, std::string* error) {
#if !defined(VLCORE_ORT_ENABLED)
    (void)model_path;
    SetError(error, "当前构建未编译 ONNX Runtime 扫描引擎（VLCORE_WITH_ORT）。");
    return nullptr;
#else
    if (model_path.empty()) { SetError(error, "尚未选择图像增强模型。"); return nullptr; }
    auto* engine = new OrtDocResEngine();
    std::string init_error;
    if (!engine->Init(model_path, &init_error)) {
        SetError(error, init_error.empty() ? "图像增强模型加载失败。" : init_error);
        delete engine;
        return nullptr;
    }
    return engine;
#endif
}

}  // namespace vlcore
