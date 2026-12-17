// 阶段二 · 视觉语言模型族：对话包装、提示词、整页输出解析。
//
// 四族模型只差三件事：对话包装（chat template）、提示词、输出协议。流水线形状不变
// （几何 → 版面 → 逐块 VLM → Markdown）；坐标默认由 PP-DocLayout（推荐 V4，兼容 V3）提供，
// 只有「跳过版面」时才让 VLM 自己吐坐标（dots / surya）或纯文本（nuqta）。
//
// 包装文本按各 GGUF 自带的 chat template 逐字拼 —— 与翻译引擎同一策略，
// 不调用 llama_chat_apply_template（签名在 llama.cpp 各版本间改过）：
//   PaddleOCR-VL  User: <media>{prompt}\nAssistant:\n
//   dots.ocr      <|user|><media>{prompt}<|endofuser|>\n<|assistant|>
//   surya / nuqta <|im_start|>user\n<media>{prompt}<|im_end|>\n<|im_start|>assistant\n
//
// 提示词全部来自官方仓库（改一个字都可能掉精度，不要意译）：
//   dots.ocr  github.com/rednote-hilab/dots.ocr  dots_ocr/utils/prompts.py
//   surya-2.5 github.com/datalab-to/surya      surya/inference/prompts.py
//   nuqta     huggingface.co/SalahALHaismawi/Nuqta-OCR-4B-GGUF 模型卡「Prompts」
#include "vlcore/core.hpp"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <utility>

namespace vlcore {
namespace {

std::string LowerAscii(const std::string& text) {
    std::string out;
    out.reserve(text.size());
    for (char ch : text) {
        out.push_back(ch >= 'A' && ch <= 'Z' ? static_cast<char>(ch - 'A' + 'a') : ch);
    }
    return out;
}

bool StartsWith(const std::string& text, size_t at, const char* prefix) {
    const size_t length = std::strlen(prefix);
    return at + length <= text.size() && text.compare(at, length, prefix) == 0;
}

void TrimInPlace(std::string* text) {
    const auto is_space = [](unsigned char ch) {
        return ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r';
    };
    size_t begin = 0;
    size_t end = text->size();
    while (begin < end && is_space(static_cast<unsigned char>((*text)[begin]))) begin++;
    while (end > begin && is_space(static_cast<unsigned char>((*text)[end - 1]))) end--;
    if (begin == 0 && end == text->size()) return;
    *text = text->substr(begin, end - begin);
}

void AppendUtf8(unsigned int codepoint, std::string* out) {
    if (codepoint <= 0x7F) {
        out->push_back(static_cast<char>(codepoint));
    } else if (codepoint <= 0x7FF) {
        out->push_back(static_cast<char>(0xC0 | (codepoint >> 6)));
        out->push_back(static_cast<char>(0x80 | (codepoint & 0x3F)));
    } else if (codepoint <= 0xFFFF) {
        out->push_back(static_cast<char>(0xE0 | (codepoint >> 12)));
        out->push_back(static_cast<char>(0x80 | ((codepoint >> 6) & 0x3F)));
        out->push_back(static_cast<char>(0x80 | (codepoint & 0x3F)));
    } else {
        out->push_back(static_cast<char>(0xF0 | (codepoint >> 18)));
        out->push_back(static_cast<char>(0x80 | ((codepoint >> 12) & 0x3F)));
        out->push_back(static_cast<char>(0x80 | ((codepoint >> 6) & 0x3F)));
        out->push_back(static_cast<char>(0x80 | (codepoint & 0x3F)));
    }
}

/// 极简 JSON 值：只覆盖 dots.ocr 整页输出的形状（数组 / 对象 / 字符串 / 数字）。
struct JValue {
    enum Kind { kNull, kBool, kNumber, kString, kArray, kObject } kind{kNull};
    bool boolean{false};
    double number{0.0};
    std::string text;
    std::vector<JValue> items;
    std::vector<std::pair<std::string, JValue>> fields;

