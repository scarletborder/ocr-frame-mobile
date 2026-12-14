// PP-OCR 系列**文本检测**（DB / Differentiable Binarization）的 ONNX Runtime 实现。
//
// 模型 I/O 约定（与 PaddleOCR 官方 `inference.yml` 同源）：
//   x         [1,3,H,W] float32  RGB，等比缩放到 limit_side_len 后**补零**到 32 的倍数
//   输出       概率图 [1,1,H,W]，值域 0–1（DB 的 sigmoid 输出）
// 后处理（阈值 → 膨胀 → 连通域 → 最小外接矩形 → box_thresh → unclip）在 `ocr_core.cpp`
// 里实现一次，iOS / Android / 桌面单测共用，本文件只负责张量与推理。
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
#include <cmath>
#include <cstdio>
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

class OrtTextDetEngine final : public TextDetEngine {
public:
    explicit OrtTextDetEngine(const OrtApi* api) : api_(api) {}

    ~OrtTextDetEngine() override {
        if (session_ != nullptr) api_->ReleaseSession(session_);
        if (options_ != nullptr) api_->ReleaseSessionOptions(options_);
        if (memory_ != nullptr) api_->ReleaseMemoryInfo(memory_);
        if (env_ != nullptr) api_->ReleaseEnv(env_);
    }

    bool Init(const std::string& path, std::string* error) {
        if (!Ok(api_, api_->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "vlcore-ocr-det", &env_), error)) return false;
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
                LogLine(kLogWarn, "文本检测：NNAPI 执行后端不可用，使用 CPU。");
            } else {
                LogLine(kLogInfo, "文本检测：已启用 NNAPI 执行后端（由设备调度 NPU / GPU）。");
            }
        }
#endif
#if defined(_WIN32)
        const std::wstring wide = ToOrtPath(path);
        if (!Ok(api_, api_->CreateSession(env_, wide.c_str(), options_, &session_), error)) return false;
#else
        if (!Ok(api_, api_->CreateSession(env_, path.c_str(), options_, &session_), error)) return false;
#endif
        if (!Ok(api_, api_->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &memory_), error)) return false;
        return ReadIoSpec(error);
    }

    bool Run(const RgbBuffer& page, const OcrParams& params,
             std::vector<TextLine>* lines, std::string* error) override {
        DetInput input;
        if (!BuildDetInput(page, params, &input)) {
            SetError(error, "文本检测预处理失败（图片无法解码或尺寸为零）。");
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
            size_t count = 0;
            OrtStatus* count_status = api_->GetTensorShapeElementCount(info, &count);
            api_->ReleaseTensorTypeAndShapeInfo(info);
            if (!Ok(api_, count_status, error)) break;

            void* raw = nullptr;
            if (!Ok(api_, api_->GetTensorMutableData(output, &raw), error)) break;

            const size_t expected = static_cast<size_t>(input.width) * input.height;
            if (count < expected) {
                SetError(error, "文本检测输出尺寸与输入不匹配（期望 " + std::to_string(expected) +
                                    "，实际 " + std::to_string(count) + "）。");
                break;
            }

            const float* prob = static_cast<const float*>(raw);
            std::vector<TextLine> found = DecodeDbBoxes(prob, input.width, input.height, params,
                                                        input.resized_w, input.resized_h,
                                                        page.width, page.height);
            if (lines != nullptr) *lines = found;
            LogLine(kLogInfo, "文本检测：用时 " + Format(seconds) + " s，输入 " +
                                  std::to_string(input.width) + "x" + std::to_string(input.height) +
                                  "，检出 " + std::to_string(found.size()) + " 行");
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
            SetError(error, "文本检测模型没有输入。");
            return false;
        }
        char* input = nullptr;
        if (!Ok(api_, api_->SessionGetInputName(session_, 0, allocator, &input), error)) return false;
        input_name_ = input;
        allocator->Free(allocator, input);

        size_t output_count = 0;
        if (!Ok(api_, api_->SessionGetOutputCount(session_, &output_count), error)) return false;
        if (output_count == 0) {
            SetError(error, "文本检测模型没有输出。");
            return false;
        }
        // DB 只有一个概率图输出；多输出时取第一个（其余是训练期辅助头，导出推理模型后不存在）。
        char* output = nullptr;
        if (!Ok(api_, api_->SessionGetOutputName(session_, 0, allocator, &output), error)) return false;
        output_name_ = output;
        allocator->Free(allocator, output);

        LogLine(kLogInfo, "文本检测模型就绪：输入 " + input_name_ + "，输出 " + output_name_ +
                              "（CPU EP，4 线程）");
        return true;
    }

    const OrtApi* api_{nullptr};
    OrtEnv* env_{nullptr};
    OrtSessionOptions* options_{nullptr};
    OrtSession* session_{nullptr};
    OrtMemoryInfo* memory_{nullptr};
    std::string input_name_;
    std::string output_name_;
};

#endif  // VLCORE_ORT_ENABLED

}  // namespace

bool TextDetEngineBuilt() {
#if defined(VLCORE_ORT_ENABLED)
    return true;
#else
    return false;
#endif
}

TextDetEngine* CreateOrtTextDetEngine(const std::string& model_path, std::string* error) {
#if !defined(VLCORE_ORT_ENABLED)
    (void)model_path;
    SetError(error, "当前构建未编译 ONNX Runtime 文本检测引擎（VLCORE_WITH_ORT）。");
    return nullptr;
#else
    if (model_path.empty()) {
        SetError(error, "尚未选择文本检测模型。");
        return nullptr;
    }
    const OrtApi* api = OrtGetApiBase()->GetApi(ORT_API_VERSION);
    if (api == nullptr) {
        SetError(error, "无法取得 ONNX Runtime API（版本不匹配）。");
        return nullptr;
    }
    auto engine = std::make_unique<OrtTextDetEngine>(api);
    if (!engine->Init(model_path, error)) return nullptr;
    return engine.release();
#endif
}

}  // namespace vlcore
