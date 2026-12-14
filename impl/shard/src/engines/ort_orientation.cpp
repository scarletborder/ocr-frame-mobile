// PP-LCNet_x1_0_doc_ori 的 ONNX Runtime 实现（iOS / Android 共用同一份）。
//
// 模型 I/O 约定（严格照官方 PaddleX `inference.yml`，tools/verify_doc_ori_onnx.py 是同源参考）：
//   输入   [1,3,224,224] float32  RGB
//   预处理 ResizeImage(resize_short=256) → CropImage(size=224，**中心**裁)
//          → NormalizeImage(channel_num=3, scale=1/255, mean=[0.485,0.456,0.406],
//                           std=[0.229,0.224,0.225], order='')   —— 即 ImageNet 归一化
//          → ToCHWImage
//   输出   [1,4]  softmax，label_list = ['0','90','180','270']
//
// 两个易错点：
//   · 这一步**不是**「只除以 255」（那是版面模型 PP-DocLayoutV3 的 norm_type=none）；
//     分类模型必须减 ImageNet 均值除标准差，写错会退化成恒定输出某一类。
//   · label 的语义是「把整页**逆时针**转多少度才正立」（PaddleX `rotate_image(img, label)`
//     用 cv2.getRotationMatrix2D，正角 = 逆时针，等价 np.rot90(img, label/90)）。
//     直接喂给 RotateOrthogonal（同为逆时针），不要自己取反 —— 写成顺时针会把 90/270 对调。
//
// 两个已知误判（都来自服务端 `ocr_core/stages/preprocess.py` 的实测记录，这里照抄对策）：
//   · 扫描黑边会改变长宽比、主导分类器的 resize，把 90° 判成 270°（实测 0.48 vs 0.895）
//     → 分类前先裁掉与最外圈同色的黑边（裁切只作用于分类副本，不改工作图）。
//   · 4 类模型在 65–115° 的退化扫描件上会把主标签判成对向 90°（同分 180° 之差）
//     → 置信度 < 0.85 时反查对向角度，看模型是否认为「已经正立」，按边际择优。
#include "vlcore/engines.hpp"

// 与 ort_layout.cpp 同一套三种头文件路径探测。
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
#include <cstdio>
#include <cstdlib>
#include <string>
#include <vector>

#include "vlcore/geometry.hpp"

#if defined(_WIN32)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#endif