    const JValue* Find(const char* key) const {
        for (const auto& field : fields) {
            if (field.first == key) return &field.second;
        }
        return nullptr;
    }
};

class JsonReader {
public:
    explicit JsonReader(const std::string& source) : source_(source) {}

    bool Read(JValue* out) {
        SkipSpace();
        return ReadValue(out, 0);
    }

private:
    const std::string& source_;
    size_t pos_{0};
    static constexpr int kMaxDepth = 64;

    bool Eof() const { return pos_ >= source_.size(); }
    char Peek() const { return Eof() ? '\0' : source_[pos_]; }

    void SkipSpace() {
        while (!Eof()) {
            const char ch = source_[pos_];
            if (ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r') {
                pos_++;
                continue;
            }
            break;
        }
    }

    bool ReadHex4(unsigned int* out) {
        if (pos_ + 4 > source_.size()) return false;
        unsigned int value = 0;
        for (int i = 0; i < 4; i++) {
            const char ch = source_[pos_++];
            value <<= 4;
            if (ch >= '0' && ch <= '9') value |= static_cast<unsigned int>(ch - '0');
            else if (ch >= 'a' && ch <= 'f') value |= static_cast<unsigned int>(ch - 'a' + 10);
            else if (ch >= 'A' && ch <= 'F') value |= static_cast<unsigned int>(ch - 'A' + 10);
            else return false;
        }
        *out = value;
        return true;
    }

    bool ReadString(std::string* out) {
        if (Peek() != '"') return false;
        pos_++;
        out->clear();
        while (!Eof()) {
            const char ch = source_[pos_++];
            if (ch == '"') return true;
            if (ch != '\\') {
                out->push_back(ch);
                continue;
            }
            if (Eof()) return false;
            const char esc = source_[pos_++];
            switch (esc) {
                case '"': out->push_back('"'); break;
                case '\\': out->push_back('\\'); break;
                case '/': out->push_back('/'); break;
                case 'b': out->push_back('\b'); break;
                case 'f': out->push_back('\f'); break;
                case 'n': out->push_back('\n'); break;
                case 'r': out->push_back('\r'); break;
                case 't': out->push_back('\t'); break;
                case 'u': {
                    unsigned int codepoint = 0;
                    if (!ReadHex4(&codepoint)) return false;
                    // 代理对：高位 + 紧随的 \uXXXX 低位。
                    if (codepoint >= 0xD800 && codepoint <= 0xDBFF && pos_ + 1 < source_.size() &&
                        source_[pos_] == '\\' && source_[pos_ + 1] == 'u') {
                        pos_ += 2;
                        unsigned int low = 0;
                        if (!ReadHex4(&low)) return false;
                        if (low >= 0xDC00 && low <= 0xDFFF) {
                            codepoint = 0x10000 + ((codepoint - 0xD800) << 10) + (low - 0xDC00);
                        }
                    }
                    AppendUtf8(codepoint, out);
                    break;
                }
                default: out->push_back(esc); break;
            }
        }
        return false;
    }

    bool ReadLiteral(const char* literal, JValue::Kind kind, JValue* out) {
        const size_t length = std::strlen(literal);
        if (source_.compare(pos_, length, literal) != 0) return false;
        pos_ += length;
        out->kind = kind;
        out->boolean = kind == JValue::kBool && literal[0] == 't';
        return true;
    }

    bool ReadNumber(JValue* out) {
        const char* begin = source_.c_str() + pos_;
        char* end = nullptr;
        const double value = std::strtod(begin, &end);
        if (end == begin) return false;
        pos_ += static_cast<size_t>(end - begin);
        out->kind = JValue::kNumber;
        out->number = value;
        return true;
    }

