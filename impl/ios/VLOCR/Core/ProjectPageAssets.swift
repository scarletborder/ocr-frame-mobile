import UIKit

struct ProjectPageAssets: Sendable {
    let folder: URL

    var originalURL: URL { folder.appending(path: "original.png") }
    var thumbnailURL: URL { folder.appending(path: "thumb.jpg") }

    func original() throws -> UIImage {
        try image(at: originalURL)
    }

    /// 只读识别结果元数据（Markdown + 版面块），不加载图片：翻译队列按块取文本时用。
    func resultMetadata() throws -> PageResult {
        try JSONDecoder().decode(PageResult.self, from: Data(contentsOf: resultURL))
    }

    /// 读识别结果：只解「归一化页面」这一张全尺寸图；原图留给 `loadOriginal` 按需读盘
    /// （一次解两张全尺寸图在 48MP 照片上就是 ~380 MB，容易撞 jetsam）。
    func result() throws -> PageOutput {
        let result = try resultMetadata()
        let display = try image(at: displayURL)
        let originalPath = originalURL.path
        return PageOutput(image: display,
                          loadOriginal: { UIImage(contentsOfFile: originalPath) },
                          markdown: result.markdown, blocks: result.blocks,
                          seconds: result.seconds, geometryNote: result.geometryNote)
    }

    func saveResult(_ output: PageOutput) throws {
        guard let image = output.image.pngData() else { throw CocoaError(.fileWriteUnknown) }
        let metadata = PageResult(markdown: output.markdown, blocks: output.blocks,
                                  seconds: output.seconds, geometryNote: output.geometryNote)
        try image.write(to: displayURL, options: .atomic)
        try JSONEncoder().encode(metadata).write(to: resultURL, options: .atomic)
    }

    // MARK: - 译文

    /// 译文单独一个文件：重跑识别不会顺手抹掉已有译文，换目标语言也只是覆盖它。
    var translationURL: URL { folder.appending(path: "translation.json") }

    func translation() throws -> PageTranslation? {
        guard FileManager.default.fileExists(atPath: translationURL.path) else { return nil }
        return try JSONDecoder().decode(PageTranslation.self, from: Data(contentsOf: translationURL))
    }

    func saveTranslation(_ translation: PageTranslation) throws {
        try JSONEncoder().encode(translation).write(to: translationURL, options: .atomic)
    }

    func removeTranslation() {
        try? FileManager.default.removeItem(at: translationURL)
    }

    private var displayURL: URL { folder.appending(path: "preview.png") }
    private var resultURL: URL { folder.appending(path: "result.json") }

    private func image(at url: URL) throws -> UIImage {
        guard let image = UIImage(contentsOfFile: url.path) else { throw CocoaError(.fileReadCorruptFile) }
        return image
    }
}

/// `result.json` 的结构（识别产物，不含译文）。
struct PageResult: Codable, Sendable {
    let markdown: String
    let blocks: [RecognizedBlock]
    let seconds: TimeInterval
    let geometryNote: String
}
