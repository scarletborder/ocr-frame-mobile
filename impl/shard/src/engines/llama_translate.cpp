// 纯文本翻译引擎（llama.cpp）：第三阶段。
//
// 与 mtmd_vlm.cpp 的区别只有一个：不吃图。翻译模型（Hy-MT 系列）是普通自回归
// 指令模型，输入是「系统提示词 + 待译文本」，输出是译文。
//
// 提示词按模型自带的 chat template 拼（`tokenizer.chat_template`）。Hy-MT3 的模板是：
//   <｜hy_begin▁of▁sentence｜>{system}<｜hy_place▁holder▁no▁3｜><｜hy_User｜>{text}<｜hy_Assistant｜>
// 这里**不**调 llama_chat_apply_template：它的签名在 llama.cpp 各版本间改过，
// 而模板本身是 GGUF 元数据里的固定字符串，按族识别后自己拼更稳、也更好读。
//
// ⚠️ 适配点：Hy-MT3 的架构是 `hunyuan-dense`，需要 llama.cpp 支持该架构（2025-11 之后的主线）。
#include "vlcore/engines.hpp"

// 自动探测 llama.cpp 头：iOS 的 xcframework 是 <llama/…>，Android / 桌面是平铺的 <llama.h>。
#if defined(VLCORE_WITH_LLAMA)
#define VLCORE_TRANSLATE_LLAMA 1
#elif !defined(VLCORE_WITHOUT_LLAMA) && \
    (__has_include(<llama/llama.h>) || __has_include(<llama.h>))
#define VLCORE_TRANSLATE_LLAMA 1
#endif

#if defined(VLCORE_TRANSLATE_LLAMA)
#if __has_include(<llama/llama.h>)
#include <llama/llama.h>
#else
#include <llama.h>
#endif
#endif

#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

namespace vlcore {
namespace {

void SetError(std::string* error, const std::string& message) {
    if (error != nullptr) *error = message;
}

#if defined(VLCORE_TRANSLATE_LLAMA)

std::string Trimmed(const std::string& text) {
    const char* kSpace = " \t\r\n";
    const size_t first = text.find_first_not_of(kSpace);
    if (first == std::string::npos) return std::string();
    const size_t last = text.find_last_not_of(kSpace);
    return text.substr(first, last - first + 1);
}

std::string FileName(const std::string& path) {
    const size_t slash = path.find_last_of("/\\");
    return slash == std::string::npos ? path : path.substr(slash + 1);
}

std::string Seconds(const std::chrono::steady_clock::time_point& started) {
    const double elapsed =
        std::chrono::duration<double>(std::chrono::steady_clock::now() - started).count();
    char buffer[32];
    std::snprintf(buffer, sizeof(buffer), "%.2f", elapsed);
    return std::string(buffer);
}

/// llama.cpp / ggml 的日志也转进共享核心的日志通道（与 mtmd_vlm.cpp 同一做法）。
void LlamaLogCallback(enum ggml_log_level level, const char* text, void* /*user*/) {
    if (text == nullptr) return;
    LogLevel mapped = kLogDebug;
    switch (level) {
        case GGML_LOG_LEVEL_ERROR: mapped = kLogError; break;
        case GGML_LOG_LEVEL_WARN: mapped = kLogWarn; break;
        case GGML_LOG_LEVEL_INFO: mapped = kLogInfo; break;
        default: mapped = kLogDebug; break;
    }
    std::string line(text);
    while (!line.empty() && (line.back() == '\n' || line.back() == '\r')) line.pop_back();
    if (line.empty()) return;
    LogLine(mapped, line);
}

/// Hy-MT 系列（Hy-MT2 / Hy-MT3）的模板特征。
constexpr const char* kHunyuanUser = "<｜hy_User｜>";
constexpr const char* kHunyuanAssistant = "<｜hy_Assistant｜>";
constexpr const char* kHunyuanBegin = "<｜hy_begin▁of▁sentence｜>";
/// 模板里 system 之后的占位 token（`<｜hy_place▁holder▁no▁3｜>`）。
constexpr const char* kHunyuanSystemEnd = "<｜hy_place▁holder▁no▁3｜>";

/// 官方提示词：`Translate the following segment into {Language}, without additional explanation.`
std::string SystemPrompt(const std::string& target_language) {
    const std::string language = target_language.empty() ? "Chinese" : target_language;
    return "Translate the following segment into " + language + ", without additional explanation.";
}

/// 按模板族拼提示词。返回的字符串里含特殊 token 字面量，tokenize 时必须 parse_special。
std::string BuildPrompt(const std::string& chat_template, const std::string& system,
                        const std::string& user) {
    if (!chat_template.empty() && chat_template.find(kHunyuanUser) != std::string::npos) {
        std::string prompt = kHunyuanBegin;
        prompt += system;
        prompt += kHunyuanSystemEnd;
        prompt += kHunyuanUser;
        prompt += user;
        prompt += kHunyuanAssistant;
        return prompt;
    }
    if (!chat_template.empty() && chat_template.find("<|im_start|>") != std::string::npos) {
        return "<|im_start|>system\n" + system + "<|im_end|>\n<|im_start|>user\n" + user +
               "<|im_end|>\n<|im_start|>assistant\n";
    }
    // 没有任何可识别模板时的兜底：纯文本对话格式，至少能让指令模型跑起来。
    return "System: " + system + "\nUser: " + user + "\nAssistant:";
}

class LlamaTranslateEngine final : public TranslateEngine {
public:
    ~LlamaTranslateEngine() override {
        if (ctx_ != nullptr) llama_free(ctx_);
        if (model_ != nullptr) llama_model_free(model_);
    }