    bool ReadArray(JValue* out, int depth) {
        if (Peek() != '[') return false;
        pos_++;
        out->kind = JValue::kArray;
        SkipSpace();
        if (Peek() == ']') {
            pos_++;
            return true;
        }
        while (true) {
            JValue item;
            if (!ReadValue(&item, depth + 1)) return false;
            out->items.push_back(std::move(item));
            SkipSpace();
            if (Peek() == ',') {
                pos_++;
                continue;
            }
            if (Peek() == ']') {
                pos_++;
                return true;
            }
            return false;
        }
    }

    bool ReadObject(JValue* out, int depth) {
        if (Peek() != '{') return false;
        pos_++;
        out->kind = JValue::kObject;
        SkipSpace();
        if (Peek() == '}') {
            pos_++;
            return true;
        }
        while (true) {
            SkipSpace();
            std::string key;
            if (!ReadString(&key)) return false;
            SkipSpace();
            if (Peek() != ':') return false;
            pos_++;
            JValue value;
            if (!ReadValue(&value, depth + 1)) return false;
            out->fields.emplace_back(std::move(key), std::move(value));
            SkipSpace();
            if (Peek() == ',') {
                pos_++;
                continue;
            }
            if (Peek() == '}') {
                pos_++;
                return true;
            }
            return false;
        }
    }

