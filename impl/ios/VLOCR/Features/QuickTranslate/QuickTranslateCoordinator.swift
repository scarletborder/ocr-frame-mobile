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
    static let quickTranslateOpenGuide = Notification.Name("ai.ocrframe.vlocr.quickTranslate.openGuide")
}

@MainActor
final class QuickTranslateCoordinator: ObservableObject {

    static let shared = QuickTranslateCoordinator()

    static let appGroupID = "group.ai.ocrframe.vlocr"
    static let folderName = "QuickTranslate"
    private static let pendingKey = "quick_translate_pending_path"
    private static let guideKey = "quick_translate_open_guide"

    @Published var pendingRequest: QuickTranslateRequest?
    @Published var showGuide = false

    private let defaults: UserDefaults?
    private let inboxRoot: URL?
    private var checking = false

    init() {
        defaults = UserDefaults(suiteName: Self.appGroupID)
        let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupID)
        inboxRoot = container?.appendingPathComponent(Self.folderName, isDirectory: true)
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

    /// 请求打开引导（零参数 App Shortcut 入口使用）。
    func requestGuide() {
        defaults?.set(true, forKey: Self.guideKey)
        defaults?.synchronize()
        NotificationCenter.default.post(name: .quickTranslateOpenGuide, object: nil)
    }

    /// 异步加载待消费截图。冷启动、回到前台、收到通知时调用。
    func loadPendingIfNeeded() async {
        if checking { return }
        if defaults?.bool(forKey: Self.guideKey) == true {
            defaults?.set(false, forKey: Self.guideKey)
            defaults?.synchronize()
            showGuide = true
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

    /// 关闭当前全屏页并删除临时截图。
    func dismiss() {
        if let url = pendingRequest?.sourceURL {
            try? FileManager.default.removeItem(at: url)
        }
        pendingRequest = nil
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
