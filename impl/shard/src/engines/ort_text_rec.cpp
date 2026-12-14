// PP-OCR 系列**文本识别**（CTC / SVTR）的 ONNX Runtime 实现。
//
// 模型 I/O 约定（与 PaddleOCR 官方 `inference.yml` 同源）：
//   x         [1,3,48,W] float32  RGB，等比缩放到高 48、宽不超过 320，右侧补零
//   输出       [1,T,C] float32   逐时间步的类别概率（C = 字符表大小 + 1 个 blank + 可选空格）
// 解码：CTC 贪心（去 blank、去连续重复），字符表由 `LoadRecDict` 从 .txt 读入。
#include "vlcore/ocr.hpp"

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

#include <chrono>
#include <cstdio>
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

void SetError(std::string* error, const std::string& message) {
    if (error != nullptr) *error = message;
}

std::string Format(double seconds) {
    char buffer[32];
    std::snprintf(buffer, sizeof(buffer), "%.2f", seconds);
    return std::string(buffer);
}

#if defined(VLCORE_ORT_ENABLED)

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

bool Ok(const OrtApi* api, OrtStatus* status, std::string* error) {
    if (status == nullptr) return true;
    const char* raw = api->GetErrorMessage(status);
    SetError(error, raw != nullptr ? std::string(raw) : std::string("ONNX Runtime 调用失败"));
    api->ReleaseStatus(status);
    return false;
}

class OrtTextRecEngine final : public TextRecEngine {
public:
    explicit OrtTextRecEngine(const OrtApi* api) : api_(api) {}

    ~OrtTextRecEngine() override {
        if (session_ != nullptr) api_->ReleaseSession(session_);
        if (options_ != nullptr) api_->ReleaseSessionOptions(options_);
        if (memory_ != nullptr) api_->ReleaseMemoryInfo(memory_);
        if (env_ != nullptr) api_->ReleaseEnv(env_);
    }

    bool Init(const std::string& model_path, const std::string& dict_path, std::string* error) {
        if (!LoadRecDict(dict_path, &dict_, error)) return false;
        if (!Ok(api_, api_->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "vlcore-ocr-rec", &env_), error)) return false;
        if (!Ok(api_, api_->CreateSessionOptions(&options_), error)) return false;
        // ORT 的这些 Set* 带 warn_unused_result：不检查返回值在 clang 上会刷警告。
        if (!Ok(api_, api_->SetIntraOpNumThreads(options_, 4), error) ||
            !Ok(api_, api_->SetSessionGraphOptimizationLevel(options_, ORT_ENABLE_ALL), error)) {
            return false;
        }
#if defined(__ANDROID__)
        {
            OrtStatus* nnapi = api_->SessionOptionsAppendExecutionProvider(options_, "NNAPI", nullptr, nullptr, 0);
            if (nnapi != nullptr) {
                api_->ReleaseStatus(nnapi);
                LogLine(kLogWarn, "文本识别：NNAPI 执行后端不可用，使用 CPU。");
            } else {
                LogLine(kLogInfo, "文本识别：已启用 NNAPI 执行后端（由设备调度 NPU / GPU）。");
            }
        }
#endif
#if defined(_WIN32)
        const std::wstring wide = ToOrtPath(model_path);
        if (!Ok(api_, api_->CreateSession(env_, wide.c_str(), options_, &session_), error)) return false;
#else
        if (!Ok(api_, api_->CreateSession(env_, model_path.c_str(), options_, &session_), error)) return false;
#endif
        if (!Ok(api_, api_->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &memory_), error)) return false;
        if (!ReadIoSpec(error)) return false;
        LogLine(kLogInfo, "文本识别模型就绪：字符表 " + std::to_string(dict_.size()) + " 项（CPU EP，4 线程）");
        return true;
    }

    bool Run(const RgbBuffer& crop, std::string* text, float* score, std::string* error) override {
        RecInput input;
        if (!BuildRecInput(crop, &input)) {
            SetError(error, "文本识别预处理失败（裁剪图无效）。");
            return false;
        }

        const int64_t dims[4] = {1, 3, input.height, input.width};
        OrtValue* value = nullptr;
        OrtValue* output = nullptr;
        bool success = false;

        do {
            if (!Ok(api_, api_->CreateTensorWithDataAsOrtValue(
                             memory_, input.chw.data(), input.chw.size() * sizeof(float),
                             dims, 4, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &value), error)) break;

            const char* input_name = input_name_.c_str();
            const char* output_name = output_name_.c_str();
            const auto started = std::chrono::steady_clock::now();
            if (!Ok(api_, api_->Run(session_, nullptr, &input_name, &value, 1,
                                    &output_name, 1, &output), error)) break;
            const double seconds =
                std::chrono::duration<double>(std::chrono::steady_clock::now() - started).count();

            OrtTensorTypeAndShapeInfo* info = nullptr;
            if (!Ok(api_, api_->GetTensorTypeAndShape(output, &info), error)) break;
            size_t dim_count = 0;
            OrtStatus* dim_status = api_->GetDimensionsCount(info, &dim_count);
            std::vector<int64_t> shape(dim_count > 0 ? dim_count : 3, 0);
            OrtStatus* shape_status = dim_status;
            if (shape_status == nullptr && dim_count > 0) {
                shape_status = api_->GetDimensions(info, shape.data(), dim_count);
            }
            size_t count = 0;
            OrtStatus* count_status = api_->GetTensorShapeElementCount(info, &count);
            api_->ReleaseTensorTypeAndShapeInfo(info);
            if (!Ok(api_, count_status, error)) break;
            if (!Ok(api_, shape_status, error)) break;

            // [1,T,C]：T 是时间步，C 是类别数。导出形态偶尔压成 [T,C]，两种都认。
            int steps = 0;
            int classes = 0;
            if (shape.size() >= 3) {
                steps = static_cast<int>(shape[shape.size() - 2]);
                classes = static_cast<int>(shape[shape.size() - 1]);
            } else if (shape.size() == 2) {
                steps = static_cast<int>(shape[0]);
                classes = static_cast<int>(shape[1]);
            }
            if (steps <= 0 || classes <= 0 ||
                count < static_cast<size_t>(steps) * static_cast<size_t>(classes)) {
                SetError(error, "文本识别输出形状不是 [1,T,C]（实际元素数 " + std::to_string(count) + "）。");
                break;
            }

            void* raw = nullptr;
            if (!Ok(api_, api_->GetTensorMutableData(output, &raw), error)) break;

            float confidence = 0.f;
            const std::string decoded = DecodeCtc(static_cast<const float*>(raw), steps, classes,
                                                 dict_, &confidence);
            if (text != nullptr) *text = decoded;
            if (score != nullptr) *score = confidence;
            if (LogActive() && !decoded.empty()) {
                LogLine(kLogDebug, "文本识别：用时 " + Format(seconds) + " s，置信度 " +
                                       Format(static_cast<double>(confidence)) + "，" +
                                       std::to_string(decoded.size()) + " 字节");
            }
            success = true;
        } while (false);

        if (value != nullptr) api_->ReleaseValue(value);
        if (output != nullptr) api_->ReleaseValue(output);
        return success;
    }

