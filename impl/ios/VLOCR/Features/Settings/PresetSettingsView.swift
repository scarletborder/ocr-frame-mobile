//
//  PresetSettingsView.swift
//  「模型预设」二级页：预设信息、OCR 生成长度、拍摄框图模式，以及预设流程入口。
//

import SwiftUI

struct PresetSettingsView: View {

    @EnvironmentObject private var store: ModelStore
    @EnvironmentObject private var host: EngineHost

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
                    set: { store.setCaptureFrameMode($0) }
                )) {
                    ForEach(CaptureFrameMode.allCases) { Text($0.title).tag($0) }
                }
            } header: {
                Text("拍摄框图")
            } footer: {
                Text("设为「无」以外的选项时，相机页会出现「网格顶点 / 相机」双按钮；选择图片时也会先做一次框图检测。")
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
    }
}
