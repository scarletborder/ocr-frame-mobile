//
//  QuickTranslateCoordinator.swift
//  AppIntent 与 UI 之间的截图交接：冷启动 / 热启动都走 App Group inbox。
//
//  AppIntent 只负责把 IntentFile 复制进共享容器并写 pending 标记；
//  App 启动（或回到前台）时检查 pending，取出后立即展示全屏原位翻译页。
//  临时截图在页面关闭 / 失败时删除，避免缓存无限增长。
//

import Combine
import Foundation
import UIKit

extension Notification.Name {
    static let quickTranslatePending = Notification.Name("ai.ocrframe.vlocr.quickTranslate.pending")
    static let quickTranslateOpenPreview = Notification.Name("ai.ocrframe.vlocr.quickTranslate.openPreview")
}

@MainActor
final class QuickTranslateCoordinator: ObservableObject {

    static let shared = QuickTranslateCoordinator()

    static let appGroupID = "group.ai.ocrframe.vlocr"
    static let folderName = "QuickTranslate"
    static let lastResultFolderName = "QuickTranslateLastResult"
    private static let pendingKey = "quick_translate_pending_path"
    private static let previewKey = "quick_translate_open_preview"

    @Published var pendingRequest: QuickTranslateRequest?
    @Published var previewUnavailable = false

    private let defaults: UserDefaults?
    private let inboxRoot: URL?
    private let lastResultRoot: URL?
    private var checking = false

