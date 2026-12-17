// PP-DocLayoutV3 / V4 的 ONNX Runtime 实现（iOS / Android 共用同一份）。
//
// 预处理（严格按官方 `inference.yml`，两版一致，tools/verify_layout_onnx.py 是同一套约定的参考实现）：
//   image        [1,3,800,800] float32  RGB，横竖各自**拉伸**到 800x800（keep_ratio=false，无补边），只 /255
//   im_shape     [1,2] float32          [原图高, 原图宽]
//   scale_factor [1,2] float32          固定 [1,1]
//
// 输出差别（认错列数会把整页坐标读成垃圾，所以列数由张量形状决定，不靠版本号猜）：
//   V3：检测 [N,7] = [class_id, score, x1, y1, x2, y2, order_key]，坐标已是原图像素；
//   V4：检测 [N,10] = [class_id, score, 四点 x,y]（左上→右上→右下→左下），**没有** order_key，
//       阅读顺序改由另出的 qi（每条检测对应的 query 下标）与两个 queries×queries 关系矩阵
//       （rel_logits / roor_logits）在端上按官方 D²RO 解码，
//       此外还有一个页面级形变参数输出（端上暂不使用：四边形已经贴准，形变矫正留给后续）。
//
// 两个坑（都实测过，用官方 pdmodel 直接跑同一页对照）：
//   · 图内后处理是 `origin_shape = im_shape / scale_factor`，再把归一化框乘回 origin_shape，
//     所以喂「原图高宽 + scale_factor=1」得到的就是原图坐标；再传 1/r 或再除一次缩放比会二次缩放。
//   · 预处理必须是「拉伸 + /255」。改成 letterbox + 补 114 + (x/255-mean)/std 后，同一页只剩 3 条
//     候选且整块被当成 image（正文被合成一张大图送去识别 → 文本被截断）。
#include "vlcore/engines.hpp"

// 引擎可用性自动探测。ONNX Runtime 的 iOS 二进制有三种打包形态，头文件路径各不相同：
//   1. 静态 framework（官方 pod archive）：<onnxruntime/onnxruntime_c_api.h>
//   2. 动态 library 型 xcframework：      <onnxruntime/core/session/onnxruntime_c_api.h>
//   3. Android AAR 平铺头：               <onnxruntime_c_api.h>
// 任意一种存在即编译推理路径，否则退化为「工厂返回 nullptr」。
#if defined(VLCORE_WITH_ORT)
#define VLCORE_ORT_ENABLED 1
#elif !defined(VLCORE_WITHOUT_ORT) && \
    (__has_include(<onnxruntime/onnxruntime_c_api.h>) || \
     __has_include(<onnxruntime/core/session/onnxruntime_c_api.h>) || \
     __has_include(<onnxruntime_c_api.h>))
#define VLCORE_ORT_ENABLED 1
#endif

#if defined(VLCORE_ORT_ENABLED)
// MinGW 里 `_stdcall` 预定义成 __attribute__((stdcall))，出现在 ORT 的函数指针声明位置是非法的
// （`void*(__attribute__((stdcall))* Alloc)`）；x64 上 stdcall 与默认约定一致，置空即可。
// 必须在 ORT 头之前处理，桌面端（impl/pc）与 Android NDK 都走这条分支。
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
#include "ort_ep.hpp"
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

#if defined(_WIN32)
/// ONNX Runtime 在 Windows 上把 ORTCHAR_T 定义成 wchar_t，路径必须转成 UTF-16。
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

/// 两位小数的秒数，日志里统一格式。
std::string Format(double seconds) {
    char buffer[32];
    std::snprintf(buffer, sizeof(buffer), "%.2f", seconds);
    return std::string(buffer);
}

std::string Join(const std::vector<std::string>& items) {
    std::string out;
    for (const std::string& item : items) {
        if (!out.empty()) out += ", ";
        out += item;
    }
    return out;
}

bool Ok(const OrtApi* api, OrtStatus* status, std::string* error) {
    if (status == nullptr) return true;
    const char* raw = api->GetErrorMessage(status);
    SetError(error, raw != nullptr ? std::string(raw) : std::string("ONNX Runtime 调用失败"));
    api->ReleaseStatus(status);
    return false;
}

