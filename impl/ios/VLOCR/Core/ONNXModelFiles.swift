import Foundation

enum ONNXModelFiles {
    static let modelsDirectory = URL.documentsDirectory.appending(path: "Models", directoryHint: .isDirectory)

    /// 官方 PaddleX 导出的 ONNX 可能没有扩展名（如 `PaddlePP-DocLayoutV4_onnx`）。
    /// 落地时统一补成 `.onnx`，保证后续槽位识别、体检与外部权重查找都走同一套命名。
    static func canonicalName(for source: URL) -> String {
        if source.pathExtension.isEmpty, looksLikeOnnx(source) {
            return source.lastPathComponent + ".onnx"
        }
        return source.lastPathComponent
    }

    static func companionNames(for model: URL) -> [String] {
        let name = canonicalName(for: model)
        guard name.lowercased().hasSuffix(".onnx") else { return [] }
        let stem = (name as NSString).deletingPathExtension
        return [name + ".data", stem + ".data"]
    }

    /// 所有 VL 方案共用的版面模型：文件名含 layout 且带 V4 标记即视为 V4。
    static func isDocLayoutV4(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.contains("layout")
            && (lower.contains("v4") || lower.contains("doclayoutv4") || lower.contains("layoutv4"))
    }

    /// 旧版 V3 仅用于兼容迁移：库中已有 V4 时优先升级。
    static func isDocLayoutV3(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.contains("layout")
            && (lower.contains("v3") || lower.contains("doclayoutv3") || lower.contains("layoutv3"))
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
            // 用户明确勾选的伴生权重优先于自动探测到的同目录 / 库内旧文件，
            // 避免同名旧模型的 .data 覆盖新模型自己的外部权重。
            let candidates = selected.filter { $0.lastPathComponent == name }
                + [source.deletingLastPathComponent().appendingPathComponent(name)]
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

        if isDirectory(at: source) {
            // `.mlpackage` 是**目录**：目录的 st_size 只是元数据大小，跨卷 / 跨文件系统没有可比性，
            // 所以按「模型包里有没有 Manifest.json」判断完整性。
            let manifest = temporary.appendingPathComponent("Manifest.json")
            guard manager.fileExists(atPath: manifest.path) else {
                throw VLError("\(source.lastPathComponent) 不是完整的 Core ML 模型包（缺少 Manifest.json），请重新选择或重新导出。")
            }
        } else {
            // 传输中断、或文件还在 iCloud 下载时，`copyItem` 会**成功但只落半截**（甚至 0 字节）。
            // 这种文件进槽位后，ORT 只会回一句「Protobuf parsing failed」，用户完全无从下手，
            // 所以在这里按字节数兜住，宁可当场拒绝，也不要留下一个坏槽位。
            let sourceSize = fileSize(at: source)
            let copiedSize = fileSize(at: temporary)
            if let copiedSize, copiedSize == 0 {
                throw VLError("\(source.lastPathComponent) 复制到设备后是 0 字节，文件可能还在云端下载或传输被中断，请重新选择。")
            }
            if let sourceSize, let copiedSize, sourceSize != copiedSize {
                throw VLError("\(source.lastPathComponent) 复制不完整：设备上 \(sizeText(copiedSize))，源文件 \(sizeText(sourceSize))，请重新选择。")
            }
        }

        if manager.fileExists(atPath: destination.path) {
            _ = try manager.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try manager.moveItem(at: temporary, to: destination)
        }
    }

    // MARK: - 文件体检

    static func isDirectory(at url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return false }
        return isDirectory.boolValue
    }

    static func fileSize(at url: URL) -> Int? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return (attributes[.size] as? NSNumber)?.intValue
    }

    /// PaddleX 官方静态图导出（如 `PaddlePP-DocLayoutV4_onnx`）常常**没有扩展名**，
    /// 但内容就是标准 ONNX ModelProto（首字节 0x08 = ir_version 字段）。
    /// 自动收纳时按文件头认出它，落地统一补 `.onnx`，否则扩展名驱动的槽位归位 / 文件体检
    /// 都会跳过它，用户从 iTunes 拖进来的版面模型就「明明在 Documents 里却选不上」。
    static func looksLikeOnnx(_ url: URL) -> Bool {
        guard url.pathExtension.isEmpty,
              !isDirectory(at: url),
              url.lastPathComponent.lowercased().contains("onnx"),
              let size = fileSize(at: url), size >= 1024,
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 2), head.count == 2 else { return false }
        return [UInt8](head)[0] == 0x08
    }

    static func sizeText(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) 字节" }
        return String(format: "%.1f MB", Double(bytes) / (1024 * 1024))
    }

    /// 文件体检：返回 nil 表示看起来正常，否则返回**可行动**的中文原因（带实际大小）。
    ///
    /// ORT 只会说「Protobuf parsing failed」，既不说是哪个文件、也不说多大 —— 端上先自己查，
    /// 才能把「导出错了格式」「传输不完整」「字符表没配套」这几种情况分开说清楚。
    static func validate(_ url: URL) -> String? {
        let name = url.lastPathComponent
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            return "\(name) 不在 Models 目录里或没有读取权限，请在「模型文件」里重新选择。"
        }
        guard let size = fileSize(at: url), size > 0 else {
            return "\(name) 是空文件（0 字节），文件可能还在云端下载或传输被中断，请重新选择。"
        }

        var head: [UInt8] = []
        if let handle = try? FileHandle(forReadingFrom: url) {
            if let data = try? handle.read(upToCount: 4) { head = [UInt8](data) }
            try? handle.close()
        }

        var ext = url.pathExtension.lowercased()
        if ext.isEmpty, looksLikeOnnx(url) { ext = "onnx" }
        switch ext {
        case "onnx":
            // ONNX ModelProto 的第一个字段是 ir_version（varint），首字节固定 0x08。
            if size < 1024 || head.count < 2 || head[0] != 0x08 {
                return "\(name)（\(sizeText(size))）不是有效的 ONNX 模型：可能导出的是 .pdmodel / .pdiparams 却改了扩展名，或文件传输不完整。"
            }
        case "gguf":
            if head.count < 4 || head != Array("GGUF".utf8) {
                return "\(name)（\(sizeText(size))）不是有效的 GGUF 权重（文件头不是 GGUF）。"
            }
        case "txt":
            if size < 16 {
                return "\(name)（\(sizeText(size))）字符表太小，请确认导出的是完整字典。"
            }
        case "mlpackage":
            // Core ML 模型包是目录，只能按结构判断：Manifest.json + Data/ 缺一不可。
            guard isDirectory(at: url) else {
                return "\(name) 不是 Core ML 模型包（.mlpackage 应该是文件夹），请用 tools/export_moire_mlpackage.py 重新导出。"
            }
            guard FileManager.default.fileExists(atPath: url.appendingPathComponent("Manifest.json").path) else {
                return "\(name) 缺少 Manifest.json，可能复制不完整，请重新导入。"
            }
        default:
            break
        }
        return nil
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
