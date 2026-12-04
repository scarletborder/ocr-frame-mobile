//
//  PageDetailView.swift
//  单页结果：Markdown / 版面块 / 图像 三个 tab。不做编辑与保存。
//
//  · Markdown 只放文本，不再嵌图（图在「图像」tab 里单独看）；
//    右下角的工具按钮切换「原文 / 翻译 / 双语」，双语时译文用蓝色区分；
//  · 版面块展示标签、阅读顺序、识别状态与失败原因，有译文时逐块对照；
//  · 图像 = 几何归一化之后的页面（与块框同坐标系），可切换查看无标记的原图
//

import SwiftUI

struct PageDetailView: View {

    let output: PageOutput
    /// 本页译文；nil 表示还没翻译，「翻译 / 双语」不可选。
    let translation: PageTranslation?

    @State private var tab = 0
    @State private var focusedID: UUID?
    @State private var showOriginal = false
    @State private var mode: PageTextMode = .original

    /// 没有译文时无论上次选了什么，都退回原文。
    ///
    /// 用 `hasAnyText` 而不是「文件存在」：整页只有表格/插图时译文是空的，
    /// 放开「翻译 / 双语」只会让用户看到与原文一模一样的内容。
    private var effectiveMode: PageTextMode {
        hasTranslation ? mode : .original
    }

    private var hasTranslation: Bool { translation?.hasAnyText == true }

    var body: some View {
        VStack(spacing: 0) {
            Picker("展示方式", selection: $tab) {
                Text("Markdown").tag(0)
                Text("版面块 \(output.blocks.count)").tag(1)
                Text("图像").tag(2)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            switch tab {
            case 0:
                markdownView
            case 1:
                blockList
            default:
                PageImageView(output: output, showOriginal: showOriginal) { block in
                    focusedID = block.id
                    tab = 1
                }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if tab == 0 { modeMenu.padding(16) }
        }
        .navigationTitle("识别结果")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: tab) { _, newValue in
            // 离开「图像」tab 时回到归一化页面，避免下次进来还是无标记原图。
            if newValue != 2 { showOriginal = false }
        }
        .toolbar {
            if tab == 2 {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        withAnimation(.snappy) { showOriginal.toggle() }
                    } label: {
                        if showOriginal {
                            Image(systemName: "chevron.backward")
                        } else {
                            Text("查看原图").font(.footnote)
                        }
                    }
                    .accessibilityLabel(showOriginal ? "返回图像" : "查看原图")
                }
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    Text(String(format: "%.1fs", output.seconds))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Markdown

    private var markdownView: some View {
        ScrollView {
            Group {
                if output.markdown.isEmpty {
                    Text("（未识别出文本）")
                } else {
                    Text(composedMarkdown)
                }
            }
            // 阿拉伯文 / 波斯文 / 普什图文按逻辑顺序渲染，字号 ≥17、行距放宽，
            // 不加 letter-spacing（AGENTS §6.2）。
            .font(.system(size: 17))
            .lineSpacing(7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            .padding(16)
            // 给右下角的工具按钮留出位置，不遮最后一段。
            .padding(.bottom, 48)
        }
    }

    private var composedMarkdown: AttributedString {
        PageMarkdownComposer.compose(markdown: output.markdown,
                                     blocks: output.blocks,
                                     translation: translation,
                                     mode: effectiveMode)
    }

    private var modeMenu: some View {
        Menu {
            ForEach(PageTextMode.allCases) { option in
                Button {
                    mode = option
                } label: {
                    if effectiveMode == option {
                        Label(option.title, systemImage: "checkmark")
                    } else {
                        Text(option.title)
                    }
                }
                .disabled(option != .original && !hasTranslation)
            }
            if !hasTranslation {
                Divider()
                Text("此页还没有译文")
            } else if let translation {
                Divider()
                Text("译文：\(translation.targetName)")
            }
        } label: {
            Image(systemName: effectiveMode == .original ? "text.bubble" : "text.bubble.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 44, height: 44)
                .background(.regularMaterial, in: Circle())
                .overlay(Circle().strokeBorder(.quaternary, lineWidth: 0.5))
                .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        }
        .accessibilityLabel("文本显示方式")
        .accessibilityValue(effectiveMode.title)
    }

    // MARK: - 版面块

    private var blockList: some View {
        ScrollViewReader { proxy in
            List(Array(output.blocks.enumerated()), id: \.element.id) { pair in
                blockRow(pair.element, index: pair.offset)
                    .id(pair.element.id)
                    .listRowBackground(pair.element.id == focusedID ? Color.accentColor.opacity(0.10) : Color.clear)
            }
            .listStyle(.plain)
            .task(id: focusedID) {
                guard let id = focusedID else { return }
                try? await Task.sleep(for: .milliseconds(60))
                withAnimation { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    private func blockRow(_ block: RecognizedBlock, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(block.label)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.12), in: Capsule())
                Text(block.order > 0 ? "#\(block.order)" : "不排序")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(block.recognized ? "已识别" : (block.isImageLike ? "插图" : "未识别"))
                    .font(.caption2)
                    .foregroundStyle(block.recognized || block.isImageLike ? .secondary : Color.orange)
            }
            Text(block.text.isEmpty ? "—" : block.text)
                .font(.system(size: 16))
                .lineSpacing(4)
                .lineLimit(8)
                .textSelection(.enabled)
            if let translated = translation?.segment(at: index) {
                Text(translated)
                    .font(.system(size: 16))
                    .lineSpacing(4)
                    .lineLimit(8)
                    .foregroundStyle(.blue)
                    .textSelection(.enabled)
            }
            // 未识别时必须给出原因，否则只能看到「未识别」而无从下手
            if !block.recognized, !block.error.isEmpty {
                Text(block.error)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 4)
    }
}