class OrtLayoutEngine final : public LayoutEngine {
public:
    explicit OrtLayoutEngine(const OrtApi* api) : api_(api) {}

    ~OrtLayoutEngine() override {
        if (session_ != nullptr) api_->ReleaseSession(session_);
        if (options_ != nullptr) api_->ReleaseSessionOptions(options_);
        if (memory_ != nullptr) api_->ReleaseMemoryInfo(memory_);
        if (env_ != nullptr) api_->ReleaseEnv(env_);
    }

    bool Init(const std::string& path, std::string* error) {
        const auto started = std::chrono::steady_clock::now();
        if (!Ok(api_, api_->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "vlcore-layout", &env_), error)) return false;
        if (!Ok(api_, api_->CreateSessionOptions(&options_), error)) return false;
        api_->SetIntraOpNumThreads(options_, 4);
        api_->SetSessionGraphOptimizationLevel(options_, ORT_ENABLE_ALL);
        AppendAndroidExecutionProviders(api_, options_, "版面模型");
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
        LogLine(kLogInfo, "版面模型就绪：输入 [" + Join(input_names_) + "]，检测输出 " +
                              detection_name_ +
                              (detection_stride_ == 10
                                   ? (first_relation_name_.empty() || query_name_.empty()
                                          ? std::string("（V4 形态：缺少 qi/关系矩阵，改用几何顺序）")
                                          : std::string("（V4 形态：qi + 阅读顺序关系矩阵）"))
                                   : std::string("（V3 形态：末列自带顺序）")) +
                              "，用时 " + Format(seconds) + " s（CPU EP，4 线程）");
        return true;
    }

    bool Run(const LayoutInput& input, int image_width, int image_height,
             std::vector<float>* rows, std::string* error) override {
        return RunInternal(input, image_width, image_height, rows, nullptr, nullptr, error);
    }

    bool RunWithOrder(const LayoutInput& input, int image_width, int image_height,
                      std::vector<float>* rows, LayoutOrder* order, int* row_stride,
                      std::string* error) override {
        return RunInternal(input, image_width, image_height, rows, order, row_stride, error);
    }

