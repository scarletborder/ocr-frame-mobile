import SwiftUI
import UIKit

/// 项目导出：只导出 Markdown（原文 / 译文 / 双语）。
/// 插图资源不随包导出，但核心生成的 `![](...)` 语法原样保留，等待后续实现资源打包。
struct ProjectExportView: View {
    @EnvironmentObject private var library: ProjectLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var shareItem: ShareURLItem?

    let projectID: UUID
    @State private var mode: PageTextMode = .original

    private var project: LocalProject? { library.project(projectID) }

    var body: some View {
        NavigationStack {
            Group {
                if let project {
                    List {
                        Section {
                            Picker("模式", selection: $mode) {
                                ForEach(PageTextMode.allCases) { Text($0.title).tag($0) }
                            }
                            .pickerStyle(.segmented)
                        }
                        ForEach(project.pages) { page in
                            Section("第 \(page.pageIndex) 页") {
                                Text(markdown(for: page))
                                    .font(.system(size: 15))
                                    .textSelection(.enabled)
                            }
                        }
                    }
                } else {
                    ContentUnavailableView("项目已移除", systemImage: "folder.badge.questionmark")
                }
            }
            .navigationTitle("导出")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("导出") {
                        guard let url = try? exportMarkdown() else { return }
                        share(url)
                    }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .sheet(item: $shareItem) { item in
            ExportShareSheet(items: [item.url])
        }
    }

    private func markdown(for page: LocalProjectPage) -> String {
        guard let project, page.status == .done,
              let result = try? library.assets(projectID: project.id, pageID: page.id).resultMetadata() else {
            return "（尚未识别）"
        }
        let translation = try? library.assets(projectID: project.id, pageID: page.id).translation()
        guard mode != .original, let translation, translation.hasAnyText else { return result.markdown }
        var lines: [String] = []
        for (index, block) in result.blocks.enumerated() where block.recognized && !block.text.isEmpty {
            guard let translated = translation.segment(at: index) else { continue }
            if mode == .bilingual { lines.append(block.text) }
            lines.append(translated)
            lines.append("")
        }
        return lines.isEmpty ? result.markdown : lines.joined(separator: "\n")
    }

    private func exportText(_ project: LocalProject) -> String {
        var text = "# \(project.name)\n\n"
        for page in project.pages {
            text += "## 第 \(page.pageIndex) 页\n\n\(markdown(for: page))\n\n"
        }
        return text
    }

    private func exportMarkdown() throws -> URL? {
        guard let project else { return nil }
        return try ProjectExportFile.temporaryFile(name: "VLOCR-\(project.name)", text: exportText(project))
    }

    private func share(_ url: URL) {
        shareItem = ShareURLItem(url: url)
    }
}

/// `sheet(item:)` 要求 `Item: Identifiable`，而 `URL` 本身不符合；包一层提供稳定 id。
private struct ShareURLItem: Identifiable {
    let url: URL
    var id: URL { url }
}

private struct ExportShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
