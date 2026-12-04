//
//  VLOCRApp.swift
//  三语文献 OCR 端侧 demo（iOS）。
//
//  模型分三个常驻阶段（见 Core/ModelStages.swift），同一时刻只驻留一套：
//    阶段一 拍摄与图像处理（框图 / 方向 / 展平 / 增强）—— 打开 App 就开始装；
//    阶段二 版面与文字识别（版面 / OCR VL）—— 运行识别队列时装载；
//    阶段三 翻译（Hy-MT GGUF）—— 运行翻译队列时装载。
//
//  阶段的装载、互斥与失效**只有一个入口**：`ModelStageDirector`（`Core/ModelStageDirector.swift`）。
//  业务代码只说「我要用阶段 X」，不写 unload / invalidate。
//
//  项目库放在 App 级（不是 RootView）：后台任务要在没有界面的情况下访问它。
//

import SwiftUI

@main
struct VLOCRApp: App {

    @StateObject private var store: ModelStore
    @StateObject private var stages: ModelStageDirector
    @StateObject private var library: ProjectLibrary
    @StateObject private var backgroundQueue: BackgroundQueue

    init() {
        // 先装日志 sink，再把 C 侧与模型装载的输出一起接住。
        VLOCRLogging.install()
        let store = ModelStore()
        let stages = ModelStageDirector(store: store)
        let library = ProjectLibrary()
        let background = BackgroundQueue(library: library, stages: stages, store: store)
        _store = StateObject(wrappedValue: store)
        _stages = StateObject(wrappedValue: stages)
        _library = StateObject(wrappedValue: library)
        _backgroundQueue = StateObject(wrappedValue: background)
        // BGTaskScheduler 要求在启动阶段注册。
        background.register()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environmentObject(stages)
                .environmentObject(library)
                .environmentObject(backgroundQueue)
        }
    }
}