private:
    bool RunInternal(const LayoutInput& input, int image_width, int image_height,
                     std::vector<float>* rows, LayoutOrder* order, int* row_stride,
                     std::string* error) {
        if (rows == nullptr) {
            SetError(error, "版面推理没有拿到输出缓冲区。");
            return false;
        }
        if (row_stride != nullptr) *row_stride = 7;

        const int64_t image_dims[4] = {1, 3, input.side, input.side};
        const int64_t pair_dims[2] = {1, 2};
        float im_shape[2] = {static_cast<float>(image_height), static_cast<float>(image_width)};
        // 固定 1：图内已按 im_shape 把框反算回原图坐标（见文件头「两个坑」）。
        float scale_factor[2] = {1.f, 1.f};

        OrtValue* image_value = nullptr;
        OrtValue* shape_value = nullptr;
        OrtValue* scale_value = nullptr;
        OrtValue* detection = nullptr;
        OrtValue* first_relation = nullptr;
        OrtValue* second_relation = nullptr;
        OrtValue* query_value = nullptr;
        bool success = false;

        do {
            if (!Ok(api_, api_->CreateTensorWithDataAsOrtValue(
                             memory_, const_cast<float*>(input.chw.data()),
                             input.chw.size() * sizeof(float), image_dims, 4,
                             ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &image_value), error)) break;
            if (!Ok(api_, api_->CreateTensorWithDataAsOrtValue(
                             memory_, im_shape, sizeof(im_shape), pair_dims, 2,
                             ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &shape_value), error)) break;
            if (!Ok(api_, api_->CreateTensorWithDataAsOrtValue(
                             memory_, scale_factor, sizeof(scale_factor), pair_dims, 2,
                             ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &scale_value), error)) break;

            std::vector<const char*> names;
            std::vector<const OrtValue*> values;
            bool known = true;
            for (const std::string& name : input_names_) {
                names.push_back(name.c_str());
                if (name == "image") {
                    values.push_back(image_value);
                } else if (name == "im_shape") {
                    values.push_back(shape_value);
                } else if (name == "scale_factor") {
                    values.push_back(scale_value);
                } else {
                    known = false;
                    break;
                }
            }
            if (!known) {
                SetError(error, "版面模型输入名不是 PaddleX 导出形态（image/im_shape/scale_factor）。");
                break;
            }

            // 只取需要的输出：检测张量（必需）+ qi 与两个关系矩阵（V4 才有）。
            // 不按名字猜（导出侧一律叫 fetch_name_N），名字在 `ReadIoSpec` 里按形状认好。
            std::vector<const char*> output_names;
            output_names.push_back(detection_name_.c_str());
            if (!first_relation_name_.empty()) output_names.push_back(first_relation_name_.c_str());
            if (!second_relation_name_.empty()) output_names.push_back(second_relation_name_.c_str());
            if (!query_name_.empty()) output_names.push_back(query_name_.c_str());
            std::vector<OrtValue*> outputs(output_names.size(), nullptr);

            const auto started = std::chrono::steady_clock::now();
            if (!Ok(api_, api_->Run(session_, nullptr, names.data(), values.data(), names.size(),
                                    output_names.data(), output_names.size(), outputs.data()),
                    error)) {
                break;
            }
            const double seconds =
                std::chrono::duration<double>(std::chrono::steady_clock::now() - started).count();

            detection = outputs[0];
            size_t output_at = 1;
            if (!first_relation_name_.empty()) first_relation = outputs[output_at++];
            if (!second_relation_name_.empty()) second_relation = outputs[output_at++];
            if (!query_name_.empty()) query_value = outputs[output_at++];

            size_t count = 0;
            if (!TensorInfo(detection, &count, nullptr, nullptr, error)) break;
            void* raw = nullptr;
            if (!Ok(api_, api_->GetTensorMutableData(detection, &raw), error)) break;

            const float* data = static_cast<const float*>(raw);
            rows->assign(data, data + count);

            // 列数由张量形状决定：7 = V3（末列 order_key），10 = V4（四点框）。
            int64_t dims[2] = {0, 0};
            size_t dims_count = 2;   // 容量（TensorInfo 会写回实际维度数）
            if (!TensorInfo(detection, nullptr, dims, &dims_count, error)) break;
            int stride = (dims_count == 2 && dims[1] > 0) ? static_cast<int>(dims[1]) : 7;
            if (stride != 7 && stride != 10) {
                LogLine(kLogWarn, "版面模型输出列数异常：" + std::to_string(stride) +
                                      "（期望 7 或 10），按 7 解释");
                stride = 7;
            }
            if (row_stride != nullptr) *row_stride = stride;

            // 把「最高分那条查询的原始数值」记进日志：分数整体偏低或框越出页面都是预处理/坐标约定的信号
            // （例如曾经出现的 letterbox+mean/std 让整页只剩 3 条候选）。
            const size_t row_count = count / static_cast<size_t>(stride);
            const size_t step = static_cast<size_t>(stride);
            size_t best = 0;
            for (size_t i = 1; i < row_count; i++) {
                if (data[i * step + 1] > data[best * step + 1]) best = i;
            }
            std::string top = row_count > 0 ? "，最高分 " : "，无查询输出";
            if (row_count > 0) {
                const float* row = data + best * step;
                top += Format(static_cast<double>(row[1])) +
                       "（cls=" + std::to_string(static_cast<int>(std::lround(row[0]))) +
                       "，框=" + Format(static_cast<double>(row[2])) + "," +
                       Format(static_cast<double>(row[3])) + "," +
                       Format(static_cast<double>(row[4])) + "," +
                       Format(static_cast<double>(row[5])) + "，" +
                       (stride == 10 ? std::string("四点框") : std::string("order=") +
                           Format(static_cast<double>(row[6]))) +
                       "，原图 " + std::to_string(image_width) + "x" +
                       std::to_string(image_height) + "）";
            }

            std::string order_note;
            if (order != nullptr && first_relation != nullptr && second_relation != nullptr) {
                order_note = DecodeRelations(first_relation, second_relation, query_value,
                                             row_count, order);
            }
            LogLine(kLogInfo, "版面推理完成：用时 " + Format(seconds) + " s，" +
                                  std::to_string(row_count) + " 条查询" + top + order_note);
            success = true;
        } while (false);

        if (image_value != nullptr) api_->ReleaseValue(image_value);
        if (shape_value != nullptr) api_->ReleaseValue(shape_value);
        if (scale_value != nullptr) api_->ReleaseValue(scale_value);
        if (detection != nullptr) api_->ReleaseValue(detection);
        if (first_relation != nullptr) api_->ReleaseValue(first_relation);
        if (second_relation != nullptr) api_->ReleaseValue(second_relation);
        if (query_value != nullptr) api_->ReleaseValue(query_value);
        return success;
    }

    /// 张量元素数 / 维度 / 元素类型（出参都可为 nullptr）。
    bool TensorInfo(OrtValue* value, size_t* count, int64_t* dims, size_t* dims_count,
                    std::string* error,
                    ONNXTensorElementDataType* element_type = nullptr) {
        if (value == nullptr) {
            SetError(error, "版面模型没有返回该输出。");
            return false;
        }
        OrtTensorTypeAndShapeInfo* info = nullptr;
        if (!Ok(api_, api_->GetTensorTypeAndShape(value, &info), error)) return false;

        bool ok = true;
        if (count != nullptr) {
            size_t elements = 0;
            OrtStatus* status = api_->GetTensorShapeElementCount(info, &elements);
            ok = Ok(api_, status, error);
            if (ok) *count = elements;
        }
        if (ok && dims != nullptr && dims_count != nullptr) {
            size_t rank = 0;
            OrtStatus* status = api_->GetDimensionsCount(info, &rank);
            ok = Ok(api_, status, error);
            if (ok) {
                const size_t wanted = *dims_count;
                if (rank > wanted) {
                    ok = false;
                    SetError(error, "版面模型输出维度比预期多。");
                } else {
                    OrtStatus* dim_status = api_->GetDimensions(info, dims, rank);
                    ok = Ok(api_, dim_status, error);
                    if (ok) *dims_count = rank;
                }
            }
        }
        if (ok && element_type != nullptr) {
            OrtStatus* type_status = api_->GetTensorElementType(info, element_type);
            ok = Ok(api_, type_status, error);
        }
        api_->ReleaseTensorTypeAndShapeInfo(info);
        return ok;
    }

    /// 两个 queries×queries 矩阵 + qi → `LayoutOrder`。哪一个是对角线被置成极小值的后继矩阵，
    /// 就在运行时按数据判断（导出侧不保证顺序），判错会让整页顺序整体错乱。
    std::string DecodeRelations(OrtValue* first, OrtValue* second, OrtValue* query,
                                size_t row_count, LayoutOrder* order) {
        int queries_a = 0;
        int queries_b = 0;
        const float* data_a = RelationData(first, &queries_a);
        const float* data_b = RelationData(second, &queries_b);
        if (data_a == nullptr || data_b == nullptr || queries_a != queries_b || queries_a <= 0) {
            return "，阅读顺序关系矩阵形状不符，改用几何顺序";
        }
        const int queries = queries_a;
        if (query == nullptr) {
            return "，V4 缺少 qi 输出，改用几何顺序";
        }
        std::string query_error;
        if (!ReadQueryIndex(query, queries, row_count, order, &query_error)) {
            order->query_index.clear();
            return "，qi 不可用（" + query_error + "），改用几何顺序";
        }
        const float diagonal_a = DiagonalMean(data_a, queries);
        const float diagonal_b = DiagonalMean(data_b, queries);
        // 后继矩阵把「自己接自己」置成大负数，precedence 的对角线是 0（或极小）。
        const bool first_is_successor = diagonal_a < diagonal_b;

        const size_t cells = static_cast<size_t>(queries) * static_cast<size_t>(queries);
        order->queries = queries;
        order->precedence.assign(first_is_successor ? data_b : data_a,
                                 (first_is_successor ? data_b : data_a) + cells);
        order->successor.assign(first_is_successor ? data_a : data_b,
                                (first_is_successor ? data_a : data_b) + cells);
        return "，阅读顺序 " + std::to_string(queries) + "x" + std::to_string(queries) +
               " + qi（官方 D²RO 解码）";
    }

    /// 读取 V4 的 qi（`[Q]` 或 `[1,Q]` 整型张量），按检测行号保存 query 下标。
    bool ReadQueryIndex(OrtValue* value, int queries, size_t row_count,
                        LayoutOrder* order, std::string* error) {
        size_t count = 0;
        int64_t dims[2] = {0, 0};
        size_t dims_count = 2;
        ONNXTensorElementDataType type = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED;
        if (!TensorInfo(value, &count, dims, &dims_count, error, &type)) return false;
        if (dims_count != 1 && dims_count != 2) {
            SetError(error, "qi 维度异常（期望 [Q] 或 [1,Q]）。");
            return false;
        }
        if (dims_count == 2 && dims[0] != 1) {
            SetError(error, "qi 批大小异常（期望 1）。");
            return false;
        }
        if (count < row_count) {
            SetError(error, "qi 长度小于检测行数。");
            return false;
        }
        if (type != ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64 &&
            type != ONNX_TENSOR_ELEMENT_DATA_TYPE_INT32) {
            SetError(error, "qi 不是整型张量。");
            return false;
        }
        void* raw = nullptr;
        if (!Ok(api_, api_->GetTensorMutableData(value, &raw), error) || raw == nullptr) return false;

        order->query_index.assign(count, 0);
        if (type == ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64) {
            const int64_t* data = static_cast<const int64_t*>(raw);
            for (size_t i = 0; i < count; i++) {
                order->query_index[i] = static_cast<int>(data[i]);
            }
        } else {
            const int32_t* data = static_cast<const int32_t*>(raw);
            for (size_t i = 0; i < count; i++) {
                order->query_index[i] = static_cast<int>(data[i]);
            }
        }
        for (size_t i = 0; i < row_count; i++) {
            const int query = order->query_index[i];
            if (query < 0 || query >= queries) {
                SetError(error, "qi 含越界 query 下标。");
                return false;
            }
        }
        return true;
    }

    /// 取 [1,q,q] 关系矩阵的数据指针与 q；形状不符返回 nullptr。
    const float* RelationData(OrtValue* value, int* queries) {
        int64_t dims[3] = {0, 0, 0};
        size_t dims_count = 3;
        if (!TensorInfo(value, nullptr, dims, &dims_count, nullptr)) return nullptr;
        if (dims_count != 3 || dims[1] <= 0 || dims[1] != dims[2]) return nullptr;
        void* raw = nullptr;
        if (api_->GetTensorMutableData(value, &raw) != nullptr || raw == nullptr) return nullptr;
        *queries = static_cast<int>(dims[1]);
        return static_cast<const float*>(raw);
    }

    static float DiagonalMean(const float* data, int queries) {
        const size_t step = static_cast<size_t>(queries) + 1;
        double total = 0.0;
        for (int i = 0; i < queries; i++) total += data[static_cast<size_t>(i) * step];
        return static_cast<float>(total / static_cast<double>(queries));
    }

