//
//  SettingsView.swift
//  「设置」tab：只保留入口。「模型预设」「模型文件」各自是独立的二级页面，
//  不再把大量控件平铺在设置首页。
//

import SwiftUI

struct SettingsView: View {

    @EnvironmentObject private var store: ModelStore
    @ObservedObject private var logStore = LogStore.shared

    private var hasMissing: Bool { !store.missingRequiredSlots.isEmpty }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        PresetSettingsView()
                    } label: {
                        entry(title: "模型预设", subtitle: "生成长度、拍摄框图、预设流程",
                              systemImage: "slider.horizontal.3", warn: hasMissing)
                    }

                    NavigationLink {
                        ModelFilesView()
                    } label: {
                        entry(title: "模型文件", subtitle: "版面 / OCR / 方向 / 展平 / 增强 / 翻译",
                              systemImage: "shippingbox", warn: hasMissing)
                    }
                } header: {
                    Text("预设与模型")
                }

                Section {
                    NavigationLink {
                        TranslationSettingsView()
                    } label: {
                        HStack {
                            Label("翻译目标语言", systemImage: "character.bubble")
                            Spacer()
                            Text(store.translationTargetLanguage.name)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("翻译设置")
                } footer: {
                    Text("翻译模型在「模型文件 → 翻译」里选择。识别与翻译不会同时占用内存：开始翻译会卸载识别模型，反之亦然。")
                }

                Section {
                    // 改运行方式不需要通知任何宿主：`ModelStageDirector` 会发现阶段二签名变了。
                    Picker("运行方式", selection: Binding(
                        get: { store.mode },
                        set: { store.setMode($0) }
                    )) {
                        ForEach(VLMEngineMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }

                    if store.mode == .remote {
                        TextField("http://主机:8118/v1", text: $store.remoteBaseURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        Button("保存地址") {
                            store.saveRemoteURL()
                        }
                    }
                } header: {
                    Text("运行方式")
                } footer: {
                    Text("默认在设备内跑 GGUF；远程模式用于未构建 llama.xcframework 时验证链路。")
                }

                Section {
                    NavigationLink {
                        LogsView()
                    } label: {
                        HStack {
                            Label("运行日志", systemImage: "doc.text.magnifyingglass")
                            Spacer()
                            Text("\(logStore.entries.count) 行")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("日志审计")
                }

                Section("关于") {
                    Text("模型文件放在 App 文档目录的 Models/ 下；带外部权重的 ONNX（*.onnx + *.onnx.data）需两个文件同时存在。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("重新扫描 Documents 目录") {
                        store.rescanLooseModels()
                    }
                }
            }
            .navigationTitle("设置")
        }
    }

    private func entry(title: String, subtitle: String, systemImage: String, warn: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .foregroundStyle(.tint)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if warn {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .accessibilityLabel("缺少必需模型")
            }
        }
    }
}

#Preview {
    let store = ModelStore()
    SettingsView()
        .environmentObject(store)
        .environmentObject(ModelStageDirector(store: store))
}
