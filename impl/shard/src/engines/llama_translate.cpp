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
// 分词分三段做：模板与 system 段允许解析特殊 token，**待译文本段不允许**——
// 否则 OCR 文本里出现的 `<|im_end|>` / `<｜hy_Assistant｜>` 字面量会被当成控制 token。
//
// 半截译文一律不返回：生成中断或超出长度预算都按失败处理（调用方据此重试或分段），
// 尾部残缺的 UTF-8 序列在返回前裁掉，避免 ObjC 侧 `stringWithUTF8String` 得到 nil。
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
#include "llama_devices.hpp"
#endif

#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <exception>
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

/// 提示词拆成三段：只有 `prefix` / `suffix` 允许按特殊 token 解析，
/// 待译文本（`user`）走普通分词 —— 否则 OCR 文本里出现的 `<|im_end|>` /
/// `<｜hy_Assistant｜>` 字面量会被当成控制 token，破坏轮次甚至提前结束生成。
struct PromptParts {
    std::string prefix;
    std::string suffix;
    bool add_special = false;                 // 模板里没写 BOS 时由分词器补
    std::vector<std::string> stop_sequences;  // 生成时遇到即结束（兜底格式用）
};

PromptParts BuildPrompt(const std::string& chat_template, const std::string& system) {
    PromptParts parts;
    if (!chat_template.empty() && chat_template.find(kHunyuanUser) != std::string::npos) {
        // Hy-MT 的模板自带 <｜hy_begin▁of▁sentence｜>，不再补 BOS；结束由 EOG token 负责。
        parts.prefix = std::string(kHunyuanBegin) + system + kHunyuanSystemEnd + kHunyuanUser;
        parts.suffix = kHunyuanAssistant;
        return parts;
    }
    if (!chat_template.empty() && chat_template.find("<|im_start|>") != std::string::npos) {
        parts.prefix = "<|im_start|>system\n" + system + "<|im_end|>\n<|im_start|>user\n";
        parts.suffix = "<|im_end|>\n<|im_start|>assistant\n";
        parts.add_special = true;
        parts.stop_sequences = {"<|im_end|>", "<|im_start|>"};
        return parts;
    }
    // 没有任何可识别模板时的兜底：纯文本对话格式，至少能让指令模型跑起来。
    parts.prefix = "System: " + system + "\nUser: ";
    parts.suffix = "\nAssistant:";
    parts.add_special = true;
    parts.stop_sequences = {"\nUser:", "\nSystem:"};
    return parts;
}

/// 追加一段文本的 token。`add_special` 只在第一段（prefix）传 true。
bool AppendTokens(const llama_vocab* vocab, const std::string& text, bool parse_special,
                  bool add_special, std::vector<llama_token>* out) {
    if (text.empty()) return true;
    std::vector<llama_token> buffer(text.size() + 16);
    int32_t count = llama_tokenize(vocab, text.data(), static_cast<int32_t>(text.size()),
                                   buffer.data(), static_cast<int32_t>(buffer.size()),
                                   add_special, parse_special);
    if (count < 0) {
        buffer.resize(static_cast<size_t>(-count) + 16);
        count = llama_tokenize(vocab, text.data(), static_cast<int32_t>(text.size()),
                               buffer.data(), static_cast<int32_t>(buffer.size()),
                               add_special, parse_special);
    }
    if (count < 0) return false;
    out->insert(out->end(), buffer.begin(), buffer.begin() + count);
    return true;
}

/// 取出 token 对应的字节。缓冲区不够时 llama.cpp 返回「需要多少字节」的负值，
/// 不能当成「没有输出」——那样会静默丢字。
std::string PieceOf(const llama_vocab* vocab, llama_token token) {
    char buffer[256];
    int32_t count = llama_token_to_piece(vocab, token, buffer, static_cast<int32_t>(sizeof(buffer)),
                                         0, true);
    if (count >= 0) return std::string(buffer, static_cast<size_t>(count));
    std::vector<char> big(static_cast<size_t>(-count) + 1);
    count = llama_token_to_piece(vocab, token, big.data(), static_cast<int32_t>(big.size()), 0, true);
    return count > 0 ? std::string(big.data(), static_cast<size_t>(count)) : std::string();
}

