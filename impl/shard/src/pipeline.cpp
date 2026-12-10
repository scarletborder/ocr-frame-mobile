#include "vlcore/pipeline.hpp"

#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <utility>

namespace vlcore {
namespace {

void SetError(std::string* error, const std::string& message) {
    if (error != nullptr) *error = message;
}

std::string Fixed(double value, int precision) {
    char buffer[32];
    std::snprintf(buffer, sizeof(buffer), "%.*f", precision, value);
    return std::string(buffer);
}

std::string Seconds(double value) {
    return Fixed(value, 2);
}

double Since(const std::chrono::steady_clock::time_point& started) {
    return std::chrono::duration<double>(std::chrono::steady_clock::now() - started).count();
}

}  // namespace

Pipeline::Pipeline(std::unique_ptr<LayoutEngine> layout, std::unique_ptr<OrientationEngine> orientation,
                   std::unique_ptr<VlmEngine> vlm, VlmProfile profile)
    : layout_(std::move(layout)), orientation_(std::move(orientation)), vlm_(std::move(vlm)),
      profile_(profile) {}

void Pipeline::set_remote(RemoteRecognizeFn fn, void* user) {
    remote_ = fn;
    remote_user_ = user;
}

bool Pipeline::Normalize(const RgbBuffer& page, GeometryResult* geometry) const {
    return NormalizePage(page, geometry_, orientation_.get(), geometry);
}

bool Pipeline::Detect(const RgbBuffer& page, std::vector<Block>* blocks, std::string* error) const {
    if (layout_ == nullptr) {
        SetError(error, "尚未加载版面分析模型。");
        return false;
    }
    if (!page.Valid()) {
        SetError(error, "待识别图片无效（无法解码）。");
        return false;
    }

    LayoutInput input;
    if (!BuildLayoutInput(page, &input)) {
        SetError(error, "版面分析预处理失败。");
        return false;
    }

    std::vector<float> rows;
    LayoutOrder order;
    int stride = 7;
    std::string layout_error;
    if (!layout_->RunWithOrder(input, page.width, page.height, &rows, &order, &stride, &layout_error)) {
        LogLine(kLogError, "版面推理失败：" + (layout_error.empty() ? std::string("未知原因")
                                                                  : layout_error));
        SetError(error, layout_error.empty() ? "版面分析推理失败。" : layout_error);
        return false;
    }

    const auto decode_started = std::chrono::steady_clock::now();
    const int row_count = stride > 0 ? static_cast<int>(rows.size() / static_cast<size_t>(stride)) : 0;
    // 10 列 = V4 的四点框（顺序由关系矩阵解码）；7 列 = V3（末列自带顺序）。
    const bool quad = stride >= 10;
    *blocks = quad ? DecodeLayoutQuad(rows.data(), row_count, page.width, page.height, params_,
                                      order.Valid() ? &order : nullptr)
                   : DecodeLayout(rows.data(), row_count, page.width, page.height, params_);
    LogLine(kLogInfo, "版面后处理：页面 " + std::to_string(page.width) + "x" +
                          std::to_string(page.height) + "，阈值 " +
                          Fixed(params_.score_threshold, 2) + "，" +
                          (quad ? std::string("四点框(V4)") : std::string("矩形(V3)")) + "，留下 " +
                          std::to_string(blocks->size()) + " 块，用时 " + Seconds(Since(decode_started)) +
                          " s");
    if (blocks->empty()) {
        SetError(error, "没有检测到任何版面区域，请换一张更清晰的图片。");
        return false;
    }
    return true;
}

bool Pipeline::Recognize(const RgbBuffer& block_image, const std::string& label,
                         std::string* text, std::string* error) {
    if (!block_image.Valid()) {
        SetError(error, "版面块图像为空。");
        return false;
    }

    const RgbBuffer limited = LimitPixels(block_image);
    // 块提示词按族取（PaddleOCR-VL 按 label 选 "OCR:" / "Table Recognition:" …；
    // dots / surya / nuqta 用各自的固定整块指令）。
    const std::string prompt = PromptForBlock(profile_.family, label);
    const int max_tokens = profile_.max_new_tokens > 0 ? profile_.max_new_tokens
                                                       : Preset::kMaxNewTokens;

    if (vlm_ != nullptr) {
        std::string vlm_error;
        if (!vlm_->Generate(limited, prompt, max_tokens, text, &vlm_error)) {
            SetError(error, vlm_error.empty() ? "视觉语言模型识别失败。" : vlm_error);
            return false;
        }
        return true;
    }

    if (remote_ != nullptr) {
        char* message = nullptr;
        char* result = remote_(limited.pixels.data(), limited.width, limited.height,
                               prompt.c_str(), remote_user_, &message);
        if (result == nullptr) {
            SetError(error, message != nullptr ? std::string(message) : std::string("远程识别失败。"));
            if (message != nullptr) std::free(message);
            return false;
        }
        *text = result;
        std::free(result);
        return true;
    }

    SetError(error, "尚未加载视觉语言模型，也没有配置远程识别服务。");
    return false;
}

bool Pipeline::Run(const RgbBuffer& page, const std::function<void(int, int)>& progress,
                   std::string* markdown, std::vector<Block>* blocks, double* seconds,
                   GeometryResult* geometry, std::string* error, bool scan_prepared) {
    const auto started = std::chrono::steady_clock::now();

    // ① 几何归一化：先让页面「正立 + 文字行水平」，版面与 VLM 才拿得到干净的块。
    // 这一步失败（只可能是输入无效）必须直接报错；单步置信度不足时它会安全跳过。
    GeometryResult normalized;
    GeometryParams params = geometry_;
    if (scan_prepared) {
        params.enable_orientation = false;
        params.enable_rectify = false;
    }
    if (!NormalizePage(page, params, orientation_.get(), &normalized)) {
        SetError(error, "待识别图片无效（无法解码）。");
        return false;
    }
    if (scan_prepared) {
        const std::string selection = "采用扫描页选区，不重新判方向或裁纸张";
        normalized.note = normalized.transformed ? selection + "；" + normalized.note : selection;
    }
    // transformed=false 时归一化页面就是输入原图，直接用 page 避免多一次全页拷贝。
    const RgbBuffer& work = normalized.transformed ? normalized.image : page;
    LogLine(scan_prepared || normalized.transformed ? kLogInfo : kLogDebug,
            "几何归一化：" + normalized.note + "，识别页面 " + std::to_string(work.width) + "x" +
                std::to_string(work.height));

    // ② 整页模式：没装版面模型，或预设里显式「跳过版面」。
    //    dots / surya 的整页提示词自带坐标，nuqta 只有纯文本（一个覆盖整页的块）。
    if (page_mode()) {
        if (progress) progress(1, 1);
        if (layout_ == nullptr && !profile_.skip_layout) {
            LogLine(kLogWarn, "未加载版面模型，按整页模式识别");
        }
        const RgbBuffer input = LimitPixels(work, profile_.page_max_pixels);
        if (input.width != work.width || input.height != work.height) {
            LogLine(kLogInfo, "整页模式：页面 " + std::to_string(work.width) + "x" +
                                  std::to_string(work.height) + " 缩到 " +
                                  std::to_string(input.width) + "x" + std::to_string(input.height) +
                                  " 送模型（坐标按比例映回）");
        }
        const std::string prompt = PromptForPage(profile_.family);
        const int max_tokens = profile_.max_new_tokens > 0 ? profile_.max_new_tokens
                                                           : Preset::kMaxNewTokens;

        std::string text;
        std::string page_error;
        bool ok = false;
        if (vlm_ != nullptr) {
            ok = vlm_->Generate(input, prompt, max_tokens, &text, &page_error);
        } else if (remote_ != nullptr) {
            char* message = nullptr;
            char* result = remote_(input.pixels.data(), input.width, input.height, prompt.c_str(),
                                   remote_user_, &message);
            if (result != nullptr) {
                text = result;
                std::free(result);
                ok = true;
            } else if (message != nullptr) {
                page_error = message;
                std::free(message);
            }
        } else {
            page_error = "尚未加载视觉语言模型，也没有配置远程识别服务。";
        }
        if (!ok) {
            LogLine(kLogError, "整页识别失败：" + page_error);
            SetError(error, page_error.empty() ? "整页识别失败。" : page_error);
            return false;
        }

        bool fallback = false;
        std::vector<Block> parsed = ParsePageBlocks(profile_.family, text, input.width, input.height,
                                                    work.width, work.height, &fallback);
        // 解析不出坐标（nuqta，或模型输出不是合法 JSON / HTML）：直接拿原始输出当 Markdown。
        if (fallback) {
            LogLine(kLogWarn, "整页模式：输出没有可解析的版面坐标，按整页文本处理");
        }
        if (markdown != nullptr) *markdown = fallback ? parsed[0].text : RenderMarkdown(parsed);
        if (blocks != nullptr) *blocks = parsed;
        if (geometry != nullptr) *geometry = std::move(normalized);
        const double page_seconds = Since(started);
        if (seconds != nullptr) *seconds = page_seconds;
        LogLine(kLogInfo, "整页汇总：" + std::string(VlmFamilyCodeName(profile_.family)) + "，" +
                              std::to_string(parsed.size()) + " 块，总用时 " +
                              Seconds(page_seconds) + " s");
        return true;
    }

    std::vector<Block> detected;
    if (!Detect(work, &detected, error)) return false;

    const int total = static_cast<int>(detected.size());
    int done = 0;
    int failed = 0;
    for (Block& block : detected) {
        done += 1;
        if (progress) progress(done, total);

        const std::string where = "[" + std::to_string(done) + "/" + std::to_string(total) + "] " +
                                  block.label + " " + Fixed(block.box.Width(), 0) + "x" +
                                  Fixed(block.box.Height(), 0);

        if (!ShouldRecognize(block.label)) {
            block.recognized = false;
            block.error = "该标签在本预设下不送视觉模型（插图或已关闭的专项识别）";
            LogLine(kLogInfo, where + "：不送视觉模型");
            continue;
        }
        const RgbBuffer crop = CropRgb(work, block.box);
        if (!crop.Valid()) {
            block.recognized = false;
            block.error = "版面块裁剪失败（框越界或尺寸为零）";
            LogLine(kLogWarn, where + "：裁剪失败，跳过");
            continue;
        }

        const auto block_started = std::chrono::steady_clock::now();
        std::string text;
        std::string block_error;
        if (Recognize(crop, block.label, &text, &block_error)) {
            block.text = text;
            block.recognized = true;
            LogLine(kLogInfo, where + "：已识别 " + std::to_string(text.size()) + " 字节，用时 " +
                                  Seconds(Since(block_started)) + " s");
        } else {
            // 单块失败只标记未识别，保留标签与几何，避免整页失败；
            // 但原因必须带出去，否则端上只能看到「未识别」而无法定位。
            block.recognized = false;
            block.error = block_error.empty() ? "识别失败（无详细信息）" : block_error;
            failed += 1;
            LogLine(kLogError, where + "：失败 —— " + block.error);
        }
    }

    if (markdown != nullptr) *markdown = RenderMarkdown(detected);
    if (blocks != nullptr) *blocks = detected;
    if (geometry != nullptr) *geometry = std::move(normalized);
    const double elapsed = Since(started);
    if (seconds != nullptr) *seconds = elapsed;
    LogLine(failed > 0 ? kLogWarn : kLogInfo,
            "整页汇总：版面 " + std::to_string(total) + " 块，未识别 " + std::to_string(failed) +
                " 块，总用时 " + Seconds(elapsed) + " s");
    return true;
}

}  // namespace vlcore