    init() {
        defaults = UserDefaults(suiteName: Self.appGroupID)
        let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupID)
        inboxRoot = container?.appendingPathComponent(Self.folderName, isDirectory: true)
        lastResultRoot = container?.appendingPathComponent(Self.lastResultFolderName, isDirectory: true)
    }

    /// 把 IntentFile 暂存到 App Group inbox，并标记待消费。
    func stage(fileData: Data, filename: String) throws -> URL {
        guard let root = inboxRoot else {
            throw VLError("无法访问 App Group 容器。")
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let safeName = filename.isEmpty ? "screenshot.png" : filename
        let url = root.appendingPathComponent("\(UUID().uuidString)-\(safeName)")
        try fileData.write(to: url, options: .atomic)
        defaults?.set(url.path, forKey: Self.pendingKey)
        defaults?.synchronize()
        NotificationCenter.default.post(name: .quickTranslatePending, object: nil)
        return url
    }

    /// 请求打开「屏幕翻译预览」：查看上一次成功翻译的结果。
    func requestLastPreview() {
        defaults?.set(true, forKey: Self.previewKey)
        defaults?.synchronize()
        NotificationCenter.default.post(name: .quickTranslateOpenPreview, object: nil)
    }

    /// 异步加载待消费截图。冷启动、回到前台、收到通知时调用。
    func loadPendingIfNeeded() async {
        if checking { return }
        if defaults?.bool(forKey: Self.previewKey) == true {
            defaults?.removeObject(forKey: Self.previewKey)
            defaults?.synchronize()
            if let last = await loadLastResult() {
                pendingRequest = last
            } else {
                previewUnavailable = true
            }
        }
        guard let path = defaults?.string(forKey: Self.pendingKey), !path.isEmpty else { return }
        defaults?.removeObject(forKey: Self.pendingKey)
        defaults?.synchronize()
        guard FileManager.default.fileExists(atPath: path) else { return }
        checking = true
        defer { checking = false }
        let url = URL(fileURLWithPath: path)
        let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let data = try? Data(contentsOf: url), let raw = UIImage(data: data) else {
                return nil
            }
            // 归一化为 scale=1：bbox 坐标 == 像素坐标，渲染层不再反复换算。
            if raw.scale == 1, raw.imageOrientation == .up {
                return raw
            }
            guard let cg = raw.cgImage else { return raw }
            return UIImage(cgImage: cg, scale: 1, orientation: raw.imageOrientation)
        }.value
        guard let image else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        cleanupOldFiles(keeping: url)
        pendingRequest = QuickTranslateRequest(image: image, sourceURL: url)
    }

    /// 关闭当前全屏页并删除本次临时截图（上一次结果不受影响）。
    func dismiss() {
        if let url = pendingRequest?.sourceURL {
            try? FileManager.default.removeItem(at: url)
        }
        pendingRequest = nil
    }

    // MARK: - 上一次翻译结果

    private struct StoredItem: Codable {
        let id: UUID
        let x: Double
        let y: Double
        let w: Double
        let h: Double
        let originalText: String
        let translatedText: String
        let direction: String
        let alignment: String
        let rotationRadians: Double
    }

    private struct StoredResult: Codable {
        let targetName: String
        let items: [StoredItem]
    }

    /// 翻译成功后把原截图、译文覆盖层与文本项写入 App Group，供「屏幕翻译预览」查看。
    func saveLastResult(original: UIImage, overlay: UIImage, items: [QuickOverlayItem], targetName: String) {
        guard let root = lastResultRoot, !items.isEmpty else { return }
        let stored = StoredResult(
            targetName: targetName,
            items: items.map { item in
                StoredItem(id: item.id,
                           x: Double(item.bbox.origin.x),
                           y: Double(item.bbox.origin.y),
                           w: Double(item.bbox.size.width),
                           h: Double(item.bbox.size.height),
                           originalText: item.originalText,
                           translatedText: item.translatedText,
                           direction: item.direction.rawValue,
                           alignment: item.alignment.rawValue,
                           rotationRadians: item.rotationRadians)
            })
        Task.detached(priority: .utility) {
            do {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                guard let originalData = original.pngData(), let overlayData = overlay.pngData() else { return }
                let json = try JSONEncoder().encode(stored)
                try originalData.write(to: root.appendingPathComponent("original.png"), options: .atomic)
                try overlayData.write(to: root.appendingPathComponent("overlay.png"), options: .atomic)
                try json.write(to: root.appendingPathComponent("result.json"), options: .atomic)
            } catch {
                VLOCRLogging.note("保存屏幕翻译结果失败：\(error.localizedDescription)", level: .warn)
            }
        }
    }

    private func loadLastResult() async -> QuickTranslateRequest? {
        guard let root = lastResultRoot else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> QuickTranslateRequest? in
            guard let data = try? Data(contentsOf: root.appendingPathComponent("result.json")),
                  let stored = try? JSONDecoder().decode(StoredResult.self, from: data),
                  let originalData = try? Data(contentsOf: root.appendingPathComponent("original.png")),
                  let overlayData = try? Data(contentsOf: root.appendingPathComponent("overlay.png")),
                  let original = UIImage(data: originalData),
                  let overlay = UIImage(data: overlayData) else {
                return nil
            }
            let items = stored.items.compactMap { item -> QuickOverlayItem? in
                guard let direction = QuickTextDirection(rawValue: item.direction),
                      let alignment = QuickTextAlignment(rawValue: item.alignment) else { return nil }
                return QuickOverlayItem(id: item.id,
                                        bbox: CGRect(x: item.x, y: item.y, width: item.w, height: item.h),
                                        originalText: item.originalText,
                                        translatedText: item.translatedText,
                                        direction: direction,
                                        alignment: alignment,
                                        rotationRadians: item.rotationRadians)
            }
            guard !items.isEmpty else { return nil }
            let preloaded = QuickTranslatePreloadedResult(overlayImage: overlay,
                                                          items: items,
                                                          targetName: stored.targetName)
            return QuickTranslateRequest(image: original, sourceURL: nil, preloaded: preloaded)
        }.value
    }

    private func cleanupOldFiles(keeping keep: URL) {
        guard let root = inboxRoot else { return }
        let entries = (try? FileManager.default.contentsOfDirectory(at: root,
                                                                    includingPropertiesForKeys: nil)) ?? []
        for url in entries where url != keep {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