    bool ReadValue(JValue* out, int depth) {
        if (out == nullptr || depth > kMaxDepth) return false;
        SkipSpace();
        if (Eof()) return false;
        switch (Peek()) {
            case '{': return ReadObject(out, depth);
            case '[': return ReadArray(out, depth);
            case '"':
                out->kind = JValue::kString;
                return ReadString(&out->text);
            case 't': return ReadLiteral("true", JValue::kBool, out);
            case 'f': return ReadLiteral("false", JValue::kBool, out);
            case 'n': return ReadLiteral("null", JValue::kNull, out);
            default: return ReadNumber(out);
        }
    }
};

bool ReadBBox(const JValue* value, double out[4]) {
    if (value == nullptr) return false;
    if (value->kind == JValue::kArray && value->items.size() >= 4) {
        for (int i = 0; i < 4; i++) {
            if (value->items[static_cast<size_t>(i)].kind != JValue::kNumber) return false;
            out[i] = value->items[static_cast<size_t>(i)].number;
        }
        return true;
    }
    if (value->kind == JValue::kString) {
        std::string normalized = value->text;
        for (char& ch : normalized) {
            if (ch == ',' || ch == '<' || ch == '>' || ch == '|') ch = ' ';
        }
        return std::sscanf(normalized.c_str(), "%lf %lf %lf %lf", &out[0], &out[1], &out[2],
                           &out[3]) == 4;
    }
    return false;
}

/// dots.ocr 的 11 类 → PP-DocLayout 的标签名（RegionType / Markdown 规则继续复用）。
std::string DotsLabel(const std::string& category) {
    if (category == "Title") return "doc_title";
    if (category == "Section-header") return "paragraph_title";
    if (category == "Table") return "table";
    if (category == "Formula") return "display_formula";
    if (category == "Picture") return "image";
    if (category == "Caption") return "figure_title";
    if (category == "Footnote") return "footnote";
    if (category == "Page-header") return "header";
    if (category == "Page-footer") return "footer";
    return "text";
}

/// surya 的标签集（比 dots 多 Code/Form/TOC 等）→ 同一套标签名。
std::string SuryaLabel(const std::string& label) {
    const std::string lower = LowerAscii(label);
    if (lower == "page-header") return "header";
    if (lower == "page-footer") return "footer";
    if (lower == "section-header" || lower == "title") return "paragraph_title";
    if (lower == "table") return "table";
    if (lower == "equation-block" || lower == "chemical-block") return "display_formula";
    if (lower == "image" || lower == "figure" || lower == "diagram") return "image";
    if (lower == "caption") return "figure_title";
    if (lower == "footnote") return "footnote";
    return "text";
}

std::string AttrValue(const std::string& tag, const char* name) {
    for (const char quote : {'"', '\''}) {
        const std::string key = std::string(name) + "=" + quote;
        size_t at = LowerAscii(tag).find(LowerAscii(key));
        if (at == std::string::npos) continue;
        at += key.size();
        const size_t end = tag.find(quote, at);
        if (end == std::string::npos) continue;
        return tag.substr(at, end - at);
    }
    return std::string();
}

/// surya 整页输出：顶层 `<div data-label="…" data-bbox="x0 y0 x1 y1">内容</div>`，
/// bbox 是 0–1000 归一化坐标；scale_x/scale_y 是「1 个归一化单位 = 多少页面像素」。
std::vector<Block> ParseSuryaDivs(const std::string& text, float scale_x, float scale_y) {
    std::vector<Block> blocks;
    const std::string lower = LowerAscii(text);
    size_t cursor = 0;
    while (cursor < text.size()) {
        const size_t open = lower.find("<div", cursor);
        if (open == std::string::npos) break;
        const char next = open + 4 < lower.size() ? lower[open + 4] : '>';
        if (next != '>' && next != ' ' && next != '\t' && next != '\n' && next != '\r') {
            cursor = open + 4;
            continue;
        }
        const size_t tag_end = text.find('>', open);
        if (tag_end == std::string::npos) break;
        const std::string tag = text.substr(open, tag_end - open + 1);
        const std::string label = AttrValue(tag, "data-label");
        const std::string bbox = AttrValue(tag, "data-bbox");
        if (label.empty() || bbox.empty()) {
            // 纯容器 div：继续往里找块。
            cursor = tag_end + 1;
            continue;
        }

        // 匹配的 </div>：按嵌套深度计数，避免表格里的内层 div 提前截断。
        size_t scan = tag_end + 1;
        int depth = 1;
        size_t close_at = std::string::npos;
        while (scan < lower.size()) {
            const size_t nested = lower.find("<div", scan);
            const size_t close = lower.find("</div", scan);
            if (close == std::string::npos) break;
            if (nested != std::string::npos && nested < close) {
                depth++;
                scan = nested + 4;
                continue;
            }
            depth--;
            scan = close + 5;
            if (depth == 0) {
                close_at = close;
                break;
            }
        }
        const size_t content_end = close_at == std::string::npos ? text.size() : close_at;
        const std::string inner = text.substr(tag_end + 1, content_end - tag_end - 1);

        double values[4] = {0, 0, 0, 0};
        if (std::sscanf(bbox.c_str(), "%lf %lf %lf %lf", &values[0], &values[1], &values[2],
                        &values[3]) == 4) {
            Block block;
            block.label = SuryaLabel(label);
            block.box = Rect{static_cast<float>(values[0] * scale_x),
                             static_cast<float>(values[1] * scale_y),
                             static_cast<float>(values[2] * scale_x),
                             static_cast<float>(values[3] * scale_y)};
            block.text = CleanModelText(inner);
            block.recognized = true;
            block.score = 1.f;
            blocks.push_back(std::move(block));
        }
        cursor = close_at == std::string::npos ? text.size() : scan;
    }
    return blocks;
}

struct TokenSpan {
    std::string value;
    size_t begin{0};
    size_t end{0};
};

bool IsSuryaLabelToken(const std::string& value) {
    static const char* const kSuryaLabels[] = {
        "Caption", "Footnote", "Equation-Block", "List-Group", "Page-Header", "Page-Footer",
        "Image", "Section-Header", "Table", "Text", "Complex-Block", "Code-Block", "Form",
        "Table-Of-Contents", "Figure", "Chemical-Block", "Diagram", "Bibliography", "Blank-Page",
    };
    for (const char* label : kSuryaLabels) {
        if (value == label) return true;
    }
    return false;
}

bool IsNumberToken(const std::string& value) {
    if (value.empty()) return false;
    for (char ch : value) {
        if (ch < '0' || ch > '9') return false;
    }
    return true;
}

/// surya 2.5 的紧凑块头：`<|Text|><|120|><|87|><|881|><|255|>` + 内容。
std::vector<Block> ParseSuryaCompact(const std::string& text, float scale_x, float scale_y) {
    std::vector<TokenSpan> tokens;
    size_t at = 0;
    while ((at = text.find("<|", at)) != std::string::npos) {
        const size_t close = text.find("|>", at + 2);
        if (close == std::string::npos) break;
        TokenSpan span;
        span.value = text.substr(at + 2, close - at - 2);
        span.begin = at;
        span.end = close + 2;
        tokens.push_back(std::move(span));
        at = close + 2;
    }

    std::vector<Block> blocks;
    size_t content_begin = 0;
    std::string pending_label;
    double pending[4] = {0, 0, 0, 0};
    for (size_t i = 0; i < tokens.size(); i++) {
        if (!IsSuryaLabelToken(tokens[i].value)) continue;
        if (i + 4 >= tokens.size()) break;
        bool numeric = true;
        for (size_t k = 1; k <= 4; k++) {
            if (!IsNumberToken(tokens[i + k].value)) {
                numeric = false;
                break;
            }
        }
        if (!numeric) continue;

        if (!pending_label.empty()) {
            Block block;
            block.label = SuryaLabel(pending_label);
            block.box = Rect{static_cast<float>(pending[0] * scale_x),
                             static_cast<float>(pending[1] * scale_y),
                             static_cast<float>(pending[2] * scale_x),
                             static_cast<float>(pending[3] * scale_y)};
            block.text = CleanModelText(text.substr(content_begin, tokens[i].begin - content_begin));
            block.recognized = true;
            block.score = 1.f;
            blocks.push_back(std::move(block));
        }
        pending_label = tokens[i].value;
        for (int k = 0; k < 4; k++) {
            pending[k] = std::atof(tokens[i + 1 + static_cast<size_t>(k)].value.c_str());
        }
        content_begin = tokens[i + 4].end;
    }
    if (!pending_label.empty()) {
        Block block;
        block.label = SuryaLabel(pending_label);
        block.box = Rect{static_cast<float>(pending[0] * scale_x),
                         static_cast<float>(pending[1] * scale_y),
                         static_cast<float>(pending[2] * scale_x),
                         static_cast<float>(pending[3] * scale_y)};
        block.text = CleanModelText(text.substr(content_begin));
        block.recognized = true;
        block.score = 1.f;
        blocks.push_back(std::move(block));
    }
    return blocks;
}

}  // namespace

VlmFamily VlmFamilyFromCode(int code) {
    switch (code) {
        case 1: return VlmFamily::DotsOcr;
        case 2: return VlmFamily::SuryaOcr;
        case 3: return VlmFamily::Nuqta;
        default: return VlmFamily::PaddleOcrVl;
    }
}

const char* VlmFamilyCodeName(VlmFamily family) {
    switch (family) {
        case VlmFamily::DotsOcr: return "dots";
        case VlmFamily::SuryaOcr: return "surya";
        case VlmFamily::Nuqta: return "nuqta";
        case VlmFamily::PaddleOcrVl:
        default: return "paddle";
    }
}

std::string BuildVlmMessage(VlmFamily family, const std::string& marker,
                            const std::string& prompt) {
    switch (family) {
        case VlmFamily::DotsOcr:
            // GGUF 自带模板：<|user|>…<|endofuser|>，末尾补 <|assistant|>。
            return "<|user|>" + marker + prompt + "<|endofuser|>\n<|assistant|>";
        case VlmFamily::SuryaOcr:
        case VlmFamily::Nuqta:
            // qwen3.5 系 ChatML；nuqta 的模板已在 GGUF 内关闭 thinking。
            return "<|im_start|>user\n" + marker + prompt + "<|im_end|>\n<|im_start|>assistant\n";
        case VlmFamily::PaddleOcrVl:
        default:
            return "User: " + marker + prompt + "\nAssistant:\n";
    }
}

std::string PromptForBlock(VlmFamily family, const std::string& label) {
    switch (family) {
        case VlmFamily::DotsOcr:
            // dots_ocr/utils/prompts.py::prompt_ocr
            return "Extract the text content from this image.";
        case VlmFamily::SuryaOcr:
            // surya/inference/prompts.py::BLOCK_PROMPT
            return "OCR this block image to HTML.";
        case VlmFamily::Nuqta:
            // Nuqta 模型卡默认提示词（原文照抄，不做意译）
            return "Transcribe the Arabic text in this image exactly as written. "
                   "Include only the diacritics (tashkeel) that are visible in the image.";
        case VlmFamily::PaddleOcrVl:
        default:
            return PromptFor(label);
    }
}

std::string PromptForPage(VlmFamily family) {
    switch (family) {
        case VlmFamily::DotsOcr:
            // prompt_layout_all_en：整页一次输出 JSON（bbox + category + text）
            return R"(Please output the layout information from the PDF image, including each layout element's bbox, its category, and the corresponding text content within the bbox.

1. Bbox format: [x1, y1, x2, y2]

2. Layout Categories: The possible categories are ['Caption', 'Footnote', 'Formula', 'List-item', 'Page-footer', 'Page-header', 'Picture', 'Section-header', 'Table', 'Text', 'Title'].

3. Text Extraction & Formatting Rules:
    - Picture: For the 'Picture' category, the text field should be omitted.
    - Formula: Format its text as LaTeX.
    - Table: Format its text as HTML.
    - All Others (Text, Title, etc.): Format their text as Markdown.

4. Constraints:
    - The output text must be the original text from the image, with no translation.
    - All layout elements must be sorted according to human reading order.

5. Final Output: The entire output must be a single JSON object.
)";
        case VlmFamily::SuryaOcr:
            // HIGH_ACCURACY_BBOX_PROMPT：整页输出 div + data-label/data-bbox
            return "OCR this image to HTML. Each block is a div with data-label and data-bbox "
                   "(x0 y0 x1 y1, normalized 0-1000).";
        case VlmFamily::Nuqta:
            return PromptForBlock(VlmFamily::Nuqta, std::string());
        case VlmFamily::PaddleOcrVl:
        default:
            // PaddleOCR-VL 官方要求版面 + VLM 两阶段协同；整页模式不提供。
            return "OCR:";
    }
}