namespace vlcore {
namespace {

constexpr int kSide = 224;
constexpr int kResizeShort = 256;
constexpr float kMean[3] = {0.485f, 0.456f, 0.406f};
constexpr float kStd[3] = {0.229f, 0.224f, 0.225f};
constexpr float kScale = 1.f / 255.f;

/// 低置信时的反查阈值，与 ocr_core/stages/preprocess.py 的常量一一对应。
constexpr float kConfident = 0.85f;      // ORIENTATION_CONFIDENT
constexpr float kNormalMargin = 0.05f;   // ORIENTATION_MARGIN
constexpr float kStrongMargin = 0.15f;   // ORIENTATION_STRONG_MARGIN
constexpr float kAlternateMin = 0.55f;   // ORIENTATION_ALTERNATE_MIN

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

std::string Format(double seconds) {
    char buffer[32];
    std::snprintf(buffer, sizeof(buffer), "%.2f", seconds);
    return std::string(buffer);
}

bool Ok(const OrtApi* api, OrtStatus* status, std::string* error) {
    if (status == nullptr) return true;
    const char* raw = api->GetErrorMessage(status);
    SetError(error, raw != nullptr ? std::string(raw) : std::string("ONNX Runtime 调用失败"));
    api->ReleaseStatus(status);
    return false;
}

/// 裁掉与最外圈同色的扫描黑边（**只用于分类副本**，不改工作图）。
/// 照抄 ocr_core/stages/preprocess.py::border_bounds：裁切超过 10% 就放弃，
/// 避免把稀疏文本页裁成空白。
RgbBuffer TrimDarkBorder(const RgbBuffer& page) {
    if (!page.Valid() || page.width < 64 || page.height < 64) return page;

    const int step = std::max(1, std::max(page.width, page.height) / 512);
    const auto luma_at = [&](int x, int y) {
        const uint8_t* pixel = page.pixels.data() + (static_cast<size_t>(y) * page.width + x) * 3;
        return (static_cast<int>(pixel[0]) * 299 + static_cast<int>(pixel[1]) * 587 +
                static_cast<int>(pixel[2]) * 114) / 1000;
    };

    std::vector<int> border_samples;
    for (int depth = 0; depth < 3; depth++) {
        for (int x = 0; x < page.width; x += std::max(1, page.width / 24)) {
            border_samples.push_back(luma_at(x, depth));
            border_samples.push_back(luma_at(x, page.height - 1 - depth));
        }
        for (int y = 0; y < page.height; y += std::max(1, page.height / 24)) {
            border_samples.push_back(luma_at(depth, y));
            border_samples.push_back(luma_at(page.width - 1 - depth, y));
        }
    }
    if (border_samples.empty()) return page;
    std::nth_element(border_samples.begin(), border_samples.begin() + border_samples.size() / 2,
                     border_samples.end());
    const int border = border_samples[border_samples.size() / 2];

    const int cols = (page.width + step - 1) / step;
    const int rows = (page.height + step - 1) / step;
    std::vector<int> row_hits(static_cast<size_t>(rows), 0);
    std::vector<int> col_hits(static_cast<size_t>(cols), 0);
    for (int gy = 0; gy < rows; gy++) {
        const int y = std::min(page.height - 1, gy * step);
        for (int gx = 0; gx < cols; gx++) {
            const int x = std::min(page.width - 1, gx * step);
            if (std::abs(luma_at(x, y) - border) > 30) {
                row_hits[static_cast<size_t>(gy)] += 1;
                col_hits[static_cast<size_t>(gx)] += 1;
            }
        }
    }

    const int row_min = std::max(1, static_cast<int>(cols * 0.005));
    const int col_min = std::max(1, static_cast<int>(rows * 0.005));
    int first_row = -1, last_row = -1, first_col = -1, last_col = -1;
    for (int i = 0; i < rows; i++) {
        if (row_hits[static_cast<size_t>(i)] > row_min) {
            if (first_row < 0) first_row = i;
            last_row = i;
        }
    }
    for (int i = 0; i < cols; i++) {
        if (col_hits[static_cast<size_t>(i)] > col_min) {
            if (first_col < 0) first_col = i;
            last_col = i;
        }
    }
    if (first_row < 0 || first_col < 0) return page;

    const int x0 = std::max(0, first_col * step - 4);
    const int y0 = std::max(0, first_row * step - 4);
    const int x1 = std::min(page.width, last_col * step + 5);
    const int y1 = std::min(page.height, last_row * step + 5);
    if (x0 > page.width * 0.1 || y0 > page.height * 0.1 || x1 < page.width * 0.9 ||
        y1 < page.height * 0.9) {
        return page;   // 会裁掉超过 10%：判为「不是黑边」
    }
    if (x0 == 0 && y0 == 0 && x1 == page.width && y1 == page.height) return page;

    RgbBuffer cropped = CropRgb(page, Rect{static_cast<float>(x0), static_cast<float>(y0),
                                           static_cast<float>(x1), static_cast<float>(y1)}, 0.f);
    return cropped.Valid() ? cropped : page;
}

class OrtOrientationEngine final : public OrientationEngine {
public:
    explicit OrtOrientationEngine(const OrtApi* api) : api_(api) {}

    ~OrtOrientationEngine() override {
        if (session_ != nullptr) api_->ReleaseSession(session_);
        if (options_ != nullptr) api_->ReleaseSessionOptions(options_);
        if (memory_ != nullptr) api_->ReleaseMemoryInfo(memory_);
        if (env_ != nullptr) api_->ReleaseEnv(env_);
    }