    bool Init(const std::string& model_path, int n_ctx, int n_threads, std::string* error) {
        static std::once_flag backend_once;
        std::call_once(backend_once, []() {
            llama_log_set(LlamaLogCallback, nullptr);
            llama_backend_init();
        });

        LogLine(kLogInfo, "加载翻译权重：" + FileName(model_path));
        const auto load_started = std::chrono::steady_clock::now();

        llama_model_params model_params = llama_model_default_params();
        model_params.n_gpu_layers = 999;   // 有 GPU 后端时全部卸载，否则 llama.cpp 自行回落 CPU
        model_ = llama_model_load_from_file(model_path.c_str(), model_params);
        if (model_ == nullptr) {
            SetError(error, "翻译模型加载失败（文件损坏或架构不受当前 llama.cpp 支持）。");
            return false;
        }
        LogLine(kLogInfo, "翻译权重加载完成：用时 " + Seconds(load_started) + " s");

        llama_context_params ctx_params = llama_context_default_params();
        ctx_params.n_ctx = static_cast<uint32_t>(std::max(512, n_ctx));
        // 翻译的提示词最长也就一两千 token，n_batch 取 512 足够，还能省一块 KV 预留。
        ctx_params.n_batch = 512;
        ctx_params.n_ubatch = 512;
        ctx_params.n_threads = std::max(1, n_threads);
        ctx_params.n_threads_batch = std::max(1, n_threads);
        ctx_ = llama_init_from_model(model_, ctx_params);
        if (ctx_ == nullptr) {
            SetError(error, "翻译推理上下文创建失败（内存不足？请关闭其他应用后重试）。");
            return false;
        }
        vocab_ = llama_model_get_vocab(model_);
        const char* builtin_template = llama_model_chat_template(model_, nullptr);
        chat_template_ = builtin_template != nullptr ? builtin_template : "";
        LogLine(kLogInfo, "翻译上下文就绪：n_ctx=" + std::to_string(llama_n_ctx(ctx_)) +
                              "，threads=" + std::to_string(ctx_params.n_threads) +
                              "，模板=" +
                              (chat_template_.find(kHunyuanUser) != std::string::npos
                                   ? "Hy-MT"
                                   : (chat_template_.empty() ? "无（用兜底格式）" : "通用")));
        return true;
    }

