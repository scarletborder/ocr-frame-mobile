//
//  ShareInbox.swift
//  接收分享扩展（VLOCRShare）写入 App Group 容器的待导入内容。
//
//  分享扩展只负责把文件与元数据写进共享容器并打开 `vlocr://share?id=…`；
//  主 App 在这里读取、清理并交给统一的导入流程。
//  App Group 不可用时（如 Sideloadly 免费签名），扩展改用剪贴板交接，这里同样读取。
//

import Foundation
import UIKit

struct SharedPayload {
    enum Kind: String, Codable {
        case image
        case pdf
    }

    let id: String
    let kind: Kind
    let sourceApp: String
    let originalName: String?
    let files: [String]
    let createdAt: Date
    let directory: URL

    func loadImages() throws -> [UIImage] {
        var images: [UIImage] = []
        for name in files {
            let url = directory.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let image = UIImage(data: data) else { continue }
            images.append(image)
        }
        return images
    }

    func loadPDFData() throws -> Data {
        guard let name = files.first else { throw VLError("分享的 PDF 为空。") }
        let url = directory.appendingPathComponent(name)
        return try Data(contentsOf: url)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
    }

    fileprivate struct Manifest: Codable {
        let id: String
        let kind: Kind
        let sourceApp: String
        let originalName: String?
        let files: [String]
        let createdAt: Date

        enum CodingKeys: String, CodingKey {
            case id, kind, files
            case sourceApp = "source_app"
            case originalName = "original_name"
            case createdAt = "created_at"
        }
    }
}

enum ShareInbox {
    enum Transport: String {
        case appGroup
        case pasteboard
    }

    static let appGroupID = "group.ai.ocrframe.vlocr"
    static let folderName = "ShareInbox"
    static let urlScheme = "vlocr"
    static let pasteboardType = "ai.ocrframe.vlocr.share"

    static func shareID(from url: URL) -> String? {
        guard url.scheme == urlScheme, url.host == "share" else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "id" })?.value
    }

    static func transport(from url: URL) -> Transport {
        guard url.scheme == urlScheme, url.host == "share" else { return .appGroup }
        let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "transport" })?.value
        return Transport(rawValue: value ?? "") ?? .appGroup
    }

    static func hasPending() -> Bool {
        guard let root = inboxRoot() else { return false }
        let entries = (try? FileManager.default.contentsOfDirectory(at: root,
                                                                    includingPropertiesForKeys: nil)) ?? []
        return entries.contains { FileManager.default.fileExists(atPath: $0.appendingPathComponent("manifest.json").path) }
    }

    /// 取出待导入内容：指定 `id` 时只取该目录，否则取最新的一份。
    static func take(id: String? = nil, transport: Transport? = nil) -> SharedPayload? {
        if transport == .pasteboard {
            return takeFromPasteboard(id: id)
        }
        if let payload = takeFromAppGroup(id: id) {
            return payload
        }
        return takeFromPasteboard(id: id)
    }

    private static func takeFromAppGroup(id: String?) -> SharedPayload? {
        guard let root = inboxRoot() else { return nil }
        let directories: [URL]
        if let id {
            let directory = root.appendingPathComponent(id, isDirectory: true)
            guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("manifest.json").path) else {
                return nil
            }
            directories = [directory]
        } else {
            let entries = (try? FileManager.default.contentsOfDirectory(at: root,
                                                                        includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            directories = entries
                .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("manifest.json").path) }
                .sorted { lhs, rhs in
                    let left = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let right = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return left > right
                }
        }
        guard let directory = directories.first else { return nil }
        let manifestURL = directory.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let manifest = try? decoder.decode(SharedPayload.Manifest.self, from: data) else {
            try? FileManager.default.removeItem(at: directory)
            return nil
        }
        return SharedPayload(id: manifest.id,
                             kind: manifest.kind,
                             sourceApp: manifest.sourceApp,
                             originalName: manifest.originalName,
                             files: manifest.files,
                             createdAt: manifest.createdAt,
                             directory: directory)
    }

    private static func takeFromPasteboard(id: String?) -> SharedPayload? {
        guard let data = UIPasteboard.general.data(forPasteboardType: pasteboardType) else { return nil }
        let decoder = PropertyListDecoder()
        guard let transfer = try? decoder.decode(PasteboardTransfer.self, from: data) else { return nil }
        if let id, transfer.id != id { return nil }
        guard let kind = SharedPayload.Kind(rawValue: transfer.kind) else { return nil }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent(transfer.id, isDirectory: true)
        do {
            try? FileManager.default.removeItem(at: directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var names: [String] = []
            for file in transfer.files {
                let name = (file.name as NSString).lastPathComponent
                guard !name.isEmpty else { continue }
                try file.data.write(to: directory.appendingPathComponent(name), options: .atomic)
                names.append(name)
            }
            guard !names.isEmpty else { return nil }
            return SharedPayload(id: transfer.id,
                                 kind: kind,
                                 sourceApp: transfer.sourceApp,
                                 originalName: transfer.originalName,
                                 files: names,
                                 createdAt: transfer.createdAt,
                                 directory: directory)
        } catch {
            return nil
        }
    }

    private static func inboxRoot() -> URL? {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) else {
            return nil
        }
        let root = container.appendingPathComponent(folderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}

private struct PasteboardFile: Codable {
    let name: String
    let data: Data
}

private struct PasteboardTransfer: Codable {
    let id: String
    let kind: String
    let sourceApp: String
    let originalName: String?
    let files: [PasteboardFile]
    let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id, kind, files
        case sourceApp = "source_app"
        case originalName = "original_name"
        case createdAt = "created_at"
    }
}
