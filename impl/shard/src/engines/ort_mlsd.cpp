// M-LSD（Mobile Line Segment Detection）ONNX Runtime 实现。
//
// 模型来自官方 tflite（`M-LSD_{320,512}_{tiny,large}_{fp16,fp32}.tflite`），
// 由 `impl/ios/tools/export_mlsd_onnx.py` 只导出 CNN 主干：
//
//   input  : [1,4,H,W]  RGB + 常量 alpha，0–255（图内自带 /255-0.5）
//   output : [1,16,H/2,W/2]  ch7 = 中心点 logits，ch8–11 = 两端点位移
//
// **分辨率、输入布局、数值精度全部从模型读出来**：tiny 的解码头是 1/4 分辨率再双线性放大，
// large 是 1/2；fp16 模型的 I/O 也可能是 float16。量化等级只影响权重，不影响这里的流程。
//
// 后处理（找峰 → 解码线段 → 拟合四边形）与 `impl/ios/tools/verify_mlsd_onnx.py` 同源，
// 线段→四边形那一半在 src/frame_lines.cpp。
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

#include "vlcore/frame_lines.hpp"

namespace vlcore {
namespace {

constexpr float kPi = 3.14159265358979323846f;
constexpr float kScoreThreshold = 0.10f;   // 中心点分数下限
constexpr float kDistThreshold = 20.f;     // 线段长度下限（半分辨率尺度）
constexpr int kTopPoints = 200;            // 与官方 tflite 的 TopK(k=200) 一致
constexpr int kCenterChannel = 7;          // raw map 的第 7 通道是中心点 logits
constexpr int kFirstDispChannel = 8;       // 第 8–11 通道是两端点位移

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

/// float16 → float32（ORT 可能把 fp16 模型的输出也做成 float16）。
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

/// 一次会话 + 一次推理所需的最小 ORT 封装（与 ort_scan.cpp 的 OrtRunner 同构，独立一份，
/// 因为那边的 runner 还带着 CoreML / 分块 / 外部权重等扫描三件套专属逻辑）。
struct MlsdRunner {
    const OrtApi* api{nullptr};
    OrtEnv* env{nullptr};
    OrtSessionOptions* options{nullptr};
    OrtSession* session{nullptr};
    OrtMemoryInfo* memory{nullptr};
    std::string input_name;
    std::string output_name;
    TensorShape input;
    TensorShape output;
    int side{0};          // 模型输入边长
    bool input_nhwc{false};
    bool output_nhwc{false};

    ~MlsdRunner() {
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
        if (!Ok(api, api->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "vlcore-mlsd", &env), error)) return false;
        if (!Ok(api, api->CreateSessionOptions(&options), error)) return false;
        if (!Ok(api, api->SetIntraOpNumThreads(options, 2), error) ||
            !Ok(api, api->SetSessionGraphOptimizationLevel(options, ORT_ENABLE_ALL), error)) return false;
#if defined(__ANDROID__)
        {
            OrtStatus* nnapi = api->SessionOptionsAppendExecutionProvider(options, "NNAPI", nullptr, nullptr, 0);
            if (nnapi != nullptr) {
                api->ReleaseStatus(nnapi);
                LogLine(kLogWarn, "M-LSD：NNAPI 执行后端不可用，使用 CPU。");
            } else {
                LogLine(kLogInfo, "M-LSD：已启用 NNAPI 执行后端（由设备调度 NPU / GPU）。");
            }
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
        if (!ReadIo(error)) return false;
        return true;
    }

