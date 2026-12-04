// 翻译引擎的桌面基准：同一份 C 接口、同一套提示词，量化档之间只差权重。
//
//   vlcore_translate_bench <model.gguf> [--target Chinese] [--threads N] [--ctx N] [--repeat N]
//
// 输出每段的提示词 / 生成 token 数与 tok/s，最后给一行汇总，便于把 Q8_0 与 Q4_K_M
// 的两份结果并排看。只在 VLCORE_WITH_LLAMA 构建里生成（没链接 llama.cpp 时无法推理）。
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include "vlcore/vlcore_c.h"

namespace {

struct Segment {
    const char* label;
    const char* text;
};

/// 三语文献里的典型段落：阿语正文、英语图注、波斯语短句。
const Segment kSegments[] = {
    {"ar-body",
     "تُعدّ المكتبات الرقمية من أهم الوسائل التي تسهّل الوصول إلى المعرفة، وقد شهدت "
     "السنوات الأخيرة تطورًا كبيرًا في تقنيات التعرف الضوئي على الحروف."},
    {"en-caption",
     "Figure 3: The pipeline normalizes the page geometry before layout analysis, "
     "so that every detected region shares the same coordinate system."},
    {"fa-short", "این نسخه خطی در سدهٔ هشتم هجری کتابت شده است."},
};

void LogSink(int level, const char* message, void* /*user*/) {
    static const char* kNames[] = {"debug", "info", "warn", "error"};
    const int clamped = level < 0 ? 0 : (level > 3 ? 3 : level);
    std::fprintf(stderr, "[%s] %s\n", kNames[clamped], message);
}

double Now() {
    return std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count();
}

}  // namespace

int main(int argc, char** argv) {
    if (argc < 2) {
        std::fprintf(stderr,
                     "用法: %s <model.gguf> [--target Chinese] [--threads N] [--ctx N] [--repeat N]\n",
                     argv[0]);
        return 2;
    }

    std::string model = argv[1];
    std::string target = "Chinese";
    int threads = 4;
    int n_ctx = 4096;
    int repeat = 1;
    for (int i = 2; i < argc; i++) {
        const std::string arg = argv[i];
        const bool has_value = i + 1 < argc;
        if (arg == "--target" && has_value) target = argv[++i];
        else if (arg == "--threads" && has_value) threads = std::atoi(argv[++i]);
        else if (arg == "--ctx" && has_value) n_ctx = std::atoi(argv[++i]);
        else if (arg == "--repeat" && has_value) repeat = std::atoi(argv[++i]);
        else {
            std::fprintf(stderr, "未知参数：%s\n", arg.c_str());
            return 2;
        }
    }

    vlcore_set_log(LogSink, nullptr);
    std::printf("模型: %s\n目标语言: %s\n线程: %d  n_ctx: %d\n\n", model.c_str(), target.c_str(),
                threads, n_ctx);

    char* error = nullptr;
    const double load_started = Now();
    vlcore_translate_engine_t* engine = vlcore_translate_create(model.c_str(), n_ctx, threads, &error);
    const double load_seconds = Now() - load_started;
    if (engine == nullptr) {
        std::fprintf(stderr, "创建失败：%s\n", error != nullptr ? error : "未知原因");
        if (error != nullptr) vlcore_free_string(error);
        return 1;
    }
    std::printf("加载耗时: %.2f s\n\n", load_seconds);

    int total_prompt = 0;
    int total_generated = 0;
    double total_prompt_seconds = 0.0;
    double total_seconds = 0.0;
    int failures = 0;

    for (int round = 0; round < repeat; round++) {
        for (const Segment& segment : kSegments) {
            int prompt_tokens = 0;
            int generated_tokens = 0;
            double prompt_seconds = 0.0;
            double seconds = 0.0;
            char* text = vlcore_translate_text(engine, segment.text, target.c_str(), 512,
                                               &prompt_tokens, &prompt_seconds, &generated_tokens,
                                               &seconds, &error);
            if (text == nullptr) {
                std::fprintf(stderr, "[%s] 失败：%s\n", segment.label,
                             error != nullptr ? error : "未知原因");
                if (error != nullptr) {
                    vlcore_free_string(error);
                    error = nullptr;
                }
                failures++;
                continue;
            }
            total_prompt += prompt_tokens;
            total_generated += generated_tokens;
            total_prompt_seconds += prompt_seconds;
            total_seconds += seconds;
            const double speed = seconds > 0.001 ? generated_tokens / seconds : 0.0;
            const double prefill =
                prompt_seconds > 0.001 ? prompt_tokens / prompt_seconds : 0.0;
            std::printf("[%s] prompt %d tok / %.2f s = %.0f tok/s → 生成 %d tok / %.2f s = %.1f tok/s\n",
                        segment.label, prompt_tokens, prompt_seconds, prefill, generated_tokens,
                        seconds, speed);
            std::printf("    译文: %s\n\n", text);
            vlcore_free_string(text);
        }
    }

    const double overall = total_seconds > 0.001 ? total_generated / total_seconds : 0.0;
    const double overall_prefill =
        total_prompt_seconds > 0.001 ? total_prompt / total_prompt_seconds : 0.0;
    std::printf("---- 汇总 ----\n");
    std::printf("段数 %zu × %d 轮，失败 %d\n", sizeof(kSegments) / sizeof(kSegments[0]), repeat,
                failures);
    std::printf("提示词 %d tok / %.2f s = %.0f tok/s（prefill）\n", total_prompt,
                total_prompt_seconds, overall_prefill);
    std::printf("生成 %d tok / %.2f s = %.1f tok/s（decode）\n", total_generated, total_seconds,
                overall);

    vlcore_translate_destroy(engine);
    return failures == 0 ? 0 : 1;
}