private:
    bool ReadIoSpec(std::string* error) {
        OrtAllocator* allocator = nullptr;
        if (!Ok(api_, api_->GetAllocatorWithDefaultOptions(&allocator), error)) return false;

        size_t input_count = 0;
        if (!Ok(api_, api_->SessionGetInputCount(session_, &input_count), error)) return false;
        if (input_count == 0) {
            SetError(error, "文本识别模型没有输入。");
            return false;
        }
        char* input = nullptr;
        if (!Ok(api_, api_->SessionGetInputName(session_, 0, allocator, &input), error)) return false;
        input_name_ = input;
        allocator->Free(allocator, input);

        size_t output_count = 0;
        if (!Ok(api_, api_->SessionGetOutputCount(session_, &output_count), error)) return false;
        if (output_count == 0) {
            SetError(error, "文本识别模型没有输出。");
            return false;
        }
        char* output = nullptr;
        if (!Ok(api_, api_->SessionGetOutputName(session_, 0, allocator, &output), error)) return false;
        output_name_ = output;
        allocator->Free(allocator, output);
        return true;
    }

    const OrtApi* api_{nullptr};
    OrtEnv* env_{nullptr};
    OrtSessionOptions* options_{nullptr};
    OrtSession* session_{nullptr};
    OrtMemoryInfo* memory_{nullptr};
    std::string input_name_;
    std::string output_name_;
    std::vector<std::string> dict_;
};

#endif  // VLCORE_ORT_ENABLED

}  // namespace

bool TextRecEngineBuilt() {
#if defined(VLCORE_ORT_ENABLED)
    return true;
#else
    return false;
#endif
}

TextRecEngine* CreateOrtTextRecEngine(const std::string& model_path, const std::string& dict_path,
                                      std::string* error) {
#if !defined(VLCORE_ORT_ENABLED)
    (void)model_path;
    (void)dict_path;
    SetError(error, "当前构建未编译 ONNX Runtime 文本识别引擎（VLCORE_WITH_ORT）。");
    return nullptr;
#else
    if (model_path.empty()) {
        SetError(error, "尚未选择文本识别模型。");
        return nullptr;
    }
    if (dict_path.empty()) {
        SetError(error, "文本识别模型需要配套的字符表（ppocr_keys_v1.txt / ppocrv5_dict.txt）。");
        return nullptr;
    }
    const OrtApi* api = OrtGetApiBase()->GetApi(ORT_API_VERSION);
    if (api == nullptr) {
        SetError(error, "无法取得 ONNX Runtime API（版本不匹配）。");
        return nullptr;
    }
    auto engine = std::make_unique<OrtTextRecEngine>(api);
    if (!engine->Init(model_path, dict_path, error)) return nullptr;
    return engine.release();
#endif
}

}  // namespace vlcore
