//
//  SettingsView.swift
//  「设置」tab：模型预设、模型文件（角色写死，用户只选文件位置）、运行方式、日志审计。
//
//  每个模型 title 下固定两行按钮：
//    · 下载模型权重 —— 当前版本暂不实现，置灰；
//    · 手动选择模型文件 —— 从「文件」App 导入并复制进 Documents/Models/。
//  必需模型（版面 / OCR）缺失时，title 与选择按钮都显示红色 warning。
//

import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {

    @EnvironmentObject private var store: ModelStore
    @EnvironmentObject private var host: EngineHost
    @ObservedObject private var logStore = LogStore.shared

    @State private var pickingSlot: ModelSlot?
    @State private var pickMMProj = false
    @State private var errorMessage: String?

    private var pickingTypes: [UTType] {
        let ext = pickingSlot?.fileExtension ?? "data"
        return [UTType(filenameExtension: ext) ?? .data]
    }

    private var ggufTypes: [UTType] { [UTType(filenameExtension: "gguf") ?? .data] }

    var body: some View {
        NavigationStack {
            List {
                presetSection
                modelSection
                engineSection
                auditSection
                if let errorMessage {
                    Section {
                        Text(errorMessage).font(.footnote).foregroundStyle(.red)
                    }
                }
                aboutSection
            }
            .navigationTitle("设置")
            .fileImporter(isPresented: Binding(
                get: { pickingSlot != nil },
                set: { if !$0 { pickingSlot = nil } }
            ), allowedContentTypes: pickingTypes, allowsMultipleSelection: false) { result in
                if let slot = pickingSlot { importModel(result, slot: slot) }
                pickingSlot = nil
            }
            .fileImporter(isPresented: $pickMMProj,
                          allowedContentTypes: ggufTypes,
                          allowsMultipleSelection: false) { result in
                importMMProj(result)
            }
        }
    }

    // MARK: - 模型预设

    private var presetSection: some View {
        Section {
            LabeledContent("预设", value: "\(VLPreset.name) \(VLPreset.version)")
            LabeledContent("产线版本", value: VLPreset.pipelineVersion)

            Picker("生成长度上限", selection: Binding(
                get: { store.maxNewTokens },
                set: { store.setMaxNewTokens($0); host.invalidate() }
            )) {
                ForEach(OcrMaxNewTokens.allCases) { Text($0.title).tag($0) }
            }

            Picker("拍摄框图", selection: Binding(
                get: { store.captureFrameMode },
                set: { store.setCaptureFrameMode($0) }
            )) {
                ForEach(CaptureFrameMode.allCases) { Text($0.title).tag($0) }
            }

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
        } header: {
            Text("模型预设")
        } footer: {
            Text("预设参数由共享核心 impl/shard 提供；拍摄框图设为「无」以外的选项时，相机页会出现「网格顶点 / 相机」双按钮。")
        }
    }

    // MARK: - 模型文件

    private var modelSection: some View {
        Section {
            ForEach(ModelSlot.allCases) { slot in
                modelBlock(slot)
            }
            mmprojBlock
        } header: {
            Text("模型文件")
        } footer: {
            Text("模型角色固定，只需选择文件位置。版面分析（.onnx）与 OCR（.gguf + 投影器）为必需；方向 / 展平 / 增强 / 翻译缺失时自动跳过对应步骤。")
        }
    }

    private func modelBlock(_ slot: ModelSlot) -> some View {
        let missing = isMissing(slot)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(slot.title).font(.headline)
                if missing {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .accessibilityLabel("缺少必需模型")
                }
                Spacer()
                Text(slot.isRequired ? "必需" : "可选")
                    .font(.caption2)
                    .foregroundStyle(slot.isRequired ? Color.secondary : Color.secondary)
            }

            Text(slot.purpose)
                .font(.caption)
                .foregroundStyle(.secondary)

            Text(store.fileName(for: slot) ?? "未选择")
                .font(.caption)
                .foregroundStyle(store.hasFile(for: slot) ? Color.secondary : Color.orange)
                .lineLimit(1)

            HStack(spacing: 10) {
                Button {
                    // 当前版本不实现网络下载
                } label: {
                    Label("下载模型权重", systemImage: "arrow.down.circle")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .disabled(true)

                Button {
                    pickingSlot = slot
                } label: {
                    HStack(spacing: 4) {
                        if missing {
                            Image(systemName: "exclamationmark.triangle.fill")
                        }
                        Label("手动选择模型文件", systemImage: "folder")
                    }
                    .font(.caption)
                }
                .buttonStyle(.borderedProminent)
                .tint(missing ? .red : .accentColor)
            }
        }
        .padding(.vertical, 4)
    }

    private var mmprojBlock: some View {
        let missing = store.mode == .local && store.mmprojURL == nil
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("视觉投影器").font(.headline)
                if missing {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .accessibilityLabel("缺少必需模型")
                }
                Spacer()
                Text("OCR 附属").font(.caption2).foregroundStyle(.secondary)
            }

            Text("*-mmproj.gguf，与 OCR 模型成对使用；选 OCR 模型后会自动在同目录查找。")
                .font(.caption)
                .foregroundStyle(.secondary)

            Text(store.mmprojName ?? "未选择")
                .font(.caption)
                .foregroundStyle(store.mmprojURL != nil ? Color.secondary : Color.orange)
                .lineLimit(1)

            HStack(spacing: 10) {
                Button {
                    // 当前版本不实现网络下载
                } label: {
                    Label("下载模型权重", systemImage: "arrow.down.circle").font(.caption)
                }
                .buttonStyle(.bordered)
                .disabled(true)

                Button {
                    pickMMProj = true
                } label: {
                    HStack(spacing: 4) {
                        if missing { Image(systemName: "exclamationmark.triangle.fill") }
                        Label("手动选择模型文件", systemImage: "folder")
                    }
                    .font(.caption)
                }
                .buttonStyle(.borderedProminent)
                .tint(missing ? .red : .accentColor)
            }
        }
        .padding(.vertical, 4)
    }

    private func isMissing(_ slot: ModelSlot) -> Bool {
        guard slot.isRequired else { return false }
        if slot == .vlm {
            if store.mode == .remote { return false }
            return store.vlmURL == nil || store.mmprojURL == nil
        }
        return !store.hasFile(for: slot)
    }

    // MARK: - 运行方式

    private var engineSection: some View {
        Section {
            Picker("运行方式", selection: Binding(
                get: { store.mode },
                set: { store.setMode($0); host.invalidate() }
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
                    host.invalidate()
                }
            }

            LabeledContent("版面分析引擎", value: VLOCREngine.layoutEngineAvailable() ? "已链接" : "未链接")
            LabeledContent("方向分类引擎", value: VLOCREngine.orientationEngineAvailable() ? "已链接" : "未链接")
            LabeledContent("VLM 引擎", value: VLOCREngine.localVlmAvailable() ? "已链接" : "未链接")
        } header: {
            Text("运行方式")
        } footer: {
            Text("默认在设备内跑 GGUF；远程模式用于在未构建 llama.xcframework 时验证整条链路。")
        }
    }

    // MARK: - 日志审计

    private var auditSection: some View {
        Section {
            NavigationLink {
                LogsView()
            } label: {
                HStack {
                    Label("运行日志", systemImage: "doc.text.magnifyingglass")
                    Spacer()
                    Text("\(logStore.entries.count) 行").font(.caption).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("日志审计")
        } footer: {
            Text("共享核心、llama.cpp 与平台事件的完整输出；支持按级别筛选、复制与导出 txt。")
        }
    }

    private var aboutSection: some View {
        Section("关于") {
            Text("模型文件放在 App 文档目录的 Models/ 下，可通过「文件」App 或 Finder 直接拷入；也可以用 iTunes 拖进 Documents 根目录后点「重新扫描」。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button("重新扫描 Documents 目录") {
                store.rescanLooseModels()
                host.invalidate()
            }
        }
    }

    // MARK: - 导入

    private func importModel(_ result: Result<[URL], Error>, slot: ModelSlot) {
        switch result {
        case .failure(let error):
            errorMessage = "文件选择失败：\(error.localizedDescription)"
        case .success(let urls):
            guard let url = urls.first else { return }
            errorMessage = nil
            Task {
                do {
                    try await store.importFile(from: url, into: slot)
                    host.invalidate()
                } catch {
                    errorMessage = "导入失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func importMMProj(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            errorMessage = "文件选择失败：\(error.localizedDescription)"
        case .success(let urls):
            guard let url = urls.first else { return }
            errorMessage = nil
            Task {
                do {
                    try await store.selectMMProj(from: url)
                    host.invalidate()
                } catch {
                    errorMessage = "导入失败：\(error.localizedDescription)"
                }
            }
        }
    }
}

#Preview {
    SettingsView()
        .environmentObject(ModelStore())
        .environmentObject(EngineHost())
}