std::string CleanModelText(const std::string& text) {
    std::string out = text;

    // UTF-8 BOM
    if (out.size() >= 3 && static_cast<unsigned char>(out[0]) == 0xEF &&
        static_cast<unsigned char>(out[1]) == 0xBB && static_cast<unsigned char>(out[2]) == 0xBF) {
        out.erase(0, 3);
    }
    TrimInPlace(&out);

    // ```json / ```html 围栏
    if (StartsWith(out, 0, "```")) {
        const size_t newline = out.find('\n');
        if (newline != std::string::npos) {
            out = out.substr(newline + 1);
        } else {
            out.clear();
        }
        const size_t tail = out.rfind("```");
        if (tail != std::string::npos && out.find_first_not_of(" \t\r\n", tail + 3) == std::string::npos) {
            out.erase(tail);
        }
        TrimInPlace(&out);
    }

    // 空的 think 块（nuqta / qwen3.5 模板偶尔会带）
    struct ThinkPair {
        const char* open;
        const char* close;
    };
    static const ThinkPair kPairs[] = {
        {"<think>", "</think>"},
        {"<|think|>", "<|/think|>"},
        {"<thinking>", "</thinking>"},
    };
    for (const auto& pair : kPairs) {
        if (!StartsWith(out, 0, pair.open)) continue;
        const size_t close = out.find(pair.close);
        if (close == std::string::npos) break;
        const size_t open_length = std::strlen(pair.open);
        const std::string inner = out.substr(open_length, close - open_length);
        if (inner.find_first_not_of(" \t\r\n") == std::string::npos) {
            out.erase(0, close + std::strlen(pair.close));
            TrimInPlace(&out);
        }
        break;
    }

    // 末尾残留的特殊 token（<|endofassistant|> / <|im_end|> / <|endoftext|> …）
    while (true) {
        const size_t end = out.find_last_not_of(" \t\r\n");
        if (end == std::string::npos) {
            out.clear();
            return out;
        }
        out.erase(end + 1);
        if (out.size() < 4 || out.compare(out.size() - 2, 2, "|>") != 0) break;
        const size_t open = out.rfind("<|");
        if (open == std::string::npos) break;
        const std::string inner = out.substr(open + 2, out.size() - open - 4);
        if (inner.find('<') != std::string::npos || inner.find('>') != std::string::npos ||
            inner.find('|') != std::string::npos) {
            break;
        }
        out.erase(open);
    }
    return out;
}

