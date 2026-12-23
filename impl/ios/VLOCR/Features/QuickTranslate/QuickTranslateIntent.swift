//
//  QuickTranslateIntent.swift
//  iOS 快捷指令入口（仅两个）：
//    · QuickTranslateIntent        —— 「一键屏幕翻译」：接收快捷指令「截屏」动作传入的 IntentFile，
//                                      打开 App 全屏原位翻译；
//    · QuickTranslatePreviewIntent —— 「屏幕翻译预览」：打开 App 查看上一次成功翻译的结果，
//                                      不重新识别 / 翻译，无结果时提示先运行一键屏幕翻译。
//
//  iOS 不允许后台静默截屏，因此快捷指令必须显式组合系统「截屏」动作。
//

import AppIntents
import Foundation
import UniformTypeIdentifiers

private enum QuickTranslateIntentSupport {

    static func read(_ file: IntentFile) throws -> (data: Data, filename: String) {
        let name = file.filename.isEmpty ? "screenshot.png" : file.filename
        if let url = file.fileURL {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return (try Data(contentsOf: url), name)
        }
        return (file.data, name)
    }
}

// 输入连接行为需要 iOS 18；iOS 17 保留下方无参数的「屏幕翻译预览」入口。
@available(iOS 18.0, *)
struct QuickTranslateIntent: AppIntent {

    static var title: LocalizedStringResource = "一键屏幕翻译"
    static var description = IntentDescription("把截屏里的文字原地替换成目标语言。")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "截屏", supportedContentTypes: [.image], inputConnectionBehavior: .connectToPreviousIntentResult)
    var screenshot: IntentFile

    static var parameterSummary: some ParameterSummary {
        Summary("翻译截屏")
    }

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
    static var description = IntentDescription("查看上一次屏幕翻译的结果。")
    static var openAppWhenRun: Bool = true

    init() {}

    func perform() async throws -> some IntentResult {
        await QuickTranslateCoordinator.shared.requestLastPreview()
        await QuickTranslateCoordinator.shared.loadPendingIfNeeded()
        return .result()
    }
}

struct QuickTranslateShortcuts: AppShortcutsProvider {

    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: QuickTranslatePreviewIntent(),
                    phrases: [
                        "用\(.applicationName)查看屏幕翻译预览",
                        "\(.applicationName)上一次屏幕翻译",
                    ],
                    shortTitle: "屏幕翻译预览",
                    systemImageName: "photo.on.rectangle")
    }
}
