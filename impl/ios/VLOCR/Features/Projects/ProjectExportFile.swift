import Foundation

/// Markdown 导出文本：只保留原文/译文/双语文字与 `![](...)` 语法，不打包插图资源。
enum ProjectExportFile {
    static func markdown(project: LocalProject,
                         pages: [(page: LocalProjectPage, markdown: String)],
                         mode: PageTextMode) -> String {
        var text = "# \(project.name)\n\n"
        for item in pages {
            text += "## 第 \(item.page.pageIndex) 页\n\n\(item.markdown)\n\n"
        }
        return text
    }

    static func temporaryFile(name: String, text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString).md")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
