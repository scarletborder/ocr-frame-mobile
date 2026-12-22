//
//  QuickTranslateIntent.swift
//  iOS 快捷指令入口：
//    · QuickTranslateIntent       —— 接收快捷指令「截屏」动作传入的 IntentFile，打开 App 全屏原位翻译；
//    · QuickTranslatePreviewIntent —— 返回合成后的图片，配合快捷指令 Quick Look 不切 App 预览；
//    · OpenQuickTranslateIntent   —— 零参数 App Shortcut，供 AppShortcutsProvider 暴露。
//
//  iOS 不允许后台静默截屏，因此快捷指令必须显式组合系统「截屏」动作。
//

import AppIntents
import Foundation
import UIKit
import UniformTypeIdentifiers

private enum QuickTranslateIntentSupport {

    static func normalize(_ image: UIImage) -> UIImage {
        if image.scale == 1, image.imageOrientation == .up { return image }
        guard let cg = image.cgImage else { return image }
        return UIImage(cgImage: cg, scale: 1, orientation: image.imageOrientation)
    }

    static func read(_ file: IntentFile) throws -> (data: Data, filename: String) {
        let name = file.filename.isEmpty ? "screenshot.png" : file.filename
        if let url = file.fileURL {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return (try Data(contentsOf: url), name)
        }
        return (try file.data, name)
    }
}

struct QuickTranslateIntent: AppIntent {

    static var title: LocalizedStringResource = "一键屏幕翻译"
    static var description = IntentDescription("把截屏里的文字原地替换成目标语言。")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "截屏")
    var screenshot: IntentFile

    init() {}

    init(screenshot: IntentFile) {
        self.screenshot = screenshot
    }

    func perform() async throws -> some IntentResult {
        let (data, filename) = try QuickTranslateIntentSupport.read(screenshot)
        _ = try await QuickTranslateCoordinator.shared.stage(fileData: data, filename: filename)
        await QuickTranslateCoordinator.shared.loadPendingIfNeeded()
        return .result()
    }
}

struct QuickTranslatePreviewIntent: AppIntent {

    static var title: LocalizedStringResource = "屏幕翻译预览"
    static var description = IntentDescription("把截屏翻译成目标语言并返回合成图片。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "截屏")
    var screenshot: IntentFile

    init() {}

    init(screenshot: IntentFile) {
        self.screenshot = screenshot
    }

    func perform() async throws -> some ReturnsValue<IntentFile> {
        let (data, _) = try QuickTranslateIntentSupport.read(screenshot)
        guard let raw = UIImage(data: data) else {
            throw VLError("无法读取截屏图片。")
        }
        let image = QuickTranslateIntentSupport.normalize(raw)
        let composited: UIImage = try await Task { @MainActor in
            let store = ModelStore()
            let stages = ModelStageDirector(store: store)
            let library = ProjectLibrary()
            let target = store.translationTargetLanguage
            let output = try await QuickTranslatePipeline.run(image: image,
                                                              target: target,
                                                              stages: stages,
                                                              library: library) { _ in }
            guard !output.items.isEmpty else {
                throw VLError("画面中没有可翻译的文字。")
            }
            return QuickTranslateRenderer.composite(image: image, items: output.items)
        }.value
        guard let png = composited.pngData() else {
            throw VLError("无法生成翻译结果图片。")
        }
        let file = IntentFile(data: png, filename: "translated.png", type: .png)
        return .result(value: file)
    }
}

struct OpenQuickTranslateIntent: AppIntent {

    static var title: LocalizedStringResource = "打开屏幕翻译"
    static var description = IntentDescription("查看如何用快捷指令触发一键屏幕翻译。")
    static var openAppWhenRun: Bool = true

    init() {}

    func perform() async throws -> some IntentResult {
        await QuickTranslateCoordinator.shared.requestGuide()
        return .result()
    }
}

struct QuickTranslateShortcuts: AppShortcutsProvider {

    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: OpenQuickTranslateIntent(),
                    phrases: [
                        "用\(.applicationName)打开屏幕翻译",
                        "\(.applicationName)屏幕翻译使用说明",
                    ],
                    shortTitle: "屏幕翻译",
                    systemImageName: "character.bubble")
    }
}