    bool Translate(const std::string& text, const std::string& target_language, int max_tokens,
                   std::string* out, TranslateStats* stats, std::string* error) override {
        const std::string segment = Trimmed(text);
        if (segment.empty()) {
            SetError(error, "待翻译文本为空。");
            return false;
        }

        std::lock_guard<std::mutex> lock(mutex_);
        const std::string prompt =
            BuildPrompt(chat_template_, SystemPrompt(target_language), segment);

        std::vector<llama_token> tokens(prompt.size() + 16);
        int32_t count = llama_tokenize(vocab_, prompt.c_str(), static_cast<int32_t>(prompt.size()),
                                       tokens.data(), static_cast<int32_t>(tokens.size()),
                                       /*add_special*/ false, /*parse_special*/ true);
        if (count < 0) {
            tokens.resize(static_cast<size_t>(-count) + 16);
            count = llama_tokenize(vocab_, prompt.c_str(), static_cast<int32_t>(prompt.size()),
                                   tokens.data(), static_cast<int32_t>(tokens.size()),
                                   /*add_special*/ false, /*parse_special*/ true);
        }
        if (count <= 0) {
            SetError(error, "提示词分词失败（chat template 与词表不匹配？）。");
            return false;
        }
        tokens.resize(static_cast<size_t>(count));

        const int32_t n_ctx = static_cast<int32_t>(llama_n_ctx(ctx_));
        if (count + std::max(1, max_tokens) > n_ctx) {
            SetError(error, "文本超出上下文上限（提示词 " + std::to_string(count) + " token，n_ctx=" +
                                std::to_string(n_ctx) + "）。请分段翻译。");
            return false;
        }

        llama_memory_clear(llama_get_memory(ctx_), true);

        // 提示词求值：按 n_batch 切片，只让最后一个 token 出 logits。
        const auto prefill_started = std::chrono::steady_clock::now();
        const int32_t n_batch = std::max<int32_t>(1, llama_n_batch(ctx_));
        for (int32_t offset = 0; offset < count; offset += n_batch) {
            const int32_t take = std::min(n_batch, count - offset);
            llama_batch batch = llama_batch_init(take, 0, 1);
            for (int32_t k = 0; k < take; k++) {
                const int32_t slot = batch.n_tokens++;
                batch.token[slot] = tokens[static_cast<size_t>(offset + k)];
                batch.pos[slot] = offset + k;
                batch.n_seq_id[slot] = 1;
                batch.seq_id[slot][0] = 0;
                batch.logits[slot] = (offset + take == count && k + 1 == take) ? 1 : 0;
            }
            const int32_t rc = llama_decode(ctx_, batch);
            llama_batch_free(batch);
            if (rc != 0) {
                SetError(error, "提示词求值失败（llama_decode 返回 " + std::to_string(rc) +
                                    "，具体原因见上一行 llama.cpp 输出）。");
                return false;
            }
        }
        if (stats != nullptr) {
            stats->prompt_tokens = count;
            stats->prompt_seconds =
                std::chrono::duration<double>(std::chrono::steady_clock::now() - prefill_started)
                    .count();
        }

        llama_sampler_chain_params sampler_params = llama_sampler_chain_default_params();
        sampler_params.no_perf = true;
        llama_sampler* sampler = llama_sampler_chain_init(sampler_params);
        llama_sampler_chain_add(sampler, llama_sampler_init_greedy());

        std::string output;
        llama_pos n_past = count;
        int generated = 0;
        bool decode_failed = false;
        const auto started = std::chrono::steady_clock::now();
        const int budget = std::max(1, max_tokens);
        for (int step = 0; step < budget; step++) {
            const llama_token token = llama_sampler_sample(sampler, ctx_, -1);
            if (llama_vocab_is_eog(vocab_, token)) break;

            char piece[256];
            const int32_t n = llama_token_to_piece(vocab_, token, piece,
                                                   static_cast<int32_t>(sizeof(piece)), 0, true);
            if (n > 0) output.append(piece, static_cast<size_t>(n));

            llama_batch batch = llama_batch_init(1, 0, 1);
            batch.token[0] = token;
            batch.pos[0] = n_past;
            batch.n_seq_id[0] = 1;
            batch.seq_id[0][0] = 0;
            batch.logits[0] = 1;
            batch.n_tokens = 1;
            const int32_t rc = llama_decode(ctx_, batch);
            llama_batch_free(batch);
            generated += 1;
            if (rc != 0) {
                decode_failed = true;
                LogLine(kLogWarn, "翻译生成过程中 llama_decode 返回 " + std::to_string(rc) +
                                      "，第 " + std::to_string(generated) + " 个 token 后中断");
                break;
            }
            n_past += 1;
        }
        llama_sampler_free(sampler);

        const double seconds =
            std::chrono::duration<double>(std::chrono::steady_clock::now() - started).count();
        if (stats != nullptr) {
            stats->generated_tokens = generated;
            stats->seconds = seconds;
        }
        char speed_text[32];
        std::snprintf(speed_text, sizeof(speed_text), "%.1f",
                      seconds > 0.001 ? generated / seconds : 0.0);
        LogLine(kLogInfo, "翻译 " + std::to_string(count) + " → " + std::to_string(generated) +
                              " token，生成用时 " + Seconds(started) + " s（" + speed_text +
                              " tok/s）" + (decode_failed ? "；生成中断，译文可能不完整" : ""));

        const std::string trimmed = Trimmed(output);
        if (trimmed.empty()) {
            SetError(error, "模型没有输出任何内容。");
            return false;
        }
        if (out != nullptr) *out = trimmed;
        return true;
    }

private:
    llama_model* model_{nullptr};
    llama_context* ctx_{nullptr};
    const llama_vocab* vocab_{nullptr};
    std::string chat_template_;
    std::mutex mutex_;
};

#endif  // VLCORE_TRANSLATE_LLAMA

}  // namespace

bool TranslateEngineBuilt() {
#if defined(VLCORE_TRANSLATE_LLAMA)
    return true;
#else
    return false;
#endif
}

TranslateEngine* CreateLlamaTranslateEngine(const std::string& model_path, int n_ctx, int n_threads,
                                            std::string* error) {
#if !defined(VLCORE_TRANSLATE_LLAMA)
    (void)model_path;
    (void)n_ctx;
    (void)n_threads;
    SetError(error, "当前构建未编译 llama.cpp 翻译引擎（VLCORE_WITH_LLAMA）。");
    return nullptr;
#else
    if (model_path.empty()) {
        SetError(error, "尚未选择翻译模型（.gguf）。");
        return nullptr;
    }
    auto* engine = new LlamaTranslateEngine();
    std::string init_error;
    if (!engine->Init(model_path, n_ctx, n_threads, &init_error)) {
        SetError(error, init_error.empty() ? "翻译模型加载失败。" : init_error);
        delete engine;
        return nullptr;
    }
    return engine;
#endif
}

}  // namespace vlcore