    bool Init(const std::string& path, std::string* error) {
        const auto started = std::chrono::steady_clock::now();
        if (!Ok(api_, api_->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "vlcore-ori", &env_), error)) return false;
        if (!Ok(api_, api_->CreateSessionOptions(&options_), error)) return false;
        api_->SetIntraOpNumThreads(options_, 2);
        api_->SetSessionGraphOptimizationLevel(options_, ORT_ENABLE_ALL);
#if defined(__ANDROID__)
        {
            OrtStatus* nnapi = api_->SessionOptionsAppendExecutionProvider(options_, "NNAPI", nullptr, nullptr, 0);
            if (nnapi != nullptr) {
                api_->ReleaseStatus(nnapi);
                LogLine(kLogWarn, "方向模型：NNAPI 执行后端不可用，使用 CPU。");
            } else {
                LogLine(kLogInfo, "方向模型：已启用 NNAPI 执行后端（由设备调度 NPU / GPU）。");
            }
        }
#endif
#if defined(_WIN32)
        const std::wstring wide_path = ToOrtPath(path);
        if (!Ok(api_, api_->CreateSession(env_, wide_path.c_str(), options_, &session_), error)) return false;
#else
        if (!Ok(api_, api_->CreateSession(env_, path.c_str(), options_, &session_), error)) return false;
#endif
        if (!Ok(api_, api_->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &memory_), error)) return false;
        if (!ReadIoSpec(error)) return false;
        const double seconds =
            std::chrono::duration<double>(std::chrono::steady_clock::now() - started).count();
        LogLine(kLogInfo, "方向模型就绪：输入 " + input_name_ + "，输出 " + output_name_ +
                              "，用时 " + Format(seconds) + " s（CPU EP，2 线程）");
        return true;
    }

    /// 完整策略：去黑边 → 主标签 → 低置信时反查对向角度。
    bool Classify(const RgbBuffer& page, int* ccw_degrees, float* confidence,
                  std::string* error) override {
        if (!page.Valid()) {
            SetError(error, "方向分类输入为空。");
            return false;
        }

        const RgbBuffer clean = TrimDarkBorder(page);
        int primary = 0;
        float score = 0.f;
        if (!ClassifyOnce(clean, &primary, &score, error)) return false;

        int chosen = primary;
        float chosen_score = score;
        std::string strategy = "primary";

        if (score < kConfident) {
            const int alternate = (primary + 180) % 360;
            const int candidates[2] = {primary, alternate};
            // 反查只需要 256 短边的信息量：先缩小再旋转，避免在 12MP 图上做两次全页拷贝。
            const RgbBuffer probe = LimitPixels(clean, 512 * 512);
            float upright[2] = {-1.f, -1.f};
            for (int i = 0; i < 2; i++) {
                const RgbBuffer rotated = RotateOrthogonal(probe, candidates[i]);
                int label = -1;
                float label_score = 0.f;
                if (ClassifyOnce(rotated, &label, &label_score, nullptr) && label == 0) {
                    upright[i] = label_score;
                }
            }
            const bool primary_upright = upright[0] >= 0.f;
            const float margin = primary_upright ? kStrongMargin : kNormalMargin;
            const float baseline = primary_upright ? upright[0] : -1.f;
            if (upright[1] > upright[0] && upright[1] >= kAlternateMin &&
                upright[1] > baseline + margin) {
                chosen = candidates[1];
                chosen_score = upright[1];
                strategy = "reverse_recheck";
            }
        }

        *ccw_degrees = chosen;
        *confidence = chosen_score;
        LogLine(kLogInfo, "方向分类：" + std::to_string(chosen) + "°（逆时针修正，置信度 " +
                              Format(chosen_score) + "，策略 " + strategy +
                              (clean.width != page.width || clean.height != page.height
                                   ? "，分类前裁掉黑边"
                                   : "") + "）");
        return true;
    }

