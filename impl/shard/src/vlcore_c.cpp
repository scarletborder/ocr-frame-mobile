#include "vlcore/vlcore_c.h"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <functional>
#include <memory>
#include <string>
#include <vector>

#include "vlcore/core.hpp"
#include "vlcore/engines.hpp"
#include "vlcore/ocr.hpp"
#include "vlcore/pipeline.hpp"

struct vlcore_engine {
    std::unique_ptr<vlcore::Pipeline> pipeline;
};

struct vlcore_ocr_engine {
    std::unique_ptr<vlcore::OcrPipeline> pipeline;
};

struct vlcore_scan_engine {
    /// 文档边缘检测的两条方案互斥：装哪条由 options.frame_scheme 决定。
    std::unique_ptr<vlcore::DocAlignerEngine> docaligner;
    std::unique_ptr<vlcore::MlsdEngine> mlsd;
    int frame_scheme{0};
    std::unique_ptr<vlcore::OrientationEngine> orientation;
    std::unique_ptr<vlcore::UvdocEngine> uvdoc;
    std::unique_ptr<vlcore::DocResEngine> docres;
    /// 去摩尔纹是可选的懒加载单元：attach 之前为 nullptr。
    std::unique_ptr<vlcore::MoireEngine> moire;
};

struct vlcore_translate_engine {
    std::unique_ptr<vlcore::TranslateEngine> engine;
};

namespace {

char* Duplicate(const std::string& text) {
    char* buffer = static_cast<char*>(std::malloc(text.size() + 1));
    if (buffer == nullptr) return nullptr;
    std::memcpy(buffer, text.c_str(), text.size() + 1);
    return buffer;
}

void SetError(char** error, const std::string& message) {
    if (error != nullptr) *error = Duplicate(message);
}

std::string Safe(const char* text) {
    return text != nullptr ? std::string(text) : std::string();
}

/// 日志里只留文件名：完整沙盒路径对排查没用，还会把日志页刷满。
std::string BaseName(const char* path) {
    const std::string text = Safe(path);
    if (text.empty()) return "（未选择）";
    const size_t slash = text.find_last_of("/\\");
    return slash == std::string::npos ? text : text.substr(slash + 1);
}

bool ToBuffer(const uint8_t* rgb, int width, int height, vlcore::RgbBuffer* out) {
    if (rgb == nullptr || width <= 0 || height <= 0) return false;
    const size_t size = static_cast<size_t>(width) * static_cast<size_t>(height) * 3;
    out->width = width;
    out->height = height;
    out->pixels.assign(rgb, rgb + size);
    return out->Valid();
}

/// 几何归一化摘要：端上用它说明「为什么看到的图变了」，也用于排错。
std::string GeometryJson(const vlcore::GeometryResult* geometry) {
    if (geometry == nullptr) return "{\"applied\":false}";
    char skew[32];
    char orientation[16];
    std::snprintf(skew, sizeof(skew), "%.2f", static_cast<double>(geometry->skew_degrees));
    std::snprintf(orientation, sizeof(orientation), "%d", geometry->orientation_degrees);
    std::string out = "{\"applied\":";
    out += geometry->transformed ? "true" : "false";
    out += ",\"orientation\":";
    out += orientation;
    out += ",\"skew\":";
    out += skew;
    out += ",\"rectified\":";
    out += geometry->rectified ? "true" : "false";
    out += ",\"width\":";
    out += std::to_string(geometry->width);
    out += ",\"height\":";
    out += std::to_string(geometry->height);
    out += ",\"note\":\"" + vlcore::EscapeJson(geometry->note) + "\"}";
    return out;
}

std::string RunResultJson(const std::string& markdown, const std::vector<vlcore::Block>& blocks,
                          double seconds, const vlcore::GeometryResult* geometry) {
    char seconds_buffer[32];
    std::snprintf(seconds_buffer, sizeof(seconds_buffer), "%.3f", seconds);
    std::string out = "{\"markdown\":\"";
    out += vlcore::EscapeJson(markdown);
    out += "\",\"blocks\":";
    out += vlcore::BlocksToJson(blocks);
    out += ",\"geometry\":";
    out += GeometryJson(geometry);
    out += ",\"seconds\":";
    out += seconds_buffer;
    out += "}";
    return out;
}

/// 传统 OCR 线的结果 JSON：与 VL 线**同构**（markdown / blocks / geometry / seconds），
/// 端上直接复用同一个解析器；geometry 只说明「本线不做几何归一化」。
std::string OcrResultJson(const std::string& markdown, const std::vector<vlcore::Block>& blocks,
                          double seconds, int width, int height) {
    char seconds_buffer[32];
    std::snprintf(seconds_buffer, sizeof(seconds_buffer), "%.3f", seconds);
    std::string out = "{\"markdown\":\"";
    out += vlcore::EscapeJson(markdown);
    out += "\",\"blocks\":";
    out += vlcore::BlocksToJson(blocks);
    out += ",\"geometry\":{\"applied\":false,\"orientation\":0,\"skew\":0,\"rectified\":false,\"width\":";
    out += std::to_string(width);
    out += ",\"height\":";
    out += std::to_string(height);
    out += ",\"note\":\"传统 OCR 线：整页文本行检测（未做几何归一化）\"},\"seconds\":";
    out += seconds_buffer;
    out += "}";
    return out;
}

/// 把归一化页面交给调用方（malloc + memcpy）；返回 false 表示分配失败。
bool ExportImage(const vlcore::RgbBuffer& image, uint8_t** out_rgb, int* out_width, int* out_height) {
    if (out_rgb == nullptr) return true;
    *out_rgb = nullptr;
    if (!image.Valid()) return false;
    const size_t size = image.pixels.size();
    auto* buffer = static_cast<uint8_t*>(std::malloc(size));
    if (buffer == nullptr) return false;
    std::memcpy(buffer, image.pixels.data(), size);
    if (out_width != nullptr) *out_width = image.width;
    if (out_height != nullptr) *out_height = image.height;
    *out_rgb = buffer;
    return true;
}

/// C 侧参数 → 核心参数。C++ 辅助函数**必须放在 `extern "C"` 之外**：
/// 在 linkage-specification 里定义命名空间是非法 C++（clang 直接报错）。
vlcore::OcrParams ToOcrParams(const vlcore_ocr_options* options) {
    vlcore::OcrParams params;
    if (options == nullptr) return params;
    params.use_layout_detection = options->use_layout_detection != 0;
    if (options->layout_threshold > 0.f) params.layout_threshold = options->layout_threshold;
    params.layout_merge_mode = options->layout_merge_mode;
    if (options->layout_unclip_ratio > 0.f) params.layout_unclip_ratio = options->layout_unclip_ratio;
    params.layout_nms = options->layout_nms != 0;
    if (options->det_limit_side_len > 0) params.det_limit_side_len = options->det_limit_side_len;
    params.det_limit_type = options->det_limit_type == 1 ? 1 : 0;
    if (options->det_thresh > 0.f) params.det_thresh = options->det_thresh;
    if (options->det_box_thresh > 0.f) params.det_box_thresh = options->det_box_thresh;
    if (options->det_unclip_ratio > 0.f) params.det_unclip_ratio = options->det_unclip_ratio;
    params.det_use_dilation = options->det_use_dilation != 0;
    if (options->rec_batch_size > 0) params.rec_batch_size = options->rec_batch_size;
    params.rec_score_thresh = options->rec_score_thresh;
    params.use_table_recognition = options->use_table_recognition != 0;
    params.use_formula_recognition = options->use_formula_recognition != 0;
    params.use_seal_recognition = options->use_seal_recognition != 0;
    params.use_chart_recognition = options->use_chart_recognition != 0;
    return params;
}

}  // namespace