std::vector<Block> ParsePageBlocks(VlmFamily family, const std::string& text, int input_width,
                                   int input_height, int page_width, int page_height,
                                   bool* fallback) {
    if (fallback != nullptr) *fallback = false;
    const float sx = input_width > 0 ? static_cast<float>(page_width) / input_width : 1.f;
    const float sy = input_height > 0 ? static_cast<float>(page_height) / input_height : 1.f;
    std::vector<Block> blocks;

    if (family == VlmFamily::DotsOcr) {
        const size_t start = text.find('[');
        if (start != std::string::npos) {
            // 注意：JsonReader 持有的是 const 引用，这里必须先落到具名变量上，
            // 不能直接传 text.substr(...) 的临时对象（悬垂引用会读到已释放内存）。
            const std::string json = text.substr(start);
            JsonReader reader(json);
            JValue root;
            if (reader.Read(&root) && root.kind == JValue::kArray) {
                for (const JValue& item : root.items) {
                    if (item.kind != JValue::kObject) continue;
                    double bbox[4] = {0, 0, 0, 0};
                    if (!ReadBBox(item.Find("bbox"), bbox)) continue;
                    std::string category = "Text";
                    if (const JValue* value = item.Find("category")) {
                        if (value->kind == JValue::kString) category = value->text;
                    }
                    std::string body;
                    if (const JValue* value = item.Find("text")) {
                        if (value->kind == JValue::kString) body = value->text;
                    }
                    Block block;
                    block.label = DotsLabel(category);
                    block.box = Rect{static_cast<float>(bbox[0] * sx), static_cast<float>(bbox[1] * sy),
                                     static_cast<float>(bbox[2] * sx), static_cast<float>(bbox[3] * sy)};
                    block.text = CleanModelText(body);
                    block.recognized = true;
                    block.score = 1.f;
                    blocks.push_back(std::move(block));
                }
            }
        }
    } else if (family == VlmFamily::SuryaOcr) {
        // surya 的 bbox 是 0–1000 归一化：一个单位 = 页面尺寸 / 1000。
        const float unit_x = static_cast<float>(page_width) / 1000.f;
        const float unit_y = static_cast<float>(page_height) / 1000.f;
        blocks = ParseSuryaDivs(text, unit_x, unit_y);
        if (blocks.empty()) blocks = ParseSuryaCompact(text, unit_x, unit_y);
    }

    if (blocks.empty()) {
        // 没有坐标（nuqta）或解析失败：整页一个 text 块，正文不丢。
        // 用出参标记，不写进 block.error —— 否则端上会把「识别成功但无坐标」显示成报错。
        if (fallback != nullptr) *fallback = true;
        Block block;
        block.label = "text";
        block.box = Rect{0.f, 0.f, static_cast<float>(page_width), static_cast<float>(page_height)};
        block.text = CleanModelText(text);
        block.recognized = !block.text.empty();
        block.score = 1.f;
        blocks.push_back(std::move(block));
    }

    for (size_t i = 0; i < blocks.size(); i++) {
        blocks[i].order = static_cast<int>(i);
    }
    return blocks;
}

}  // namespace vlcore
