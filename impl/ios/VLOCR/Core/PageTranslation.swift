//
//  PageTranslation.swift
//  单页译文 + 「原文 / 翻译 / 双语」三种呈现方式。
//
//  译文按**版面块**逐块保存（`segments` 与 `PageOutput.blocks` 一一对应，空串表示该块不翻译：
//  插图、公式、表格的 OTSL 原文都不适合逐块译）。这样做的好处：
//    · 「版面块」tab 能逐块对照；
//    · 「Markdown」tab 的翻译 / 双语由共享核心产出的原文 Markdown 就地替换得到，
//      段落顺序、标题层级、插图占位都保持核心那一份，不在端上另造一份排版规则。
//

import Foundation
import SwiftUI

struct PageTranslation: Codable, Sendable {

    /// 目标语言 code（`TranslationLanguage.code`）。
    let target: String
    /// 目标语言中文名，展示用（语言表调整后历史译文仍可读）。
    let targetName: String
    /// 生成译文的模型文件名。
    let model: String
    /// 与 `PageOutput.blocks` 对齐的逐块译文；空串 = 未翻译。
    let segments: [String]
    /// 累计生成耗时（秒），用于日志与速度观察。
    let seconds: Double
    let createdAt: Date

    func segment(at index: Int) -> String? {
        guard segments.indices.contains(index) else { return nil }
        let text = segments[index].trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    var hasAnyText: Bool {
        segments.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}

/// 结果页 Markdown 的三种呈现方式。
enum PageTextMode: String, CaseIterable, Identifiable, Sendable {
    case original
    case translated
    case bilingual

    var id: String { rawValue }

    var title: String {
        switch self {
        case .original: return "原文"
        case .translated: return "翻译"
        case .bilingual: return "双语"
        }
    }
}

/// 把逐块译文贴回共享核心产出的 Markdown。
///
/// 只做「按顺序查找第 k 个块的文本并就地替换 / 追加」，不重新排版：
/// 核心怎么把块拼成 Markdown（`RenderMarkdown`）是唯一真相，端上只负责换字。
enum PageMarkdownComposer {

    /// 与核心 `IsMarkdownIgnored` 同源：这些标签本来就不进 Markdown。
    private static let ignoredLabels: Set<String> = [
        "number", "footnote", "header", "header_image", "footer", "footer_image", "aside_text",
    ]

    static func compose(markdown: String,
                        blocks: [RecognizedBlock],
                        translation: PageTranslation?,
                        mode: PageTextMode) -> AttributedString {
        guard mode != .original, let translation else { return AttributedString(markdown) }

        var result = AttributedString()
        var cursor = markdown.startIndex

        for (index, block) in blocks.enumerated() {
            guard let needle = needle(for: block) else { continue }
            let needleText = needle.prefix + needle.body
            guard let range = markdown.range(of: needleText, range: cursor..<markdown.endIndex) else { continue }

            result += AttributedString(String(markdown[cursor..<range.lowerBound]))
            if mode == .translated {
                // 标题前缀（`# ` / `## `）必须保留，否则译完的标题会降级成普通段落。
                if let segment = translation.segment(at: index) {
                    result += AttributedString(needle.prefix + segment)
                } else {
                    result += AttributedString(String(markdown[range]))
                }
            } else {
                result += AttributedString(String(markdown[range]))
                if let segment = translation.segment(at: index) {
                    var translated = AttributedString("\n\n" + segment)
                    translated.foregroundColor = .blue
                    result += translated
                }
            }
            cursor = range.upperBound
        }

        result += AttributedString(String(markdown[cursor...]))
        return result
    }

    /// 该块在 Markdown 里出现的形式；nil 表示这块不进 Markdown（插图 / 被忽略的标签 / 空文本）。
    ///
    /// `prefix` 是核心 `RenderMarkdown` 加的标题标记，译文替换时要原样带回去。
    private static func needle(for block: RecognizedBlock) -> (prefix: String, body: String)? {
        guard block.recognized, !ignoredLabels.contains(block.label) else { return nil }
        let text = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        switch block.label {
        case "doc_title":
            return ("# ", singleLine(text))
        case "paragraph_title":
            return ("## ", singleLine(text))
        default:
            return ("", text)
        }
    }

    /// 与核心 `SingleLine` 同源：标题里的换行折成空格。
    private static func singleLine(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: " ")
    }
}