namespace {

/// 各族的默认档位（生成上限 / 单图视觉 token / 整页像素上限）。
///
/// 依据官方模型卡：
///   · dots.ocr  整页 prompt 输出上限官方示例 24000，端上取 8192 折中；
///   · surya-2.5 整页输出上限 12288、输入 3072×2048，端上取 6144 / 6 MP；
///   · nuqta     官方 --image-max-tokens 4096、-c 8192、输入约 2.4 MP。
vlcore::VlmProfile ProfileForFamily(int family, int max_new_tokens, int skip_layout) {
    vlcore::VlmProfile profile;
    profile.family = vlcore::VlmFamilyFromCode(family);
    profile.skip_layout = skip_layout != 0;
    switch (profile.family) {
        case vlcore::VlmFamily::DotsOcr:
            profile.max_new_tokens = 8192;
            profile.image_max_tokens = 4096;
            profile.page_max_pixels = 4000000;
            break;
        case vlcore::VlmFamily::SuryaOcr:
            profile.max_new_tokens = 6144;
            profile.image_max_tokens = 4096;
            profile.page_max_pixels = 6000000;
            break;
        case vlcore::VlmFamily::Nuqta:
            profile.max_new_tokens = 4096;
            profile.image_max_tokens = 4096;
            profile.page_max_pixels = 2400000;
            break;
        case vlcore::VlmFamily::PaddleOcrVl:
        default:
            profile.max_new_tokens = vlcore::Preset::kMaxNewTokens;
            profile.image_max_tokens = 2048;
            profile.page_max_pixels = 4000000;
            break;
    }
    if (max_new_tokens > 0) profile.max_new_tokens = max_new_tokens;
    return profile;
}

vlcore_engine_t* CreateEngineWithProfile(const char* layout_onnx_path,
                                         const char* orientation_onnx_path,
                                         const char* vlm_gguf_path,
                                         const char* mmproj_gguf_path,
                                         const vlcore::VlmProfile& profile,
                                         int n_ctx, int n_threads, char** error) {
    std::string message;

    vlcore::LogLine(vlcore::kLogInfo,
                    "引擎创建：n_ctx=" + std::to_string(n_ctx) +
                        "，threads=" + std::to_string(n_threads) +
                        "，族=" + vlcore::VlmFamilyCodeName(profile.family) +
                        "，整页模式=" + (profile.skip_layout ? "是" : "否") +
                        "，生成上限=" + std::to_string(profile.max_new_tokens) +
                        "，版面=" + BaseName(layout_onnx_path) +
                        "，方向=" + BaseName(orientation_onnx_path) +
                        "，VLM=" + BaseName(vlm_gguf_path) +
                        "，投影器=" + BaseName(mmproj_gguf_path));

    std::unique_ptr<vlcore::LayoutEngine> layout;
    // 跳过版面时不加载版面权重：省下几百 MB，也避免「配了但不用」的误解。
    if (!profile.skip_layout && layout_onnx_path != nullptr && layout_onnx_path[0] != '\0') {
        layout.reset(vlcore::CreateOrtLayoutEngine(layout_onnx_path, &message));
        if (layout == nullptr) {
            vlcore::LogLine(vlcore::kLogError, "版面引擎创建失败：" +
                                                   (message.empty() ? "未知原因" : message));
            SetError(error, message.empty() ? "版面分析模型加载失败。" : message);
            return nullptr;
        }
        vlcore::LogLine(vlcore::kLogInfo, "版面引擎已就绪。");
    }

    std::unique_ptr<vlcore::OrientationEngine> orientation;
    if (orientation_onnx_path != nullptr && orientation_onnx_path[0] != '\0') {
        orientation.reset(vlcore::CreateOrtOrientationEngine(orientation_onnx_path, &message));
        if (orientation == nullptr) {
            // 方向模型是可选的辅助层：加载失败只降级（日志留痕），不阻断整页识别。
            vlcore::LogLine(vlcore::kLogWarn, "方向模型加载失败，本次跳过方向矫正：" +
                                                  (message.empty() ? "未知原因" : message));
        } else {
            vlcore::LogLine(vlcore::kLogInfo, "方向引擎已就绪。");
        }
    }

    std::unique_ptr<vlcore::VlmEngine> vlm;
    if (vlm_gguf_path != nullptr && vlm_gguf_path[0] != '\0') {
        vlm.reset(vlcore::CreateMtmdEngine(vlm_gguf_path, Safe(mmproj_gguf_path), profile, n_ctx,
                                           n_threads, &message));
        if (vlm == nullptr) {
            vlcore::LogLine(vlcore::kLogError, "VLM 引擎创建失败：" +
                                                   (message.empty() ? "未知原因" : message));
            SetError(error, message.empty() ? "视觉语言模型加载失败。" : message);
            return nullptr;
        }
        vlcore::LogLine(vlcore::kLogInfo, "VLM 引擎已就绪。");
    }

    auto* engine = new vlcore_engine();
    engine->pipeline = std::make_unique<vlcore::Pipeline>(std::move(layout), std::move(orientation),
                                                          std::move(vlm), profile);
    return engine;
}

}  // namespace