    bool ReadIo(std::string* error) {
        OrtAllocator* allocator = nullptr;
        if (!Ok(api, api->GetAllocatorWithDefaultOptions(&allocator), error)) return false;
        size_t count = 0;
        if (!Ok(api, api->SessionGetInputCount(session, &count), error) || count != 1) {
            SetError(error, "M-LSD 模型应当只有一个输入。");
            return false;
        }
        char* name = nullptr;
        if (!Ok(api, api->SessionGetInputName(session, 0, allocator, &name), error)) return false;
        input_name = name;
        allocator->Free(allocator, name);

        OrtTypeInfo* type = nullptr;
        if (!Ok(api, api->SessionGetInputTypeInfo(session, 0, &type), error)) return false;
        const OrtTensorTypeAndShapeInfo* tensor = nullptr;
        const bool shape_ok = Ok(api, api->CastTypeInfoToTensorInfo(type, &tensor), error) && tensor != nullptr &&
            ReadTensor(tensor, &input, error);
        api->ReleaseTypeInfo(type);
        if (!shape_ok) return false;

        if (!Ok(api, api->SessionGetOutputCount(session, &count), error) || count != 1) {
            SetError(error, "M-LSD 模型应当只有一个输出（16 通道 raw map）。");
            return false;
        }
        if (!Ok(api, api->SessionGetOutputName(session, 0, allocator, &name), error)) return false;
        output_name = name;
        allocator->Free(allocator, name);
        type = nullptr;
        if (!Ok(api, api->SessionGetOutputTypeInfo(session, 0, &type), error)) return false;
        tensor = nullptr;
        const bool out_ok = Ok(api, api->CastTypeInfoToTensorInfo(type, &tensor), error) && tensor != nullptr &&
            ReadTensor(tensor, &output, error);
        api->ReleaseTypeInfo(type);
        if (!out_ok) return false;

        if (input.dims.size() != 4 || output.dims.size() != 4) {
            SetError(error, "M-LSD 模型形状不是 4 维：[1,4,H,W] → [1,16,h,w]。");
            return false;
        }
        input_nhwc = input.dims[3] == 4 && input.dims[1] != 4;
        output_nhwc = output.dims[3] == 16 && output.dims[1] != 16;
        const int64_t in_channel = input_nhwc ? input.dims[3] : input.dims[1];
        const int64_t out_channel = output_nhwc ? output.dims[3] : output.dims[1];
        const int64_t side = input_nhwc ? input.dims[1] : input.dims[2];
        if (in_channel != 4 || out_channel != 16 || side <= 0) {
            SetError(error, "M-LSD 模型形状不是 [1,4,H,W] → [1,16,h,w]（通道 4 → 16）。");
            return false;
        }
        this->side = static_cast<int>(side);
        return true;
    }

    bool ReadTensor(const OrtTensorTypeAndShapeInfo* tensor, TensorShape* out, std::string* error) {
        size_t rank = 0;
        if (!Ok(api, api->GetTensorElementType(tensor, &out->type), error)) return false;
        if (!Ok(api, api->GetDimensionsCount(tensor, &rank), error)) return false;
        out->dims.assign(rank, 0);
        if (rank == 0) return true;
        return Ok(api, api->GetDimensions(tensor, out->dims.data(), rank), error);
    }

