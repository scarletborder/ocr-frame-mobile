//
//  SettingsView.swift
//  「设置」tab：只保留入口。「模型预设」「模型文件」各自是独立的二级页面，
//  不再把大量控件平铺在设置首页。
//

import SwiftUI

struct SettingsView: View {

    @EnvironmentObject private var store: ModelStore
    @EnvironmentObject private var accounts: ExternalAccountStore
    @ObservedObject private var logStore = LogStore.shared

    private var hasMissing: Bool { store.hasMissingRequiredModels }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        PresetSettingsView()
                    } label: {
                        entry(title: "模型预设",
                              subtitle: "识别方案（VL / OCR）、预设参数、预设流程",
                              systemImage: "slider.horizontal.3", warn: hasMissing)
                    }

                    NavigationLink {
                        ModelFilesView()
                    } label: {
                        entry(title: "模型文件",
                              subtitle: "边缘检测 / 去摩尔纹 / 方向 / 展平 / 增强 / 版面 / OCR / 翻译",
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
                    NavigationLink {
                        QuickControlSettingsView()
                    } label: {
                        entry(title: "快速控制",
                              subtitle: "控制项（快捷指令）与操作按钮",
                              systemImage: "bolt.circle",
                              warn: false)
                    }
                } header: {
                    Text("快速控制")
                } footer: {
                    Text("用快捷指令的「截屏」动作触发一键屏幕翻译，可绑定到操作按钮、轻点背面或控制中心。")
                }

                Section {
                    ExternalAccountRow(
                        iconName: "HuggingFace",
                        platformName: "HuggingFace",
                        isSignedIn: accounts.huggingFaceSignedIn,
                        isBusy: accounts.huggingFaceBusy,
                        onSignIn: { Task { await accounts.signInHuggingFace() } },
                        onSignOut: { accounts.signOutHuggingFace() }
                    )
                    #if DEBUG
                    .contextMenu {
                        Button("强制刷新 HuggingFace 凭据") {
                            Task { await accounts.debugForceRefresh() }
                        }
                    }
                    #endif
                } header: {
                    Text("外部账号")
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
            .task {
                await accounts.refreshExpiredCredentialIfNeeded()
            }
            .alert("HuggingFace",
                   isPresented: Binding(get: { accounts.message != nil },
                                        set: { if !$0 { accounts.message = nil } })) {
                Button("好", role: .cancel) { accounts.message = nil }
            } message: {
                Text(accounts.message ?? "")
            }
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
        .environmentObject(ExternalAccountStore.shared)
}