    /// 单次推理：预处理 + 前向 + softmax/argmax。不含任何策略。
    bool ClassifyOnce(const RgbBuffer& page, int* ccw_degrees, float* confidence,
                      std::string* error) {
        if (!page.Valid()) {
            SetError(error, "方向分类输入为空。");
            return false;
        }

        std::vector<float> chw;
        if (!BuildInput(page, &chw)) {
            SetError(error, "方向分类预处理失败（图像过小）。");
            return false;
        }

        const int64_t dims[4] = {1, 3, kSide, kSide};
        OrtValue* input = nullptr;
        OrtValue* output = nullptr;
        bool success = false;
        do {
            if (!Ok(api_, api_->CreateTensorWithDataAsOrtValue(memory_, chw.data(),
                                                               chw.size() * sizeof(float), dims, 4,
                                                               ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,
                                                               &input), error)) break;
            const char* input_name = input_name_.c_str();
            const char* output_name = output_name_.c_str();
            const auto started = std::chrono::steady_clock::now();
            if (!Ok(api_, api_->Run(session_, nullptr, &input_name, &input, 1, &output_name, 1,
                                    &output), error)) break;
            const double seconds =
                std::chrono::duration<double>(std::chrono::steady_clock::now() - started).count();

            OrtTensorTypeAndShapeInfo* info = nullptr;
            if (!Ok(api_, api_->GetTensorTypeAndShape(output, &info), error)) break;
            size_t count = 0;
            OrtStatus* count_status = api_->GetTensorShapeElementCount(info, &count);
            api_->ReleaseTensorTypeAndShapeInfo(info);
            if (!Ok(api_, count_status, error)) break;
            if (count < 4) {
                SetError(error, "方向模型输出不是 4 类（实际 " + std::to_string(count) + " 个值）。");
                break;
            }

            void* raw = nullptr;
            if (!Ok(api_, api_->GetTensorMutableData(output, &raw), error)) break;
            float scores[4];
            const float* data = static_cast<const float*>(raw);
            for (int i = 0; i < 4; i++) scores[i] = data[i];

            // PaddleX 导出的图一般已含 softmax；若明显不是概率分布就自己补一次。
            float sum = 0.f;
            bool in_range = true;
            for (float value : scores) {
                sum += value;
                if (value < 0.f || value > 1.f) in_range = false;
            }
            if (!in_range || std::fabs(sum - 1.f) > 0.2f) {
                float maximum = scores[0];
                for (int i = 1; i < 4; i++) maximum = std::max(maximum, scores[i]);
                float total = 0.f;
                for (int i = 0; i < 4; i++) {
                    scores[i] = std::exp(scores[i] - maximum);
                    total += scores[i];
                }
                if (total > 0.f) {
                    for (int i = 0; i < 4; i++) scores[i] /= total;
                }
                sum = 1.f;
            }

            int best = 0;
            for (int i = 1; i < 4; i++) {
                if (scores[i] > scores[best]) best = i;
            }
            static const int kAngles[4] = {0, 90, 180, 270};
            *ccw_degrees = kAngles[best];
            *confidence = scores[best];

            LogLine(kLogDebug, "方向单次推理：" + std::to_string(kAngles[best]) + "°（用时 " +
                                   Format(seconds) + " s，四类 " +
                                   Format(static_cast<double>(scores[0])) + "/" +
                                   Format(static_cast<double>(scores[1])) + "/" +
                                   Format(static_cast<double>(scores[2])) + "/" +
                                   Format(static_cast<double>(scores[3])) + "）");
            success = true;
        } while (false);

        if (input != nullptr) api_->ReleaseValue(input);
        if (output != nullptr) api_->ReleaseValue(output);
        return success;
    }

private:
    /// 官方预处理：短边缩到 256 → 中心裁 224 → /255 → (x - mean) / std → CHW。
    bool BuildInput(const RgbBuffer& page, std::vector<float>* out) const {
        const int short_side = std::min(page.width, page.height);
        if (short_side < 16) return false;
        const double factor = static_cast<double>(kResizeShort) / short_side;
        const int resized_w = std::max(kSide, static_cast<int>(std::lround(page.width * factor)));
        const int resized_h = std::max(kSide, static_cast<int>(std::lround(page.height * factor)));
        // 裁切框在「缩放后图像」里的左上角（中心裁）
        const double crop_x = (resized_w - kSide) * 0.5;
        const double crop_y = (resized_h - kSide) * 0.5;
        const double scale_x = static_cast<double>(page.width) / resized_w;
        const double scale_y = static_cast<double>(page.height) / resized_h;

        const size_t plane = static_cast<size_t>(kSide) * kSide;
        out->assign(plane * 3, 0.f);

        for (int y = 0; y < kSide; y++) {
            const double sy = (crop_y + y + 0.5) * scale_y - 0.5;
            for (int x = 0; x < kSide; x++) {
                const double sx = (crop_x + x + 0.5) * scale_x - 0.5;
                uint8_t rgb[3] = {0, 0, 0};
                SampleRgb(page, static_cast<float>(sx), static_cast<float>(sy), rgb);
                const size_t index = static_cast<size_t>(y) * kSide + x;
                for (int c = 0; c < 3; c++) {
                    const float value = static_cast<float>(rgb[c]) * kScale;
                    (*out)[c * plane + index] = (value - kMean[c]) / kStd[c];
                }
            }
        }
        return true;
    }

