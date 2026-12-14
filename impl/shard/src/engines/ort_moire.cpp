// 去摩尔纹（Moire-Zero · MZNet）ONNX Runtime 实现。
//
// 与 iOS 的 `MoireRemover.swift`（Core ML）以及
// `impl/ios/tools/export_moire_onnx.py` / `export_moire_mlpackage.py` 同源：
//
//   input  image  [1,3,S,S] float32，RGB，[0,1]
//   output output [1,3,S,S] float32，RGB，[0,1]（已叠加残差、已 clamp）
//
// 大图按 S 分块：
//   · 每块向外留 halo 像素上下文，只取回核心区；
//   · 相邻块再重叠 feather 像素，用 smoothstep alpha 羽化；
//   · 贴边处用**边缘复制**填满画布（白边会让模型把纸边当成亮背景）；
//   · 每块按「输入核心区均值 vs 输出均值」做加性色调校正，消除全局池化带来的块间色差。
//
// Android 上优先尝试 NNAPI 执行后端（设备可能把算子分到 NPU / GPU），失败则回落 CPU。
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
#include <chrono>
#include <cmath>
#include <cstring>
#include <memory>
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

constexpr int kDefaultHalo = 48;
constexpr int kDefaultFeather = 32;

void SetError(std::string* error, const std::string& message) {
    if (error != nullptr) *error = message;
}

#if defined(VLCORE_ORT_ENABLED) && defined(_WIN32)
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

float HalfToFloat(uint16_t value) {
    const uint32_t sign = static_cast<uint32_t>(value & 0x8000u) << 16;
    const uint32_t exponent = (value >> 10) & 0x1fu;
    const uint32_t mantissa = value & 0x3ffu;
    uint32_t bits = 0;
    if (exponent == 0) {
        if (mantissa == 0) {
            bits = sign;
        } else {
            uint32_t m = mantissa;
            int shift = 0;
            while ((m & 0x400u) == 0) {
                m <<= 1;
                ++shift;
            }
            bits = sign | static_cast<uint32_t>(127 - 15 - shift) << 23 | (m & 0x3ffu) << 13;
        }
    } else if (exponent == 0x1fu) {
        bits = sign | 0x7f800000u | mantissa << 13;
    } else {
        bits = sign | (exponent + 127 - 15) << 23 | mantissa << 13;
    }
    float out = 0.f;
    std::memcpy(&out, &bits, sizeof(out));
    return out;
}

uint16_t FloatToHalf(float value) {
    uint32_t bits = 0;
    std::memcpy(&bits, &value, sizeof(bits));
    const uint32_t sign = (bits >> 16) & 0x8000u;
    int exponent = static_cast<int>((bits >> 23) & 0xffu) - 127 + 15;
    uint32_t mantissa = bits & 0x7fffffu;
    if (exponent <= 0) return static_cast<uint16_t>(sign);
    if (exponent >= 0x1f) return static_cast<uint16_t>(sign | 0x7c00u);
    return static_cast<uint16_t>(sign | static_cast<uint32_t>(exponent) << 10 | (mantissa >> 13));
}

struct TensorShape {
    std::vector<int64_t> dims;
    ONNXTensorElementDataType type{ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT};
};

struct MoireRunner {
    const OrtApi* api{nullptr};
    OrtEnv* env{nullptr};
    OrtSessionOptions* options{nullptr};
    OrtSession* session{nullptr};
    OrtMemoryInfo* memory{nullptr};
    std::string input_name;
    std::string output_name;
    TensorShape input;
    TensorShape output;
    int height{0};
    int width{0};
    bool input_nhwc{false};
    bool output_nhwc{false};

    ~MoireRunner() {
        if (api == nullptr) return;
        if (session != nullptr) api->ReleaseSession(session);
        if (options != nullptr) api->ReleaseSessionOptions(options);
        if (memory != nullptr) api->ReleaseMemoryInfo(memory);
        if (env != nullptr) api->ReleaseEnv(env);
    }

