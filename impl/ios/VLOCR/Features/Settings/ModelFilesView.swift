//
//  ModelFilesView.swift
//  「模型文件」二级页：每个模型标题下固定「下载模型权重（暂不可用）」与
//  「手动选择模型文件」两个按钮，各占一整行。
//

import SwiftUI
import UniformTypeIdentifiers

struct ModelFilesView: View {

    @EnvironmentObject private var store: ModelStore
    @EnvironmentObject private var host: EngineHost

    @State private var pendingSlot: ModelSlot?
    @State private var showImporter = false
    @State private var showMMProjImporter = false
    @State private var errorMessage: String?

    private var importTypes: [UTType] {
        let ext = pendingSlot?.fileExtension ?? "data"
        if ext == "onnx" { return [.data] }
        return [UTType(filenameExtension: ext) ?? .data]
    }
    private var ggufTypes: [UTType] { [UTType(filenameExtension: "gguf") ?? .data] }

    var body: some View {
        List {
            Section {
                ForEach(ModelSlot.allCases) { slot in
                    modelBlock(slot)
                }
                mmprojBlock
            } header: {
                Text("模型文件")
            } footer: {
                Text("带外部权重的模型请在「文件」中同时勾选 .onnx 和对应的 .onnx.data。也可将两者一起放进本 App 的 Models 目录后重新扫描。")
            }

            if let errorMessage {
                Section {
                    Text(errorMessage).font(.footnote).foregroundStyle(.red)
                }
            }
        }
        .navigationTitle("模型文件")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: importTypes,
                      allowsMultipleSelection: pendingSlot?.fileExtension == "onnx") { result in
            if let slot = pendingSlot { importModel(result, slot: slot) }
            pendingSlot = nil
        }
        .fileImporter(isPresented: $showMMProjImporter,
                      allowedContentTypes: ggufTypes,
                      allowsMultipleSelection: false) { result in
            importMMProj(result)
        }
    }

    // MARK: - 行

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
                    .foregroundStyle(.secondary)
            }

            Text(slot.purpose)
                .font(.caption)
                .foregroundStyle(.secondary)

            Text(store.fileName(for: slot) ?? "未选择")
                .font(.caption)
                .foregroundStyle(store.hasFile(for: slot) ? Color.secondary : Color.orange)
                .lineLimit(1)

            Button {
                // 当前版本不实现网络下载
            } label: {
                Label("下载模型权重", systemImage: "arrow.down.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(true)

            Button {
                pendingSlot = slot
                showImporter = true
            } label: {
                HStack(spacing: 4) {
                    if missing { Image(systemName: "exclamationmark.triangle.fill") }
                    Label("手动选择模型文件", systemImage: "folder")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(missing ? .red : .accentColor)
        }
        .padding(.vertical, 6)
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

            Button {
                // 当前版本不实现网络下载
            } label: {
                Label("下载模型权重", systemImage: "arrow.down.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(true)

            Button {
                showMMProjImporter = true
            } label: {
                HStack(spacing: 4) {
                    if missing { Image(systemName: "exclamationmark.triangle.fill") }
                    Label("手动选择模型文件", systemImage: "folder")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(missing ? .red : .accentColor)
        }
        .padding(.vertical, 6)
    }

    private func isMissing(_ slot: ModelSlot) -> Bool {
        guard slot.isRequired else { return false }
        if slot == .vlm {
            if store.mode == .remote { return false }
            return store.vlmURL == nil || store.mmprojURL == nil
        }
        return !store.hasFile(for: slot)
    }

    // MARK: - 导入

    private func importModel(_ result: Result<[URL], Error>, slot: ModelSlot) {
        switch result {
        case .failure(let error):
            errorMessage = "文件选择失败：\(error.localizedDescription)"
        case .success(let urls):
            guard !urls.isEmpty else { return }
            let models = urls.filter { $0.pathExtension.lowercased() == slot.fileExtension }
            guard models.count == 1, let url = models.first else {
                errorMessage = "请选择一个 .\(slot.fileExtension) 模型文件。"
                return
            }
            let companions = urls.filter { $0 != url }
            let expected = ONNXModelFiles.companionNames(for: url)
            guard companions.allSatisfy({ expected.contains($0.lastPathComponent) }) else {
                errorMessage = "请只勾选模型和它对应的 .data 权重文件。"
                return
            }
            errorMessage = nil
            Task {
                do {
                    try await store.importFile(from: url, into: slot, companions: companions)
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
