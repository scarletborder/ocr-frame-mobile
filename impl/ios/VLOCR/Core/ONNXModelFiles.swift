import Foundation

enum ONNXModelFiles {
    static let modelsDirectory = URL.documentsDirectory.appending(path: "Models", directoryHint: .isDirectory)

    static func companionNames(for model: URL) -> [String] {
        guard model.pathExtension.lowercased() == "onnx" else { return [] }
        return [model.lastPathComponent + ".data", model.deletingPathExtension().lastPathComponent + ".data"]
    }

    static func prepareForLoading(_ model: URL) throws -> String {
        try installCompanions(for: model, beside: model)
        return model.path
    }

    static func installCompanions(for source: URL, beside destination: URL, selected: [URL] = []) throws {
        let manager = FileManager.default
        for name in companionNames(for: source) {
            let target = destination.deletingLastPathComponent().appendingPathComponent(name)
            let candidates = [source.deletingLastPathComponent().appendingPathComponent(name)]
                + selected.filter { $0.lastPathComponent == name }
                + [modelsDirectory.appendingPathComponent(name), URL.documentsDirectory.appendingPathComponent(name)]

            for candidate in candidates {
                if candidate.standardizedFileURL == target.standardizedFileURL {
                    if manager.isReadableFile(atPath: target.path) { break }
                    continue
                }
                let scoped = candidate.startAccessingSecurityScopedResource()
                defer { if scoped { candidate.stopAccessingSecurityScopedResource() } }
                guard manager.isReadableFile(atPath: candidate.path) else { continue }
                try install(candidate, at: target)
                break
            }
        }
    }

    static func install(_ source: URL, at destination: URL) throws {
        guard source.standardizedFileURL != destination.standardizedFileURL else { return }
        let manager = FileManager.default
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: temporary) }
        try manager.copyItem(at: source, to: temporary)
        if manager.fileExists(atPath: destination.path) {
            _ = try manager.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try manager.moveItem(at: temporary, to: destination)
        }
    }
}