    bool Init(const std::string& path, std::string* error) {
        api = OrtGetApiBase()->GetApi(ORT_API_VERSION);
        if (api == nullptr) {
            SetError(error, "ONNX Runtime 版本不兼容（GetApi 失败）。");
            return false;
        }
        if (!Ok(api, api->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "vlcore-moire", &env), error)) return false;
        if (!Ok(api, api->CreateSessionOptions(&options), error)) return false;
        if (!Ok(api, api->SetIntraOpNumThreads(options, 4), error) ||
            !Ok(api, api->SetSessionGraphOptimizationLevel(options, ORT_ENABLE_ALL), error)) return false;
#if defined(__ANDROID__)
        // NNAPI 是 Android 上唯一随标准 onnxruntime-android 一起发布的加速 EP。
        // 具体算子会按设备能力分到 NPU / GPU / CPU；失败时不影响 CPU 会话创建。
        OrtStatus* nnapi = api->SessionOptionsAppendExecutionProvider(options, "NNAPI", nullptr, nullptr, 0);
        if (nnapi != nullptr) {
            api->ReleaseStatus(nnapi);
            LogLine(kLogWarn, "去摩尔纹：NNAPI 执行后端不可用，使用 CPU。");
        } else {
            LogLine(kLogInfo, "去摩尔纹：已启用 NNAPI 执行后端（由设备调度 NPU / GPU）。");
        }
#endif
#if defined(_WIN32)
        const std::wstring wide_path = ToOrtPath(path);
        OrtStatus* status = api->CreateSession(env, wide_path.c_str(), options, &session);
#else
        OrtStatus* status = api->CreateSession(env, path.c_str(), options, &session);
#endif
        if (!Ok(api, status, error)) return false;
        if (!Ok(api, api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &memory), error))
            return false;
        return ReadIo(error);
    }

    bool ReadTensor(const OrtTensorTypeAndShapeInfo* tensor, TensorShape* out, std::string* error) {
        size_t rank = 0;
        if (!Ok(api, api->GetTensorElementType(tensor, &out->type), error)) return false;
        if (!Ok(api, api->GetDimensionsCount(tensor, &rank), error)) return false;
        out->dims.assign(rank, 0);
        if (rank == 0) return true;
        return Ok(api, api->GetDimensions(tensor, out->dims.data(), rank), error);
    }

    bool ReadIo(std::string* error) {
        OrtAllocator* allocator = nullptr;
        if (!Ok(api, api->GetAllocatorWithDefaultOptions(&allocator), error)) return false;
        size_t count = 0;
        if (!Ok(api, api->SessionGetInputCount(session, &count), error) || count != 1) {
            SetError(error, "去摩尔纹模型应当只有一个输入。");
            return false;
        }
        char* name = nullptr;
        if (!Ok(api, api->SessionGetInputName(session, 0, allocator, &name), error)) return false;
        input_name = name;
        allocator->Free(allocator, name);

        OrtTypeInfo* type = nullptr;
        if (!Ok(api, api->SessionGetInputTypeInfo(session, 0, &type), error)) return false;
        const OrtTensorTypeAndShapeInfo* tensor = nullptr;
        const bool input_ok = Ok(api, api->CastTypeInfoToTensorInfo(type, &tensor), error) &&
            tensor != nullptr && ReadTensor(tensor, &input, error);
        api->ReleaseTypeInfo(type);
        if (!input_ok) return false;

        if (!Ok(api, api->SessionGetOutputCount(session, &count), error) || count != 1) {
            SetError(error, "去摩尔纹模型应当只有一个输出。");
            return false;
        }
        if (!Ok(api, api->SessionGetOutputName(session, 0, allocator, &name), error)) return false;
        output_name = name;
        allocator->Free(allocator, name);
        type = nullptr;
        if (!Ok(api, api->SessionGetOutputTypeInfo(session, 0, &type), error)) return false;
        tensor = nullptr;
        const bool output_ok = Ok(api, api->CastTypeInfoToTensorInfo(type, &tensor), error) &&
            tensor != nullptr && ReadTensor(tensor, &output, error);
        api->ReleaseTypeInfo(type);
        if (!output_ok) return false;

        if (input.dims.size() != 4 || output.dims.size() != 4) {
            SetError(error, "去摩尔纹模型形状不是 4 维：[1,3,H,W] → [1,3,H,W]。");
            return false;
        }
        input_nhwc = input.dims[3] == 3 && input.dims[1] != 3;
        output_nhwc = output.dims[3] == 3 && output.dims[1] != 3;
        const int64_t in_channels = input_nhwc ? input.dims[3] : input.dims[1];
        const int64_t out_channels = output_nhwc ? output.dims[3] : output.dims[1];
        height = static_cast<int>(input_nhwc ? input.dims[1] : input.dims[2]);
        width = static_cast<int>(input_nhwc ? input.dims[2] : input.dims[3]);
        if (in_channels != 3 || out_channels != 3 || height <= 0 || width <= 0 ||
            height % 16 != 0 || width % 16 != 0) {
            SetError(error, "去摩尔纹模型输入应为 [1,3,S,S]（S 为 16 的倍数），实际 [1," +
                                std::to_string(in_channels) + "," + std::to_string(height) + "," +
                                std::to_string(width) + "]。");
            return false;
        }
        return true;
    }

    bool Run(const std::vector<float>& values, std::vector<float>* output_values, std::string* error) {
        const size_t count = static_cast<size_t>(height) * width * 3;
        if (values.size() != count) {
            SetError(error, "去摩尔纹输入缓冲尺寸与模型不一致。");
            return false;
        }
        const bool half = input.type == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT16;
        std::vector<uint16_t> halves;
        const void* data = values.data();
        size_t bytes = values.size() * sizeof(float);
        if (half) {
            halves.resize(values.size());
            for (size_t i = 0; i < values.size(); ++i) halves[i] = FloatToHalf(values[i]);
            data = halves.data();
            bytes = halves.size() * sizeof(uint16_t);
        }

        OrtValue* input_value = nullptr;
        OrtValue* result = nullptr;
        const auto release = [this](OrtValue* tensor) { if (tensor != nullptr) api->ReleaseValue(tensor); };
        bool success = false;
        do {
            OrtStatus* status = api->CreateTensorWithDataAsOrtValue(
                memory, const_cast<void*>(data), bytes, input.dims.data(), input.dims.size(), input.type,
                &input_value);
            const std::unique_ptr<OrtValue, decltype(release)> input_guard(input_value, release);
            if (!Ok(api, status, error)) break;
            const char* names[1] = {input_name.c_str()};
            const OrtValue* inputs[1] = {input_value};
            const char* out_name = output_name.c_str();
            status = api->Run(session, nullptr, names, inputs, 1, &out_name, 1, &result);
            const std::unique_ptr<OrtValue, decltype(release)> output_guard(result, release);
            if (!Ok(api, status, error)) break;

            OrtTensorTypeAndShapeInfo* info = nullptr;
            if (!Ok(api, api->GetTensorTypeAndShape(result, &info), error)) break;
            size_t output_count = 0;
            ONNXTensorElementDataType element{};
            OrtStatus* type_status = api->GetTensorElementType(info, &element);
            OrtStatus* count_status = api->GetTensorShapeElementCount(info, &output_count);
            api->ReleaseTensorTypeAndShapeInfo(info);
            const bool type_ok = Ok(api, type_status, error);
            if (!Ok(api, count_status, error) || !type_ok) break;
            if (output_count != count) {
                SetError(error, "去摩尔纹输出尺寸与输入不一致。");
                break;
            }
            void* raw = nullptr;
            if (!Ok(api, api->GetTensorMutableData(result, &raw), error)) break;
            output_values->resize(output_count);
            if (element == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT) {
                std::memcpy(output_values->data(), raw, output_count * sizeof(float));
            } else if (element == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT16) {
                const uint16_t* source = static_cast<const uint16_t*>(raw);
                for (size_t i = 0; i < output_count; ++i) (*output_values)[i] = HalfToFloat(source[i]);
            } else {
                SetError(error, "去摩尔纹输出不是 float32 / float16 张量。");
                break;
            }
            success = true;
        } while (false);
        return success;
    }
};

