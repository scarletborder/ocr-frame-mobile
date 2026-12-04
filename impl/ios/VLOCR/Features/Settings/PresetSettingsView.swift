//
//  PresetSettingsView.swift
//  「模型预设」二级页：预设信息、OCR 生成长度、拍摄框图模式，以及预设流程入口。
//

import SwiftUI

struct PresetSettingsView: View {

    @EnvironmentObject private var store: ModelStore
    @EnvironmentObject private var host: EngineHost
    @EnvironmentObject private var scanModels: ScanModelHost
    @State private var showCoreMLUnavailable = false

    var body: some View {
        List {
            Section {
                LabeledContent("预设", value: "\(VLPreset.name) \(VLPreset.version)")
                LabeledContent("产线版本", value: VLPreset.pipelineVersion)

                Picker("生成长度上限", selection: Binding(
                    get: { store.maxNewTokens },
                    set: { store.setMaxNewTokens($0); host.invalidate() }
                )) {
                    ForEach(OcrMaxNewTokens.allCases) { Text($0.title).tag($0) }
                }
            } header: {
                Text("预设参数")
            } footer: {
                Text("预设参数由共享核心 impl/shard 提供；生成长度上限影响单块 OCR 的最大输出。")
            }

            Section {
                Picker("拍摄框图", selection: Binding(
                    get: { store.captureFrameMode },
                    set: {
                        store.setCaptureFrameMode($0)
                        // 框图来源变了：忘掉已常驻的框图引擎，下次进入流程按新设置重装。
                        scanModels.invalidateStageOne()
                    }
                )) {
                    ForEach(CaptureFrameMode.allCases) { Text($0.title).tag($0) }
                }
            } header: {
                Text("拍摄框图")
            } footer: {
                Text("预览和拍下的照片使用同一种检测器；选择「无」时跳过框图。选用外置模型但无法加载时使用系统框图。")
            }

            Section {
                Picker("处理策略", selection: Binding(
                    get: { store.docresTile },
                    set: { store.setDocResTile($0) }
                )) {
                    ForEach(DocResTile.allCases) { Text($0.title).tag($0) }
                }
                if store.docresTile == .automatic {
                    Stepper("内存余量下限 \(store.docresMemoryMB) MB",
                            value: Binding(
                                get: { store.docresMemoryMB },
                                set: { store.setDocResMemoryMB($0) }
                            ),
                            in: 512...4096, step: 256)
                }
                Picker("推理线程", selection: Binding(
                    get: { store.docresThreads },
                    set: {
                        store.setDocResThreads($0)
                        invalidateEnhance()
                    }
                )) {
                    ForEach([2, 4, 6, 8], id: \.self) { Text("\($0) 线程").tag($0) }
                }
                Toggle("使用 Core ML 加速", isOn: Binding(
                    get: { store.docresUseCoreML },
                    set: {
                        guard store.setDocResUseCoreML($0) else {
                            showCoreMLUnavailable = true
                            return
                        }
                        invalidateEnhance()
                    }
                ))
            } header: {
                Text("图像增强（DocRes）")
            } footer: {
                Text("更快模式会降低输出分辨率。Core ML 默认关闭，首次开启时检查设备支持情况。")
            }

            Section {
                NavigationLink {
                    PresetView()
                } label: {
                    HStack {
                        Label("查看预设流程", systemImage: "list.bullet.rectangle")
                        Spacer()
                        if !store.missingRequiredSlots.isEmpty {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                        }
                    }
                }
            } footer: {
                Text("按拍摄 → 方向 → 展平 → 增强 → 版面 → OCR → 翻译的顺序展示当前参与的模型与缺失状态。")
            }
        }
        .navigationTitle("模型预设")
        .navigationBarTitleDisplayMode(.inline)
        .alert("设备不支持 Core ML 硬件加速", isPresented: $showCoreMLUnavailable) {
            Button("好", role: .cancel) {}
        }
    }

    private func invalidateEnhance() {
        Task { @MainActor in
            await scanModels.unloadStageOne([.enhance])
        }
    }
}
