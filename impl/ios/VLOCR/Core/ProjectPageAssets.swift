import UIKit

struct ProjectPageAssets: Sendable {
    let folder: URL

    var originalURL: URL { folder.appending(path: "original.png") }
    var thumbnailURL: URL { folder.appending(path: "thumb.jpg") }

    func original() throws -> UIImage {
        try image(at: originalURL)
    }

    func result() throws -> PageOutput {
        let result = try JSONDecoder().decode(ResultMetadata.self, from: Data(contentsOf: resultURL))
        return PageOutput(image: try image(at: displayURL), originalImage: try original(),
                          markdown: result.markdown, blocks: result.blocks,
                          seconds: result.seconds, geometryNote: result.geometryNote)
    }

    func saveResult(_ output: PageOutput) throws {
        guard let image = output.image.pngData() else { throw CocoaError(.fileWriteUnknown) }
        let metadata = ResultMetadata(markdown: output.markdown, blocks: output.blocks,
                                      seconds: output.seconds, geometryNote: output.geometryNote)
        try image.write(to: displayURL, options: .atomic)
        try JSONEncoder().encode(metadata).write(to: resultURL, options: .atomic)
    }

    private var displayURL: URL { folder.appending(path: "preview.png") }
    private var resultURL: URL { folder.appending(path: "result.json") }

    private func image(at url: URL) throws -> UIImage {
        guard let image = UIImage(contentsOfFile: url.path) else { throw CocoaError(.fileReadCorruptFile) }
        return image
    }

    private struct ResultMetadata: Codable {
        let markdown: String
        let blocks: [RecognizedBlock]
        let seconds: TimeInterval
        let geometryNote: String
    }
}