    /// 输入挑 3×224×224 的那个；输出挑元素数 4（或最后一维 4）的那个。
    bool ReadIoSpec(std::string* error) {
        OrtAllocator* allocator = nullptr;
        if (!Ok(api_, api_->GetAllocatorWithDefaultOptions(&allocator), error)) return false;

        size_t input_count = 0;
        if (!Ok(api_, api_->SessionGetInputCount(session_, &input_count), error)) return false;
        for (size_t i = 0; i < input_count; i++) {
            char* name = nullptr;
            if (!Ok(api_, api_->SessionGetInputName(session_, i, allocator, &name), error)) return false;
            const std::string candidate(name);
            allocator->Free(allocator, name);

            bool matched = false;
            OrtTypeInfo* type_info = nullptr;
            if (api_->SessionGetInputTypeInfo(session_, i, &type_info) == nullptr && type_info != nullptr) {
                const OrtTensorTypeAndShapeInfo* tensor_info = nullptr;
                if (api_->CastTypeInfoToTensorInfo(type_info, &tensor_info) == nullptr && tensor_info != nullptr) {
                    size_t count = 0;
                    if (api_->GetTensorShapeElementCount(tensor_info, &count) == nullptr) {
                        matched = count == 3u * kSide * kSide;
                    }
                }
                api_->ReleaseTypeInfo(type_info);
            }
            if (matched || input_name_.empty()) input_name_ = candidate;
        }

        size_t output_count = 0;
        if (!Ok(api_, api_->SessionGetOutputCount(session_, &output_count), error)) return false;
        for (size_t i = 0; i < output_count; i++) {
            char* name = nullptr;
            if (!Ok(api_, api_->SessionGetOutputName(session_, i, allocator, &name), error)) return false;
            const std::string candidate(name);
            allocator->Free(allocator, name);

            bool matched = false;
            OrtTypeInfo* type_info = nullptr;
            if (api_->SessionGetOutputTypeInfo(session_, i, &type_info) == nullptr && type_info != nullptr) {
                const OrtTensorTypeAndShapeInfo* tensor_info = nullptr;
                if (api_->CastTypeInfoToTensorInfo(type_info, &tensor_info) == nullptr && tensor_info != nullptr) {
                    size_t count = 0;
                    if (api_->GetTensorShapeElementCount(tensor_info, &count) == nullptr) {
                        matched = count == 4;
                    }
                }
                api_->ReleaseTypeInfo(type_info);
            }
            if (matched || output_name_.empty()) output_name_ = candidate;
            if (matched) break;
        }

        if (input_name_.empty() || output_name_.empty()) {
            SetError(error, "方向模型没有可用的输入/输出（期望 3x224x224 → 4 类）。");
            return false;
        }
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

bool OrientationEngineBuilt() {
#if defined(VLCORE_ORT_ENABLED)
    return true;
#else
    return false;
#endif
}

OrientationEngine* CreateOrtOrientationEngine(const std::string& model_path, std::string* error) {
#if !defined(VLCORE_ORT_ENABLED)
    (void)model_path;
    SetError(error, "当前构建未编译 ONNX Runtime 方向分类引擎（VLCORE_WITH_ORT）。");
    return nullptr;
#else
    if (model_path.empty()) {
        SetError(error, "尚未选择方向分类模型。");
        return nullptr;
    }
    const OrtApi* api = OrtGetApiBase()->GetApi(ORT_API_VERSION);
    if (api == nullptr) {
        SetError(error, "ONNX Runtime 版本不兼容（GetApi 失败）。");
        return nullptr;
    }
    auto* engine = new OrtOrientationEngine(api);
    std::string init_error;
    if (!engine->Init(model_path, &init_error)) {
        SetError(error, init_error.empty() ? "方向分类模型加载失败。" : init_error);
        delete engine;
        return nullptr;
    }
    return engine;
#endif
}

}  // namespace vlcore