extern "C" {

vlcore_engine_t* vlcore_create(const char* layout_onnx_path, const char* vlm_gguf_path,
                               const char* mmproj_gguf_path, int n_ctx, int n_threads,
                               char** error) {
    return vlcore_create_ex(layout_onnx_path, nullptr, vlm_gguf_path, mmproj_gguf_path, n_ctx,
                            n_threads, error);
}

vlcore_engine_t* vlcore_create_ex(const char* layout_onnx_path, const char* orientation_onnx_path,
                                  const char* vlm_gguf_path, const char* mmproj_gguf_path,
                                  int n_ctx, int n_threads, char** error) {
    return CreateEngineWithProfile(layout_onnx_path, orientation_onnx_path, vlm_gguf_path,
                                   mmproj_gguf_path, vlcore::VlmProfile{}, n_ctx, n_threads,
                                   error);
}

vlcore_engine_t* vlcore_create_model(const char* layout_onnx_path, const char* vlm_gguf_path,
                                     const char* mmproj_gguf_path, int family, int max_new_tokens,
                                     int skip_layout, int n_ctx, int n_threads, char** error) {
    return CreateEngineWithProfile(layout_onnx_path, nullptr, vlm_gguf_path, mmproj_gguf_path,
                                   ProfileForFamily(family, max_new_tokens, skip_layout), n_ctx,
                                   n_threads, error);
}

void vlcore_destroy(vlcore_engine_t* engine) {
    delete engine;
}

void vlcore_set_remote(vlcore_engine_t* engine, vlcore_remote_fn fn, void* user) {
    if (engine == nullptr || engine->pipeline == nullptr) return;
    engine->pipeline->set_remote(fn, user);
}

int vlcore_has_layout(const vlcore_engine_t* engine) {
    return engine != nullptr && engine->pipeline != nullptr && engine->pipeline->has_layout();
}

int vlcore_has_orientation(const vlcore_engine_t* engine) {
    return engine != nullptr && engine->pipeline != nullptr && engine->pipeline->has_orientation();
}

int vlcore_has_vlm(const vlcore_engine_t* engine) {
    return engine != nullptr && engine->pipeline != nullptr && engine->pipeline->has_vlm();
}

char* vlcore_run(vlcore_engine_t* engine, const uint8_t* rgb, int width, int height,
                 vlcore_progress_fn progress, void* user, char** error) {
    return vlcore_run_ex(engine, rgb, width, height, progress, user, nullptr, nullptr, nullptr,
                         error);
}

static char* RunPage(vlcore_engine_t* engine, const uint8_t* rgb, int width, int height,
                     vlcore_progress_fn progress, void* user, uint8_t** out_rgb, int* out_width,
                     int* out_height, char** error, bool scan_prepared) {
    if (out_rgb != nullptr) *out_rgb = nullptr;
    if (engine == nullptr || engine->pipeline == nullptr) {
        SetError(error, "识别引擎未初始化。");
        return nullptr;
    }
    vlcore::RgbBuffer page;
    if (!ToBuffer(rgb, width, height, &page)) {
        SetError(error, "待识别图片无效（无法解码）。");
        return nullptr;
    }

    std::string markdown;
    std::vector<vlcore::Block> blocks;
    vlcore::GeometryResult geometry;
    double seconds = 0.0;
    std::string message;

    vlcore::LogLine(vlcore::kLogInfo,
                    "开始整页识别：" + std::to_string(width) + "x" + std::to_string(height));

    const std::function<void(int, int)> on_progress = [progress, user](int done, int total) {
        if (progress != nullptr) progress(done, total, user);
    };

    if (!engine->pipeline->Run(page, on_progress, &markdown, &blocks, &seconds, &geometry,
                               &message, scan_prepared)) {
        vlcore::LogLine(vlcore::kLogError, "整页识别失败：" +
                                               (message.empty() ? "未知原因" : message));
        SetError(error, message.empty() ? "识别失败。" : message);
        return nullptr;
    }

    // 归一化页面回传给端上当展示底图；没做变换时它等于输入图（此时 out_rgb 留空，
    // 平台侧直接用自己的 RGB 缓冲，省一次 36MB 级别的拷贝）。
    if (out_rgb != nullptr && geometry.transformed) {
        if (!ExportImage(geometry.image, out_rgb, out_width, out_height)) {
            vlcore::LogLine(vlcore::kLogWarn, "归一化页面回传失败（内存不足），按原图展示");
        }
    }

    char seconds_text[32];
    std::snprintf(seconds_text, sizeof(seconds_text), "%.2f", seconds);
    vlcore::LogLine(vlcore::kLogInfo,
                    "整页识别完成：用时 " + std::string(seconds_text) + " s，" +
                        std::to_string(blocks.size()) + " 个版面块");
    return Duplicate(RunResultJson(markdown, blocks, seconds, &geometry));
}

char* vlcore_run_ex(vlcore_engine_t* engine, const uint8_t* rgb, int width, int height,
                    vlcore_progress_fn progress, void* user, uint8_t** out_rgb, int* out_width,
                    int* out_height, char** error) {
    return RunPage(engine, rgb, width, height, progress, user, out_rgb, out_width, out_height, error, false);
}

char* vlcore_run_scan_ex(vlcore_engine_t* engine, const uint8_t* rgb, int width, int height,
                         vlcore_progress_fn progress, void* user, uint8_t** out_rgb, int* out_width,
                         int* out_height, char** error) {
    return RunPage(engine, rgb, width, height, progress, user, out_rgb, out_width, out_height, error, true);
}

char* vlcore_layout_json(vlcore_engine_t* engine, const uint8_t* rgb, int width, int height,
                         char** error) {
    return vlcore_layout_json_ex(engine, rgb, width, height, nullptr, nullptr, nullptr, error);
}

char* vlcore_layout_json_ex(vlcore_engine_t* engine, const uint8_t* rgb, int width, int height,
                            uint8_t** out_rgb, int* out_width, int* out_height, char** error) {
    if (out_rgb != nullptr) *out_rgb = nullptr;
    if (engine == nullptr || engine->pipeline == nullptr) {
        SetError(error, "识别引擎未初始化。");
        return nullptr;
    }
    vlcore::RgbBuffer page;
    if (!ToBuffer(rgb, width, height, &page)) {
        SetError(error, "待识别图片无效（无法解码）。");
        return nullptr;
    }

    vlcore::GeometryResult geometry;
    if (!engine->pipeline->Normalize(page, &geometry)) {
        SetError(error, "待识别图片无效（无法解码）。");
        return nullptr;
    }
    const vlcore::RgbBuffer& work = geometry.transformed ? geometry.image : page;

    std::vector<vlcore::Block> blocks;
    std::string message;
    if (!engine->pipeline->Detect(work, &blocks, &message)) {
        SetError(error, message.empty() ? "版面分析失败。" : message);
        return nullptr;
    }
    if (out_rgb != nullptr && geometry.transformed) {
        if (!ExportImage(geometry.image, out_rgb, out_width, out_height)) {
            vlcore::LogLine(vlcore::kLogWarn, "归一化页面回传失败（内存不足），按原图展示");
        }
    }
    return Duplicate(vlcore::BlocksToJson(blocks));
}

char* vlcore_recognize_block(vlcore_engine_t* engine, const uint8_t* rgb, int width, int height,
                             const char* label, char** error) {
    if (engine == nullptr || engine->pipeline == nullptr) {
        SetError(error, "识别引擎未初始化。");
        return nullptr;
    }
    vlcore::RgbBuffer block;
    if (!ToBuffer(rgb, width, height, &block)) {
        SetError(error, "版面块图像无效。");
        return nullptr;
    }

    std::string text;
    std::string message;
    if (!engine->pipeline->Recognize(block, Safe(label), &text, &message)) {
        SetError(error, message.empty() ? "单块识别失败。" : message);
        return nullptr;
    }
    return Duplicate(text);
}

char* vlcore_prompt_for_label(const char* label) {
    return Duplicate(vlcore::PromptFor(Safe(label)));
}

char* vlcore_region_type(const char* label) {
    return Duplicate(vlcore::RegionType(Safe(label)));
}

int vlcore_layout_engine_built(void) {
    return vlcore::LayoutEngineBuilt() ? 1 : 0;
}

int vlcore_orientation_engine_built(void) {
    return vlcore::OrientationEngineBuilt() ? 1 : 0;
}

int vlcore_vlm_engine_built(void) {
    return vlcore::VlmEngineBuilt() ? 1 : 0;
}

const char* vlcore_preset_name(void) {
    return vlcore::Preset::kName;
}

const char* vlcore_preset_version(void) {
    return vlcore::Preset::kVersion;
}

const char* vlcore_pipeline_version(void) {
    return vlcore::Preset::kPipelineVersion;
}

int vlcore_max_new_tokens(void) {
    return vlcore::Preset::kMaxNewTokens;
}

void vlcore_set_log(vlcore_log_fn fn, void* user) {
    if (fn == nullptr) {
        vlcore::SetLogSink(nullptr, nullptr);
        return;
    }
    // 两个回调类型签名一致（int, const char*, void*），都走 C ABI，可直接转换。
    vlcore::SetLogSink(reinterpret_cast<vlcore::LogSink>(fn), user);
}

void vlcore_log(int level, const char* message) {
    const int clamped = level < 0 ? 0 : (level > 3 ? 3 : level);
    vlcore::LogLine(static_cast<vlcore::LogLevel>(clamped), Safe(message));
}

vlcore_scan_engine_t* vlcore_scan_create(const char* docaligner_onnx, const char* orientation_onnx,
                                         const char* uvdoc_onnx, const char* docres_onnx, char** error) {
    return vlcore_scan_create_with_options(docaligner_onnx, orientation_onnx, uvdoc_onnx, docres_onnx,
                                           nullptr, error);
}

vlcore_scan_engine_t* vlcore_scan_create_with_options(const char* docaligner_onnx, const char* orientation_onnx,
                                                      const char* uvdoc_onnx, const char* docres_onnx,
                                                      const vlcore_scan_options* options, char** error) try {
    const int frame_scheme = options != nullptr ? options->frame_scheme : 0;
    vlcore::LogLine(vlcore::kLogInfo,
                    std::string("扫描引擎创建：文档边缘检测=") + (frame_scheme == 1 ? "M-LSD" : "docaligner") +
                        "(" + BaseName(docaligner_onnx) + ")" +
                        "，orientation=" + BaseName(orientation_onnx) +
                        "，uvdoc=" + BaseName(uvdoc_onnx) +
                        "，docres=" + BaseName(docres_onnx));
    auto engine = std::make_unique<vlcore_scan_engine>();
    engine->frame_scheme = frame_scheme;
    std::string message;
    const std::string docaligner_path = Safe(docaligner_onnx);
    const std::string orientation_path = Safe(orientation_onnx);
    const std::string uvdoc_path = Safe(uvdoc_onnx);
    const std::string docres_path = Safe(docres_onnx);

    if (!docaligner_path.empty()) {
        if (frame_scheme == 1) {
            engine->mlsd.reset(vlcore::CreateOrtMlsdEngine(docaligner_path, &message));
            if (!engine->mlsd) {
                SetError(error, message.empty() ? "M-LSD 文档边缘检测模型加载失败。" : message);
                return nullptr;
            }
            vlcore::LogLine(vlcore::kLogInfo, "M-LSD 文档边缘检测引擎已就绪：" + BaseName(docaligner_onnx));
        } else {
            engine->docaligner.reset(vlcore::CreateOrtDocAlignerEngine(docaligner_path, &message));
            if (!engine->docaligner) {
                SetError(error, message.empty() ? "文档边缘检测模型加载失败。" : message);
                return nullptr;
            }
            vlcore::LogLine(vlcore::kLogInfo, "文档边缘检测引擎已就绪：" + BaseName(docaligner_onnx));
        }
    }
    // 方向分类与曲面展平同属「方向与展平」单元：一个失败不应拖垮另一个。
    int geometry_requested = 0;
    int geometry_loaded = 0;
    if (!orientation_path.empty()) {
        ++geometry_requested;
        engine->orientation.reset(vlcore::CreateOrtOrientationEngine(orientation_path, &message));
        if (!engine->orientation) {
            vlcore::LogLine(vlcore::kLogWarn, "方向模型加载失败，跳过方向分类：" + message);
            message.clear();
        } else {
            ++geometry_loaded;
            vlcore::LogLine(vlcore::kLogInfo, "方向纠正引擎已就绪：" + BaseName(orientation_onnx));
        }
    }
    if (!uvdoc_path.empty()) {
        ++geometry_requested;
        engine->uvdoc.reset(vlcore::CreateOrtUvdocEngine(uvdoc_path, &message));
        if (!engine->uvdoc) {
            vlcore::LogLine(vlcore::kLogWarn, "曲面展平模型加载失败，跳过曲面展平：" + message);
            message.clear();
        } else {
            ++geometry_loaded;
            vlcore::LogLine(vlcore::kLogInfo, "曲面展平引擎已就绪：" + BaseName(uvdoc_onnx));
        }
    }
    if (geometry_requested > 0 && geometry_loaded == 0) {
        SetError(error, "方向与展平模型均加载失败，请检查模型文件是否完整。");
        return nullptr;
    }
    if (!docres_path.empty()) {
        const int threads = options != nullptr ? options->docres_threads : 0;
        const bool use_coreml = options != nullptr && options->docres_use_coreml != 0;
        engine->docres.reset(
            vlcore::CreateOrtDocResEngineWithOptions(docres_path, threads, use_coreml, &message));
        if (!engine->docres) {
            SetError(error, message.empty() ? "图像增强模型加载失败。" : message);
            return nullptr;
        }
        if (options != nullptr) {
            engine->docres->Configure(options->docres_tile, options->docres_halo, options->docres_memory_mb);
        }
        vlcore::LogLine(vlcore::kLogInfo,
                        "图像增强引擎已就绪：" + BaseName(docres_onnx) + "（线程 " +
                            std::to_string(threads > 0 ? threads : 6) +
                            (engine->docres->UsesCoreML() ? "，Core ML 会话" : "，CPU 会话") + "）");
    }
    return engine.release();
} catch (const std::exception& exception) {
    SetError(error, exception.what());
    return nullptr;
}

void vlcore_scan_destroy(vlcore_scan_engine_t* engine) {
    delete engine;
}

int vlcore_scan_orient(vlcore_scan_engine_t* engine, const uint8_t* rgb, int width, int height,
                       int* ccw_degrees, float* confidence, char** error) {
    if (engine == nullptr || engine->orientation == nullptr) {
        SetError(error, "未加载方向纠正模型。");
        return 0;
    }
    vlcore::RgbBuffer page;
    if (!ToBuffer(rgb, width, height, &page)) {
        SetError(error, "待方向纠正图像无效。");
        return 0;
    }
    int degrees = 0;
    float conf = 0.f;
    std::string message;
    if (!engine->orientation->Classify(page, &degrees, &conf, &message)) {
        SetError(error, message.empty() ? "方向分类失败。" : message);
        return 0;
    }
    if (ccw_degrees != nullptr) *ccw_degrees = degrees;
    if (confidence != nullptr) *confidence = conf;
    return 1;
}

int vlcore_scan_detect(vlcore_scan_engine_t* engine, const uint8_t* rgb, int width, int height,
                       float* quad_xy, char** error) {
    if (engine == nullptr || (engine->docaligner == nullptr && engine->mlsd == nullptr)) {
        SetError(error, "未加载文档边缘检测模型。");
        return 0;
    }
    if (quad_xy == nullptr) {
        SetError(error, "四角输出缓冲区为空。");
        return 0;
    }
    vlcore::RgbBuffer page;
    if (!ToBuffer(rgb, width, height, &page)) {
        SetError(error, "待检测图像无效。");
        return 0;
    }
    vlcore::QuadNorm quad;
    std::string message;
    const bool ok = engine->mlsd != nullptr ? engine->mlsd->Detect(page, &quad, &message)
                                            : engine->docaligner->Detect(page, &quad, &message);
    if (!ok) {
        SetError(error, message.empty() ? "文档四角检测失败。" : message);
        return 0;
    }
    for (int i = 0; i < 4; i++) {
        quad_xy[i * 2] = quad.x[i];
        quad_xy[i * 2 + 1] = quad.y[i];
    }
    return 1;
}

int vlcore_scan_frame_scheme(const vlcore_scan_engine_t* engine) {
    if (engine == nullptr) return -1;
    if (engine->mlsd != nullptr) return 1;
    if (engine->docaligner != nullptr) return 0;
    return -1;
}

int vlcore_scan_detect_lsd(const uint8_t* rgb, int width, int height, float* quad_xy, char** error) {
    if (quad_xy == nullptr) {
        SetError(error, "四角输出缓冲区为空。");
        return 0;
    }
    vlcore::RgbBuffer page;
    if (!ToBuffer(rgb, width, height, &page)) {
        SetError(error, "待检测图像无效。");
        return 0;
    }
    vlcore::QuadNorm quad;
    std::string message;
    if (!vlcore::DetectQuadWithLsd(page, &quad, &message)) {
        SetError(error, message.empty() ? "传统 LSD 未找到边框。" : message);
        return 0;
    }
    for (int i = 0; i < 4; i++) {
        quad_xy[i * 2] = quad.x[i];
        quad_xy[i * 2 + 1] = quad.y[i];
    }
    return 1;
}

int vlcore_scan_lsd_built(void) {
    return vlcore::LsdQuadBuilt() ? 1 : 0;
}

int vlcore_scan_mlsd_built(void) {
    return vlcore::MlsdEngineBuilt() ? 1 : 0;
}

int vlcore_scan_unwarp(vlcore_scan_engine_t* engine, const uint8_t* rgb, int width, int height,
                       uint8_t** out_rgb, int* out_width, int* out_height, char** error) {
    if (out_rgb != nullptr) *out_rgb = nullptr;
    if (engine == nullptr || engine->uvdoc == nullptr) {
        SetError(error, "未加载曲面展平模型。");
        return 0;
    }
    vlcore::RgbBuffer page;
    if (!ToBuffer(rgb, width, height, &page)) {
        SetError(error, "待展平图像无效。");
        return 0;
    }
    vlcore::RgbBuffer out;
    std::string message;
    if (!engine->uvdoc->Flatten(page, &out, &message)) {
        SetError(error, message.empty() ? "曲面展平失败。" : message);
        return 0;
    }
    if (!ExportImage(out, out_rgb, out_width, out_height)) {
        SetError(error, "展平结果分配内存失败。");
        return 0;
    }
    return 1;
}

int vlcore_scan_enhance(vlcore_scan_engine_t* engine, const uint8_t* rgb, int width, int height,
                        const char* task, uint8_t** out_rgb, int* out_width, int* out_height,
                        char** error) {
    return vlcore_scan_enhance_ex(engine, rgb, width, height, task, nullptr, nullptr,
                                  out_rgb, out_width, out_height, error);
}

int vlcore_scan_docres_max_side(void) {
    return vlcore::DocResEngine::kMaxSide;
}

int vlcore_scan_docres_uses_coreml(const vlcore_scan_engine_t* engine) {
    return engine != nullptr && engine->docres && engine->docres->UsesCoreML();
}

void vlcore_scan_set_docres_options(vlcore_scan_engine_t* engine, int tile, int halo, int memory_mb) {
    if (engine != nullptr && engine->docres) {
        engine->docres->Configure(tile, halo, memory_mb);
    }
}

int vlcore_scan_enhance_ex(vlcore_scan_engine_t* engine, const uint8_t* rgb, int width, int height,
                           const char* task, vlcore_cancel_fn canceled, void* user,
                           uint8_t** out_rgb, int* out_width, int* out_height, char** error) try {
    if (out_rgb != nullptr) *out_rgb = nullptr;
    if (engine == nullptr || engine->docres == nullptr) {
        SetError(error, "未加载图像增强模型。");
        return 0;
    }
    vlcore::RgbBuffer page;
    if (!ToBuffer(rgb, width, height, &page)) {
        SetError(error, "待增强图像无效。");
        return 0;
    }
    vlcore::RgbBuffer out;
    std::string message;
    if (!engine->docres->Enhance(page, Safe(task), &out, &message,
                                 [=] { return canceled != nullptr && canceled(user) != 0; })) {
        SetError(error, message.empty() ? "图像增强失败。" : message);
        return 0;
    }
    if (!ExportImage(out, out_rgb, out_width, out_height)) {
        SetError(error, "增强结果分配内存失败。");
        return 0;
    }
    return 1;
} catch (const std::exception& exception) {
    SetError(error, exception.what());
    return 0;
}

int vlcore_scan_attach_moire(vlcore_scan_engine_t* engine, const char* onnx_path, char** error) try {
    if (engine == nullptr) {
        SetError(error, "扫描引擎为空，无法挂载去摩尔纹模型。");
        return 0;
    }
    const std::string path = Safe(onnx_path);
    if (path.empty()) {
        SetError(error, "尚未选择去摩尔纹模型。");
        return 0;
    }
    std::string message;
    auto created = std::unique_ptr<vlcore::MoireEngine>(vlcore::CreateOrtMoireEngine(path, &message));
    if (!created) {
        SetError(error, message.empty() ? "去摩尔纹模型加载失败。" : message);
        return 0;
    }
    engine->moire = std::move(created);
    vlcore::LogLine(vlcore::kLogInfo,
                    "去摩尔纹引擎已就绪：" + BaseName(onnx_path) + "（输入 " +
                        std::to_string(engine->moire->InputSize()) + "）");
    return 1;
} catch (const std::exception& exception) {
    SetError(error, exception.what());
    return 0;
}

int vlcore_scan_moire_attached(const vlcore_scan_engine_t* engine) {
    return engine != nullptr && engine->moire != nullptr ? 1 : 0;
}

int vlcore_scan_moire_input_size(const vlcore_scan_engine_t* engine) {
    return engine != nullptr && engine->moire != nullptr ? engine->moire->InputSize() : 0;
}

int vlcore_scan_moire_built(void) {
    return vlcore::MoireEngineBuilt() ? 1 : 0;
}

int vlcore_scan_remove_moire(vlcore_scan_engine_t* engine, const uint8_t* rgb, int width, int height,
                             vlcore_cancel_fn canceled, void* user,
                             uint8_t** out_rgb, int* out_width, int* out_height, char** error) try {
    if (out_rgb != nullptr) *out_rgb = nullptr;
    if (engine == nullptr || engine->moire == nullptr) {
        SetError(error, "未加载去摩尔纹模型。");
        return 0;
    }
    vlcore::RgbBuffer page;
    if (!ToBuffer(rgb, width, height, &page)) {
        SetError(error, "待去摩尔纹图像无效。");
        return 0;
    }
    vlcore::RgbBuffer out;
    std::string message;
    if (!engine->moire->Remove(page, &out, &message,
                               [=] { return canceled != nullptr && canceled(user) != 0; })) {
        SetError(error, message.empty() ? "去摩尔纹失败。" : message);
        return 0;
    }
    if (!ExportImage(out, out_rgb, out_width, out_height)) {
        SetError(error, "去摩尔纹结果分配内存失败。");
        return 0;
    }
    return 1;
} catch (const std::exception& exception) {
    SetError(error, exception.what());
    return 0;
}

int vlcore_scan_engine_built(void) {
    return vlcore::DocAlignerEngineBuilt() ? 1 : 0;
}

vlcore_translate_engine_t* vlcore_translate_create(const char* model_gguf_path, int n_ctx,
                                                   int n_threads, char** error) try {
    const std::string path = Safe(model_gguf_path);
    vlcore::LogLine(vlcore::kLogInfo,
                    "翻译引擎创建：" + BaseName(model_gguf_path) +
                        "，n_ctx=" + std::to_string(n_ctx > 0 ? n_ctx : 4096) +
                        "，threads=" + std::to_string(n_threads > 0 ? n_threads : 4));
    auto engine = std::make_unique<vlcore_translate_engine>();
    std::string message;
    engine->engine.reset(vlcore::CreateLlamaTranslateEngine(path, n_ctx, n_threads, &message));
    if (!engine->engine) {
        vlcore::LogLine(vlcore::kLogError, "翻译引擎创建失败：" +
                                               (message.empty() ? "未知原因" : message));
        SetError(error, message.empty() ? "翻译模型加载失败。" : message);
        return nullptr;
    }
    vlcore::LogLine(vlcore::kLogInfo, "翻译引擎已就绪。");
    return engine.release();
} catch (const std::exception& exception) {
    SetError(error, exception.what());
    return nullptr;
}

void vlcore_translate_destroy(vlcore_translate_engine_t* engine) {
    delete engine;
}

char* vlcore_translate_text(vlcore_translate_engine_t* engine, const char* text,
                            const char* target_language, int max_tokens, int* prompt_tokens,
                            double* prompt_seconds, int* generated_tokens, double* seconds,
                            char** error) try {
    if (engine == nullptr || engine->engine == nullptr) {
        SetError(error, "翻译引擎未初始化。");
        return nullptr;
    }
    std::string output;
    vlcore::TranslateStats stats;
    std::string message;
    if (!engine->engine->Translate(Safe(text), Safe(target_language), max_tokens, &output, &stats,
                                   &message)) {
        vlcore::LogLine(vlcore::kLogWarn, "翻译失败：" + (message.empty() ? "未知原因" : message));
        SetError(error, message.empty() ? "翻译失败。" : message);
        return nullptr;
    }
    if (prompt_tokens != nullptr) *prompt_tokens = stats.prompt_tokens;
    if (prompt_seconds != nullptr) *prompt_seconds = stats.prompt_seconds;
    if (generated_tokens != nullptr) *generated_tokens = stats.generated_tokens;
    if (seconds != nullptr) *seconds = stats.seconds;
    return Duplicate(output);
} catch (const std::exception& exception) {
    // 与 vlcore_translate_create 对齐：C++ 异常不能穿过 extern "C" 边界。
    vlcore::LogLine(vlcore::kLogError, std::string("翻译异常：") + exception.what());
    SetError(error, std::string("翻译异常：") + exception.what());
    return nullptr;
}

int vlcore_translate_engine_built(void) {
    return vlcore::TranslateEngineBuilt() ? 1 : 0;
}

// MARK: - 传统 OCR 线

vlcore_ocr_engine_t* vlcore_ocr_create(const char* layout_onnx, const char* det_onnx,
                                       const char* rec_onnx, const char* rec_dict,
                                       const char* seal_det_onnx,
                                       const vlcore_ocr_options* options, char** error) {
    try {
        const vlcore::OcrParams params = ToOcrParams(options);
        vlcore::LogLine(vlcore::kLogInfo,
                        "传统 OCR 引擎创建：版面=" + BaseName(layout_onnx) + "（" +
                            (params.use_layout_detection ? "启用" : "关闭") + "），检测=" +
                            BaseName(det_onnx) + "，识别=" + BaseName(rec_onnx) + "，字符表=" +
                            BaseName(rec_dict) + "，印章=" + BaseName(seal_det_onnx) + "（" +
                            (params.use_seal_recognition ? "启用" : "关闭") + "）");

        if (Safe(det_onnx).empty()) {
            SetError(error, "请先在「设置 → 模型文件」里选择文本检测模型。");
            return nullptr;
        }
        if (Safe(rec_onnx).empty()) {
            SetError(error, "请先在「设置 → 模型文件」里选择文本识别模型。");
            return nullptr;
        }

        std::string message;
        std::unique_ptr<vlcore::TextDetEngine> det(
            vlcore::CreateOrtTextDetEngine(Safe(det_onnx), &message));
        if (det == nullptr) {
            SetError(error, message.empty() ? "文本检测模型加载失败。" : message);
            return nullptr;
        }

        std::unique_ptr<vlcore::TextRecEngine> rec(
            vlcore::CreateOrtTextRecEngine(Safe(rec_onnx), Safe(rec_dict), &message));
        if (rec == nullptr) {
            SetError(error, message.empty() ? "文本识别模型加载失败。" : message);
            return nullptr;
        }

        // 版面 / 印章都是可选项：加载失败只降级（日志留痕），不阻断整页识别。
        std::unique_ptr<vlcore::LayoutEngine> layout;
        if (params.use_layout_detection && !Safe(layout_onnx).empty()) {
            layout.reset(vlcore::CreateOrtLayoutEngine(Safe(layout_onnx), &message));
            if (layout == nullptr) {
                vlcore::LogLine(vlcore::kLogWarn, "版面区域检测模型加载失败，本次按纯文本处理：" +
                                                      (message.empty() ? "未知原因" : message));
            }
        }

        std::unique_ptr<vlcore::TextDetEngine> seal;
        if (params.use_seal_recognition && !Safe(seal_det_onnx).empty()) {
            seal.reset(vlcore::CreateOrtTextDetEngine(Safe(seal_det_onnx), &message));
            if (seal == nullptr) {
                vlcore::LogLine(vlcore::kLogWarn, "印章文本检测模型加载失败，本次跳过印章：" +
                                                      (message.empty() ? "未知原因" : message));
            }
        }

        auto engine = std::make_unique<vlcore_ocr_engine>();
        engine->pipeline = std::make_unique<vlcore::OcrPipeline>(
            std::move(layout), std::move(det), std::move(rec), std::move(seal), params);
        return engine.release();
    } catch (const std::exception& exception) {
        vlcore::LogLine(vlcore::kLogError, std::string("传统 OCR 引擎创建异常：") + exception.what());
        SetError(error, std::string("传统 OCR 引擎创建异常：") + exception.what());
        return nullptr;
    }
}

void vlcore_ocr_destroy(vlcore_ocr_engine_t* engine) {
    delete engine;
}

char* vlcore_ocr_run(vlcore_ocr_engine_t* engine, const uint8_t* rgb, int width, int height,
                     vlcore_progress_fn progress, void* user, uint8_t** out_rgb, int* out_width,
                     int* out_height, char** error) {
    try {
        if (out_rgb != nullptr) *out_rgb = nullptr;
        if (engine == nullptr || engine->pipeline == nullptr) {
            SetError(error, "传统 OCR 引擎未初始化。");
            return nullptr;
        }
        vlcore::RgbBuffer page;
        if (!ToBuffer(rgb, width, height, &page)) {
            SetError(error, "待识别图片无效（无法解码）。");
            return nullptr;
        }

        std::string markdown;
        std::vector<vlcore::Block> blocks;
        double seconds = 0.0;
        std::string message;
        const std::function<void(int, int)> on_progress = [progress, user](int done, int total) {
            if (progress != nullptr) progress(done, total, user);
        };

        vlcore::LogLine(vlcore::kLogInfo, "传统 OCR 开始整页识别：" + std::to_string(width) + "x" +
                                              std::to_string(height));
        if (!engine->pipeline->Run(page, on_progress, &markdown, &blocks, &seconds, &message)) {
            vlcore::LogLine(vlcore::kLogError, "传统 OCR 整页失败：" +
                                                   (message.empty() ? "未知原因" : message));
            SetError(error, message.empty() ? "识别失败。" : message);
            return nullptr;
        }
        return Duplicate(OcrResultJson(markdown, blocks, seconds, width, height));
    } catch (const std::exception& exception) {
        // C++ 异常不能穿过 extern "C" 边界。
        vlcore::LogLine(vlcore::kLogError, std::string("传统 OCR 识别异常：") + exception.what());
        SetError(error, std::string("传统 OCR 识别异常：") + exception.what());
        return nullptr;
    }
}

int vlcore_ocr_engine_built(void) {
    return vlcore::TextDetEngineBuilt() && vlcore::TextRecEngineBuilt() ? 1 : 0;
}

int vlcore_ocr_text_det_built(void) {
    return vlcore::TextDetEngineBuilt() ? 1 : 0;
}

int vlcore_ocr_text_rec_built(void) {
    return vlcore::TextRecEngineBuilt() ? 1 : 0;
}

void vlcore_free_string(char* text) {
    std::free(text);
}

void vlcore_free_image(uint8_t* rgb) {
    std::free(rgb);
}

}  // extern "C"