    /// 输入是 float32 的 CHW/NHWC 0–255（alpha 恒为 255，模型忽略该通道）。
    bool Run(const RgbBuffer& image, std::vector<float>* values, std::vector<int64_t>* dims,
             std::string* error) {
        const size_t plane = static_cast<size_t>(side) * static_cast<size_t>(side);
        const bool half = input.type == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT16;
        std::vector<float> floats(plane * 4);
        for (int y = 0; y < side; ++y) {
            const float sy = (y + 0.5f) * image.height / side - 0.5f;
            for (int x = 0; x < side; ++x) {
                const float sx = (x + 0.5f) * image.width / side - 0.5f;
                uint8_t rgb[3];
                SampleRgb(image, sx, sy, rgb);
                const size_t index = static_cast<size_t>(y) * side + x;
                for (int c = 0; c < 4; ++c) {
                    const float value = c < 3 ? static_cast<float>(rgb[c]) : 255.f;
                    const size_t offset = input_nhwc ? index * 4 + static_cast<size_t>(c)
                                                     : static_cast<size_t>(c) * plane + index;
                    floats[offset] = value;
                }
            }
        }

        std::vector<uint16_t> halves;
        const void* data = floats.data();
        size_t bytes = floats.size() * sizeof(float);
        if (half) {
            halves.resize(floats.size());
            for (size_t i = 0; i < floats.size(); ++i) halves[i] = FloatToHalf(floats[i]);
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
            size_t count = 0;
            ONNXTensorElementDataType element{};
            OrtStatus* type_status = api->GetTensorElementType(info, &element);
            OrtStatus* count_status = api->GetTensorShapeElementCount(info, &count);
            std::vector<int64_t> shape(4, 0);
            OrtStatus* dims_status = api->GetDimensions(info, shape.data(), shape.size());
            api->ReleaseTensorTypeAndShapeInfo(info);
            const bool type_ok = Ok(api, type_status, error);
            if (!Ok(api, count_status, error) || !Ok(api, dims_status, error) || !type_ok) break;
            if (count == 0) {
                SetError(error, "M-LSD 输出为空。");
                break;
            }
            void* raw = nullptr;
            if (!Ok(api, api->GetTensorMutableData(result, &raw), error)) break;
            values->resize(count);
            if (element == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT) {
                std::memcpy(values->data(), raw, count * sizeof(float));
            } else if (element == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT16) {
                const uint16_t* source = static_cast<const uint16_t*>(raw);
                for (size_t i = 0; i < count; ++i) (*values)[i] = HalfToFloat(source[i]);
            } else {
                SetError(error, "M-LSD 输出不是 float32 / float16 张量。");
                break;
            }
            *dims = shape;
            success = true;
        } while (false);
        return success;
    }
};

/// 3x3 局部极大值 + 分数阈值 + 取前 kTopPoints 个（等价于官方图里的 TopK 解码器）。
std::vector<std::pair<int, int>> FindPeaks(const std::vector<float>& center, int width, int height,
                                           std::vector<float>* scores) {
    std::vector<std::pair<int, int>> peaks;
    scores->clear();
    for (int y = 0; y < height; ++y) {
        for (int x = 0; x < width; ++x) {
            const float value = center[static_cast<size_t>(y) * width + x];
            if (!(value > kScoreThreshold)) continue;
            bool is_maximum = true;
            for (int dy = -1; dy <= 1 && is_maximum; ++dy) {
                for (int dx = -1; dx <= 1; ++dx) {
                    const int yy = y + dy;
                    const int xx = x + dx;
                    if (yy < 0 || yy >= height || xx < 0 || xx >= width) continue;
                    if (center[static_cast<size_t>(yy) * width + xx] > value) {
                        is_maximum = false;
                        break;
                    }
                }
            }
            if (!is_maximum) continue;
            peaks.emplace_back(x, y);
            scores->push_back(value);
        }
    }
    std::vector<int> order(peaks.size());
    for (size_t i = 0; i < order.size(); ++i) order[i] = static_cast<int>(i);
    std::stable_sort(order.begin(), order.end(),
                     [&](int a, int b) { return (*scores)[static_cast<size_t>(a)] > (*scores)[static_cast<size_t>(b)]; });
    std::vector<std::pair<int, int>> top;
    std::vector<float> top_scores;
    const size_t limit = std::min(order.size(), static_cast<size_t>(kTopPoints));
    top.reserve(limit);
    top_scores.reserve(limit);
    for (size_t i = 0; i < limit; ++i) {
        top.push_back(peaks[static_cast<size_t>(order[i])]);
        top_scores.push_back((*scores)[static_cast<size_t>(order[i])]);
    }
    *scores = top_scores;
    return top;
}

class OrtMlsdEngine final : public MlsdEngine {
public:
    bool Init(const std::string& path, std::string* error) {
        if (!runner_.Init(path, error)) return false;
        const auto& dims = runner_.output.dims;
        const int64_t map_height = runner_.output_nhwc ? dims[1] : dims[2];
        const int64_t map_width = runner_.output_nhwc ? dims[2] : dims[3];
        LogLine(kLogInfo, "M-LSD 模型已就绪：输入 " + std::to_string(runner_.side) + "×" +
                              std::to_string(runner_.side) + "，raw map " + std::to_string(map_width) + "×" +
                              std::to_string(map_height) + (runner_.input_nhwc ? "，NHWC" : "，NCHW"));
        return true;
    }