/// 裁掉尾部不完整的多字节 UTF-8 序列。
///
/// 生成预算在字符中间耗尽时（byte-level BPE 会把一个汉字 / 阿拉伯字母拆成多个 token），
/// 末尾会留下半个字符；带着它过 ObjC 的 `stringWithUTF8String` 会得到 nil。
std::string TrimIncompleteUtf8(const std::string& text) {
    size_t index = text.size();
    size_t continuation = 0;
    while (index > 0 && continuation < 3 &&
           (static_cast<unsigned char>(text[index - 1]) & 0xC0) == 0x80) {
        --index;
        ++continuation;
    }
    if (index == 0) return text;  // 全是后续字节：不该发生，原样返回
    const unsigned char lead = static_cast<unsigned char>(text[index - 1]);
    size_t need = 0;
    if ((lead & 0x80) == 0x00) {
        need = 1;
    } else if ((lead & 0xE0) == 0xC0) {
        need = 2;
    } else if ((lead & 0xF0) == 0xE0) {
        need = 3;
    } else if ((lead & 0xF8) == 0xF0) {
        need = 4;
    } else {
        return text.substr(0, index - 1);  // 非法首字节：直接丢掉
    }
    const size_t have = text.size() - (index - 1);
    return have >= need ? text : text.substr(0, index - 1);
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
            llama_devices::PrepareBackends();
            llama_backend_init();
        });

        LogLine(kLogInfo, "加载翻译权重：" + FileName(model_path));
        const auto load_started = std::chrono::steady_clock::now();

        // 与 VLM 一致：HTP → GPU → CPU，逐档回退。
        const auto plans = llama_devices::BuildPlans();
        int chosen_layers = 0;
        int chosen_threads = n_threads > 0 ? n_threads : 4;
        std::string chosen_label;
        for (const auto & plan : plans) {
            llama_model_params model_params = llama_model_default_params();
            model_params.n_gpu_layers = plan.n_gpu_layers;
            model_params.devices = plan.Devices();
            LogLine(kLogInfo, "尝试加载翻译权重（后端=" + plan.label + "）");
            try {
                model_ = llama_model_load_from_file(model_path.c_str(), model_params);
            } catch (const std::exception & e) {
                LogLine(kLogWarn, "后端 " + plan.label + " 加载抛出异常：" + e.what());
                model_ = nullptr;
            } catch (...) {
                LogLine(kLogWarn, "后端 " + plan.label + " 加载抛出未知异常。");
                model_ = nullptr;
            }
            if (model_ == nullptr) {
                LogLine(kLogWarn, "后端 " + plan.label + " 加载失败，回退到下一优先级。");
                continue;
            }

            llama_context_params ctx_params = llama_context_default_params();
            // 与 vlcore_translate_create 的日志口径保持一致：非正值一律落到默认值。
            ctx_params.n_ctx = static_cast<uint32_t>(n_ctx > 0 ? n_ctx : 4096);
            // 翻译的提示词最长也就一两千 token，n_batch 取 512 足够，还能省一块 KV 预留。
            ctx_params.n_batch = 512;
            ctx_params.n_ubatch = 512;
            ctx_params.n_threads = n_threads > 0 ? n_threads : 4;
            ctx_params.n_threads_batch = ctx_params.n_threads;
            ctx_ = llama_init_from_model(model_, ctx_params);
            if (ctx_ == nullptr) {
                llama_model_free(model_);
                model_ = nullptr;
                LogLine(kLogWarn, "后端 " + plan.label + " 无法创建推理上下文，回退到下一优先级。");
                continue;
            }
            chosen_layers = plan.n_gpu_layers;
            chosen_threads = ctx_params.n_threads;
            chosen_label = plan.label;
            break;
        }
        if (model_ == nullptr || ctx_ == nullptr) {
            SetError(error, "翻译模型加载失败（HTP / GPU / CPU 三种后端均失败）。");
            return false;
        }
        LogLine(kLogInfo, "翻译权重加载完成：用时 " + Seconds(load_started) + " s，后端=" + chosen_label);

        vocab_ = llama_model_get_vocab(model_);
        const char* builtin_template = llama_model_chat_template(model_, nullptr);
        chat_template_ = builtin_template != nullptr ? builtin_template : "";
        LogLine(kLogInfo, "翻译上下文就绪：n_ctx=" + std::to_string(llama_n_ctx(ctx_)) +
                              "，threads=" + std::to_string(chosen_threads) +
                              "，n_gpu_layers=" + std::to_string(chosen_layers) +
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
        const PromptParts parts = BuildPrompt(chat_template_, SystemPrompt(target_language));

        // 分段分词：模板与 system 允许解析特殊 token，待译文本不允许。
        std::vector<llama_token> tokens;
        if (!AppendTokens(vocab_, parts.prefix, /*parse_special*/ true, parts.add_special, &tokens) ||
            !AppendTokens(vocab_, segment, /*parse_special*/ false, false, &tokens) ||
            !AppendTokens(vocab_, parts.suffix, /*parse_special*/ true, false, &tokens) ||
            tokens.empty()) {
            SetError(error, "提示词分词失败（chat template 与词表不匹配？）。");
            return false;
        }
        const int32_t count = static_cast<int32_t>(tokens.size());

        // 上下文只要求「提示词 + 至少一个生成位」；预算按剩余空间夹紧，
        // 不再用「提示词 + 期望预算」去误拒长段落。
        const int32_t n_ctx = static_cast<int32_t>(llama_n_ctx(ctx_));
        const int32_t room = n_ctx - count - 1;
        if (room < 1) {
            SetError(error, "文本超出上下文上限（提示词 " + std::to_string(count) +
                                " token，n_ctx=" + std::to_string(n_ctx) + "）。请分段翻译。");
            return false;
        }
        const int budget = std::min(std::max(1, max_tokens), room);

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
        bool ended = false;  // 遇到 EOG 或 stop 串正常收尾
        bool decode_failed = false;
        const auto started = std::chrono::steady_clock::now();
        for (int step = 0; step < budget; step++) {
            const llama_token token = llama_sampler_sample(sampler, ctx_, -1);
            if (llama_vocab_is_eog(vocab_, token)) {
                ended = true;
                break;
            }

            output += PieceOf(vocab_, token);

            // 兜底格式没有可靠的 EOG，只能靠 stop 串判断模型是不是开始续写下一轮。
            for (const std::string& stop : parts.stop_sequences) {
                if (output.size() >= stop.size() &&
                    output.compare(output.size() - stop.size(), stop.size(), stop) == 0) {
                    output.erase(output.size() - stop.size());
                    ended = true;
                    break;
                }
            }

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
            if (ended) break;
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
                              " tok/s）");

        // 半截译文绝不能当完整译文落盘：中断与超预算都按失败处理，让调用方重试或分段。
        if (decode_failed) {
            SetError(error, "翻译生成中断（llama_decode 失败），未返回不完整译文。详情见设置中的日志。");
            return false;
        }
        if (!ended) {
            SetError(error, "译文超出长度上限（提示词 " + std::to_string(count) + " token，预算 " +
                                std::to_string(budget) + " token）。请分段翻译。");
            return false;
        }

        const std::string trimmed = Trimmed(TrimIncompleteUtf8(output));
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