float SmoothStep(int value, int ramp) {
    if (ramp <= 0) return 1.f;
    const float t = std::min(std::max(static_cast<float>(value) / ramp, 0.f), 1.f);
    return t * t * (3.f - 2.f * t);
}

class OrtMoireEngine final : public MoireEngine {
public:
    bool Init(const std::string& path, std::string* error) {
        if (!runner_.Init(path, error)) return false;
        LogLine(kLogInfo, "去摩尔纹模型已就绪：输入 " + std::to_string(runner_.width) + "×" +
                              std::to_string(runner_.height));
        return true;
    }

    int InputSize() const override { return std::min(runner_.width, runner_.height); }

    bool Remove(const RgbBuffer& image, RgbBuffer* out, std::string* error,
                const std::function<bool()>& canceled) override {
        if (!image.Valid()) {
            SetError(error, "待去摩尔纹图像为空。");
            return false;
        }
        const int W = image.width;
        const int H = image.height;
        const int S = InputSize();
        if (S <= 0) {
            SetError(error, "去摩尔纹模型输入尺寸无效。");
            return false;
        }
        out->width = W;
        out->height = H;
        out->pixels.assign(static_cast<size_t>(W) * H * 3, 255);

        const int halo = std::min(kDefaultHalo, S / 4);
        const int core = std::max(1, S - halo * 2);
        const int feather = std::min(kDefaultFeather, halo);
        const int stride = std::max(1, core - feather);
        const size_t plane = static_cast<size_t>(runner_.height) * runner_.width;
        std::vector<float> input(plane * 3);
        std::vector<float> output;
        int tiles = 0;
        const auto started = std::chrono::steady_clock::now();

        for (int top = 0; top < H; top += stride) {
            for (int left = 0; left < W; left += stride) {
                if (canceled && canceled()) {
                    SetError(error, "已取消去摩尔纹。");
                    return false;
                }
                const int core_w = std::min(core, W - left);
                const int core_h = std::min(core, H - top);
                const int exp_x = std::max(0, left - halo);
                const int exp_y = std::max(0, top - halo);
                const int exp_r = std::min(W, left + core_w + halo);
                const int exp_b = std::min(H, top + core_h + halo);
                if (exp_r <= exp_x || exp_b <= exp_y) continue;
                const int dx = left - exp_x;
                const int dy = top - exp_y;

                // 边缘复制填满固定输入画布：贴边时把最近的一行/列复制出去。
                for (int y = 0; y < runner_.height; ++y) {
                    const int sy = std::clamp(exp_y + (y - dy), exp_y, exp_b - 1);
                    for (int x = 0; x < runner_.width; ++x) {
                        const int sx = std::clamp(exp_x + (x - dx), exp_x, exp_r - 1);
                        const uint8_t* pixel = &image.pixels[(static_cast<size_t>(sy) * W + sx) * 3];
                        const size_t index = static_cast<size_t>(y) * runner_.width + x;
                        for (int c = 0; c < 3; ++c) {
                            input[c * plane + index] = static_cast<float>(pixel[c]) / 255.f;
                        }
                    }
                }

                // 输入核心区均值（0–1），用于抵消全局池化带来的块间色差。
                float input_mean[3] = {0.f, 0.f, 0.f};
                for (int y = 0; y < core_h; ++y) {
                    for (int x = 0; x < core_w; ++x) {
                        const size_t index = static_cast<size_t>(dy + y) * runner_.width + (dx + x);
                        for (int c = 0; c < 3; ++c) input_mean[c] += input[c * plane + index];
                    }
                }
                const float pixels = static_cast<float>(std::max(1, core_w * core_h));
                for (float& value : input_mean) value /= pixels;

                if (!runner_.Run(input, &output, error)) return false;

                float output_mean[3] = {0.f, 0.f, 0.f};
                for (size_t i = 0; i < plane; ++i) {
                    for (int c = 0; c < 3; ++c) output_mean[c] += output[c * plane + i];
                }
                for (float& value : output_mean) value /= static_cast<float>(plane);
                float shift[3];
                for (int c = 0; c < 3; ++c) shift[c] = input_mean[c] - output_mean[c];

                for (int y = 0; y < core_h; ++y) {
                    const float ay = top == 0 ? 1.f : SmoothStep(std::min(y, feather), feather);
                    const int gy = top + y;
                    for (int x = 0; x < core_w; ++x) {
                        const float ax = left == 0 ? 1.f : SmoothStep(std::min(x, feather), feather);
                        const float alpha = ax * ay;
                        const int gx = left + x;
                        const size_t src = static_cast<size_t>(dy + y) * runner_.width + (dx + x);
                        uint8_t* dst = &out->pixels[(static_cast<size_t>(gy) * W + gx) * 3];
                        for (int c = 0; c < 3; ++c) {
                            const float value = std::clamp(output[c * plane + src] + shift[c], 0.f, 1.f);
                            const float blended = alpha * value * 255.f + (1.f - alpha) * dst[c];
                            dst[c] = static_cast<uint8_t>(std::clamp(blended + 0.5f, 0.f, 255.f));
                        }
                    }
                }
                ++tiles;
            }
        }

        const auto millis = std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now() - started).count();
        LogLine(kLogInfo, "去摩尔纹完成：" + std::to_string(W) + "×" + std::to_string(H) + "，" +
                              std::to_string(tiles) + " 块，" + std::to_string(millis) + " ms");
        return true;
    }

private:
    MoireRunner runner_;
};

#endif  // VLCORE_ORT_ENABLED

}  // namespace

bool MoireEngineBuilt() {
#if defined(VLCORE_ORT_ENABLED)
    return true;
#else
    return false;
#endif
}

MoireEngine* CreateOrtMoireEngine(const std::string& model_path, std::string* error) {
#if !defined(VLCORE_ORT_ENABLED)
    (void)model_path;
    SetError(error, "当前构建未编译 ONNX Runtime 去摩尔纹引擎（VLCORE_WITH_ORT）。");
    return nullptr;
#else
    if (model_path.empty()) {
        SetError(error, "尚未选择去摩尔纹模型。");
        return nullptr;
    }
    auto* engine = new OrtMoireEngine();
    std::string init_error;
    if (!engine->Init(model_path, &init_error)) {
        SetError(error, init_error.empty() ? "去摩尔纹模型加载失败。" : init_error);
        delete engine;
        return nullptr;
    }
    return engine;
#endif
}

}  // namespace vlcore