private:
    /// 记录输入顺序，并按**形状**认输出（导出侧一律叫 fetch_name_N，名字不可依赖）：
    ///   · 检测张量：二维且末维为 7（V3）或 10（V4）；
    ///   · qi：一维或二维整型，元素数大于 1（V4 的检测行 → query 下标映射）；
    ///   · 关系矩阵：三维且后两维相等（V4 的两个 queries×queries 矩阵，顺序在运行时再判）。
    bool ReadIoSpec(std::string* error) {
        OrtAllocator* allocator = nullptr;
        if (!Ok(api_, api_->GetAllocatorWithDefaultOptions(&allocator), error)) return false;

        size_t input_count = 0;
        if (!Ok(api_, api_->SessionGetInputCount(session_, &input_count), error)) return false;
        for (size_t i = 0; i < input_count; i++) {
            char* name = nullptr;
            if (!Ok(api_, api_->SessionGetInputName(session_, i, allocator, &name), error)) return false;
            input_names_.emplace_back(name);
            allocator->Free(allocator, name);
        }

        size_t output_count = 0;
        if (!Ok(api_, api_->SessionGetOutputCount(session_, &output_count), error)) return false;
        std::string fallback;   // 形状都不像时的兜底：第一个二维输出
        for (size_t i = 0; i < output_count; i++) {
            char* name = nullptr;
            if (!Ok(api_, api_->SessionGetOutputName(session_, i, allocator, &name), error)) return false;

            int64_t dims[3] = {0, 0, 0};
            size_t dims_count = 0;
            OrtTypeInfo* type_info = nullptr;
            ONNXTensorElementDataType element_type = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED;
            bool have_shape = false;
            if (api_->SessionGetOutputTypeInfo(session_, i, &type_info) == nullptr && type_info != nullptr) {
                const OrtTensorTypeAndShapeInfo* tensor_info = nullptr;
                if (api_->CastTypeInfoToTensorInfo(type_info, &tensor_info) == nullptr && tensor_info != nullptr) {
                    api_->GetTensorElementType(tensor_info, &element_type);
                    if (api_->GetDimensionsCount(tensor_info, &dims_count) == nullptr
                        && dims_count <= 3) {
                        have_shape = api_->GetDimensions(tensor_info, dims, dims_count) == nullptr;
                    }
                }
                api_->ReleaseTypeInfo(type_info);
            }

            const bool integer_type =
                element_type == ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64 ||
                element_type == ONNX_TENSOR_ELEMENT_DATA_TYPE_INT32;
            if (have_shape && dims_count == 2) {
                if (dims[1] == 7 || dims[1] == 10) {
                    if (detection_name_.empty()) {
                        detection_name_ = name;
                        detection_stride_ = static_cast<int>(dims[1]);
                    }
                } else if (integer_type && dims[1] > 1) {
                    if (query_name_.empty()) query_name_ = name;
                } else if (fallback.empty()) {
                    fallback = name;
                }
            } else if (have_shape && dims_count == 1 && integer_type && dims[0] > 1) {
                if (query_name_.empty()) query_name_ = name;
            } else if (have_shape && dims_count == 3 && dims[1] > 0 && dims[1] == dims[2]) {
                if (first_relation_name_.empty()) {
                    first_relation_name_ = name;
                } else if (second_relation_name_.empty()) {
                    second_relation_name_ = name;
                }
            }
            allocator->Free(allocator, name);
        }

        if (detection_name_.empty()) detection_name_ = fallback;
        if (detection_name_.empty()) {
            SetError(error, "版面模型没有可用的检测输出（期望 [N,7] 或 [N,10]）。");
            return false;
        }
        if (detection_stride_ != 10 || first_relation_name_.empty() ||
            second_relation_name_.empty() || query_name_.empty()) {
            // V3 走检测行末列；V4 只要 qi / 关系矩阵缺一项就无法按官方 D²RO 解码，
            // 清空避免只拿到一半时误用，调用方会退回几何顺序。
            first_relation_name_.clear();
            second_relation_name_.clear();
            query_name_.clear();
        }
        return true;
    }

    const OrtApi* api_{nullptr};
    OrtEnv* env_{nullptr};
    OrtSessionOptions* options_{nullptr};
    OrtSession* session_{nullptr};
    OrtMemoryInfo* memory_{nullptr};
    std::vector<std::string> input_names_;
    std::string detection_name_;
    int detection_stride_{7};
    /// V4 的两个阅读顺序关系矩阵（rel_logits / roor_logits，谁是谁在运行时按对角线判定）。
    std::string first_relation_name_;
    std::string second_relation_name_;
    /// V4 的 qi（检测行 → query 下标）。
    std::string query_name_;
};

#endif  // VLCORE_ORT_ENABLED

}  // namespace

bool LayoutEngineBuilt() {
#if defined(VLCORE_ORT_ENABLED)
    return true;
#else
    return false;
#endif
}

LayoutEngine* CreateOrtLayoutEngine(const std::string& model_path, std::string* error) {
#if !defined(VLCORE_ORT_ENABLED)
    (void)model_path;
    SetError(error, "当前构建未编译 ONNX Runtime 版面引擎（VLCORE_WITH_ORT）。");
    return nullptr;
#else
    if (model_path.empty()) {
        SetError(error, "尚未选择版面分析模型。");
        return nullptr;
    }
    const OrtApi* api = OrtGetApiBase()->GetApi(ORT_API_VERSION);
    if (api == nullptr) {
        SetError(error, "ONNX Runtime 版本不兼容（GetApi 失败）。");
        return nullptr;
    }
    auto* engine = new OrtLayoutEngine(api);
    std::string init_error;
    if (!engine->Init(model_path, &init_error)) {
        SetError(error, init_error.empty() ? "版面分析模型加载失败。" : init_error);
        delete engine;
        return nullptr;
    }
    return engine;
#endif
}

}  // namespace vlcore