    bool Detect(const RgbBuffer& image, QuadNorm* quad, std::string* error) override {
        if (!image.Valid()) {
            SetError(error, "待检测图像为空。");
            return false;
        }
        const auto started = std::chrono::steady_clock::now();
        std::vector<float> raw;
        std::vector<int64_t> dims;
        if (!runner_.Run(image, &raw, &dims, error)) return false;

        const int channel_stride_index = runner_.output_nhwc ? 3 : 1;
        const int height_index = runner_.output_nhwc ? 1 : 2;
        const int width_index = runner_.output_nhwc ? 2 : 3;
        const int channels = static_cast<int>(dims[channel_stride_index]);
        const int height = static_cast<int>(dims[height_index]);
        const int width = static_cast<int>(dims[width_index]);
        if (channels < kFirstDispChannel + 4 || height <= 0 || width <= 0 ||
            raw.size() != static_cast<size_t>(channels) * height * width) {
            SetError(error, "M-LSD 输出维度不符合预期（需要 16 通道 raw map）。");
            return false;
        }
        const size_t plane = static_cast<size_t>(height) * width;
        const auto at = [&](int channel, int y, int x) -> float {
            const size_t index = runner_.output_nhwc
                ? (static_cast<size_t>(y) * width + x) * channels + channel
                : static_cast<size_t>(channel) * plane + static_cast<size_t>(y) * width + x;
            return raw[index];
        };

        std::vector<float> center(plane);
        for (int y = 0; y < height; ++y) {
            for (int x = 0; x < width; ++x) {
                center[static_cast<size_t>(y) * width + x] = 1.f / (1.f + std::exp(-at(kCenterChannel, y, x)));
            }
        }
        std::vector<float> scores;
        const auto peaks = FindPeaks(center, width, height, &scores);

        const float scale = static_cast<float>(runner_.side) / static_cast<float>(height);
        std::vector<LineSegment> segments;
        segments.reserve(peaks.size());
        for (const auto& peak : peaks) {
            const int x = peak.first;
            const int y = peak.second;
            const float dx0 = at(kFirstDispChannel, y, x);
            const float dy0 = at(kFirstDispChannel + 1, y, x);
            const float dx1 = at(kFirstDispChannel + 2, y, x);
            const float dy1 = at(kFirstDispChannel + 3, y, x);
            if (std::hypot(dx0 - dx1, dy0 - dy1) <= kDistThreshold) continue;
            LineSegment segment;
            segment.x0 = (static_cast<float>(x) + dx0) * scale;
            segment.y0 = (static_cast<float>(y) + dy0) * scale;
            segment.x1 = (static_cast<float>(x) + dx1) * scale;
            segment.y1 = (static_cast<float>(y) + dy1) * scale;
            segments.push_back(segment);
        }
        const auto lines = MergeCollinearSegments(segments);
        if (!FitDocumentQuad(lines, runner_.side, quad, error)) {
            LogLine(kLogInfo, "M-LSD：线段 " + std::to_string(segments.size()) + " 条，合并后 " +
                                  std::to_string(lines.size()) + " 条，未拟合出边框");
            return false;
        }
        const auto millis = std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now() - started).count();
        LogLine(kLogInfo, "M-LSD：线段 " + std::to_string(segments.size()) + " 条，合并后 " +
                              std::to_string(lines.size()) + " 条，" + std::to_string(millis) + " ms");
        return true;
    }

private:
    MlsdRunner runner_;
};

#endif  // VLCORE_ORT_ENABLED

}  // namespace

bool MlsdEngineBuilt() {
#if defined(VLCORE_ORT_ENABLED)
    return true;
#else
    return false;
#endif
}

MlsdEngine* CreateOrtMlsdEngine(const std::string& model_path, std::string* error) {
#if !defined(VLCORE_ORT_ENABLED)
    (void)model_path;
    SetError(error, "当前构建未编译 ONNX Runtime 扫描引擎（VLCORE_WITH_ORT）。");
    return nullptr;
#else
    if (model_path.empty()) {
        SetError(error, "尚未选择文档边缘检测模型。");
        return nullptr;
    }
    auto* engine = new OrtMlsdEngine();
    std::string init_error;
    if (!engine->Init(model_path, &init_error)) {
        SetError(error, init_error.empty() ? "文档边缘检测模型加载失败。" : init_error);
        delete engine;
        return nullptr;
    }
    return engine;
#endif
}

}  // namespace vlcore
