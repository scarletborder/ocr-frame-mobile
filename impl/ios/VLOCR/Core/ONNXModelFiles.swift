import Foundation

enum ONNXModelFiles {
    static let modelsDirectory = URL.documentsDirectory.appending(path: "Models", directoryHint: .isDirectory)

    static func companionNames(for model: URL) -> [String] {
        guard model.pathExtension.lowercased() == "onnx" else { return [] }
        return [model.lastPathComponent + ".data", model.deletingPathExtension().lastPathComponent + ".data"]
    }

    /// Models/ 下是否已有指定名字的外部权重。
    static func isCompanionAvailable(_ name: String) -> Bool {
        FileManager.default.isReadableFile(atPath: modelsDirectory.appendingPathComponent(name).path)
    }

    static func prepareForLoading(_ model: URL) throws -> String {
        try installCompanions(for: model, beside: model)
        return model.path
    }

    /// names 由 ONNXExternalDataProbe 从模型里读出；为 nil 时回退到按文件名猜测。
    static func installCompanions(for source: URL, beside destination: URL, selected: [URL] = [], names: [String]? = nil) throws {
        let manager = FileManager.default
        for name in names ?? companionNames(for: source) {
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

/// 从 .onnx 的 protobuf 字节里读出它引用的外部权重文件名。
/// 权重走 external data 时，TensorProto.external_data 中会有
/// StringStringEntryProto { key: "location", value: "xxx.onnx.data" }，
/// 这段键值以明文出现在二进制里，所以不需要引入 protobuf 依赖。
enum ONNXExternalDataProbe {
    static func referencedDataFiles(in url: URL) -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 8 * 1024 * 1024) else { return [] }
        let bytes = [UInt8](data)
        // field 1 (key, wire 2) = 0x0A，"location" 长度为 8，field 2 (value, wire 2) = 0x12
        let pattern: [UInt8] = [0x0A, 0x08] + Array("location".utf8) + [0x12]
        var names: [String] = []
        var i = 0
        while i + pattern.count <= bytes.count {
            guard bytes[i..<(i + pattern.count)].elementsEqual(pattern) else {
                i += 1
                continue
            }
            var j = i + pattern.count
            var length = 0
            var shift = 0
            while j < bytes.count, shift < 63 {
                let byte = bytes[j]
                j += 1
                length |= Int(byte & 0x7F) << shift
                if byte & 0x80 == 0 { break }
                shift += 7
            }
            guard length > 0, j + length <= bytes.count else {
                i += 1
                continue
            }
            let name = String(decoding: bytes[j..<(j + length)], as: UTF8.self)
            if name.hasSuffix(".data") { names.append(name) }
            i = j + length
        }
        return Array(Set(names))
    }
}
