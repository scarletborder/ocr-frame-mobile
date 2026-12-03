//
//  VLOCRApp.swift
//  最小 VL 线部署示例：底部两个 tab —— 识别 / 设置（日志审计并入设置），不做保存 / 项目 / 校对。
//
//  启动时就装好日志 sink，保证引擎创建、模型加载这些早期的输出也不会丢。
//
//  模型分两个常驻阶段（见 Core/ModelStages.swift）：
//    阶段一 拍摄与图像处理（框图 / 方向 / 展平 / 增强）—— 打开 App 就开始装；
//    阶段二 版面与文字识别（版面 / OCR VL）—— 采纳增强结果时才装。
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
                .task {
                    // 打开 App 直接装阶段一：框图最先（用户随时可能点「拍摄识别」），
                    // 方向/展平、增强依次排在后面，全程后台，不挡主界面。
                    await scanModels.loadStageOneForLaunch(store: store)
                }
        }
    }
}
