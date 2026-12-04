//
//  VLOCRApp.swift
//  VL 线端侧应用：识别、项目与设置。
//
//  启动时就装好日志 sink，保证引擎创建、模型加载这些早期的输出也不会丢。
//
//  模型分两个常驻阶段（见 Core/ModelStages.swift）：
//    阶段一 拍摄与图像处理（框图 / 方向 / 展平 / 增强）—— 打开 App 就开始装；
//    阶段二 版面与文字识别（版面 / OCR VL）—— 运行项目队列时装载。
//

import SwiftUI

@main
struct VLOCRApp: App {

    @StateObject private var store = ModelStore()
    @StateObject private var host = EngineHost()
    @StateObject private var scanModels = ScanModelHost()

    init() {
        VLOCRLogging.install()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environmentObject(host)
                .environmentObject(scanModels)
        }
    }
}
