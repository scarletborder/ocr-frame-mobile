//
//  ModelFilesView.swift
//  「模型文件」二级页：每个模型标题下固定「下载模型权重（暂不可用）」与
//  「手动选择模型文件」两个按钮，各占一整行。
//
//  阶段二（版面与文字识别）内部有**两条互斥的识别线**：
//    · VL 识别（版面分析 + 视觉语言模型 + 视觉投影器）
//    · 传统 OCR 识别（版面区域检测 + 文本检测 + 文本识别 + 可选子产线）
//  对用户而言两者都是「第二阶段」，分块只是为了让两套预设的模型不混在一起。
//

import SwiftUI
import UniformTypeIdentifiers

/// 已选中 .onnx、但外部权重没能落地时的待办；取消即整笔放弃，不写槽位。
private struct PendingImport {
    let slot: ModelSlot
    let modelURL: URL
    let companions: [URL]
    let missingDataNames: [String]
}

struct ModelFilesView: View {

    @EnvironmentObject private var store: ModelStore
    // 模型文件页只改 store；阶段的装载 / 释放由 ModelStageDirector 自己发现签名变化。

    @State private var pendingSlot: ModelSlot?
    @State private var showImporter = false
    @State private var showMMProjImporter = false
    @State private var showDataImporter = false
    @State private var showMissingWeightsDialog = false
    @State private var pendingImport: PendingImport?
    @State private var errorMessage: String?

    private var importTypes: [UTType] {
        let ext = pendingSlot?.fileExtension ?? "data"
        if ext == "onnx" { return [.data] }
        return [UTType(filenameExtension: ext) ?? .data]
    }
    private var ggufTypes: [UTType] { [UTType(filenameExtension: "gguf") ?? .data] }

    var body: some View {
        List {
            // 用户可见的三个阶段分组。阶段二内部有两条识别线（互斥驻留，但各自配置），
            // 各自成块渲染；`ModelStage.ocrRecognize` 不再单独出 Section。
            ForEach(Self.visibleStages) { stage in
                Section {
                    if stage == .recognize {
                        // 阶段二：两条识别线各占一块，视觉上隔离、语义上仍同属阶段二。
                        recognizeLineBlock(.vl)
                        recognizeLineBlock(.ocr)
                    } else {
                        ForEach(ModelSlot.allCases.filter { $0.stage == stage }) { slot in
                            modelBlock(slot)
                        }
                    }
                } header: {
                    Text("\(stage.displayTitle) · 阶段\(stage.displayStage)")
                } footer: {
                    stageFooter(stage)
                }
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
        .fileImporter(isPresented: $showDataImporter,
                      allowedContentTypes: [.data],
                      allowsMultipleSelection: true) { result in
            handleDataSelection(result)
        }
        .alert("选择的模型缺失参数权重，请选择伴生.onnx.data文件", isPresented: $showMissingWeightsDialog) {
            Button("选择 .data") {
                Task { @MainActor in showDataImporter = true }
            }
            Button("取消", role: .destructive) {
                pendingImport = nil
            }
        }
    }

    // MARK: - 阶段二：两条识别线的分块标题

    @ViewBuilder
    private func recognizeLineBlock(_ line: RecognizeLine) -> some View {
        let missing = store.missingRequiredSlots(for: line)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(line.lineTitle).font(.subheadline.bold())
                if store.recognizeScheme == line {
                    Text("当前方案")
                        .font(.caption2.bold())
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                }
                Spacer()
                if !missing.isEmpty {
                    Text("缺 \(missing.count) 项必需模型")
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }
            Text(line.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 10)
        .padding(.bottom, 2)

        ForEach(ModelSlot.allCases.filter { $0.line == line }) { slot in
            modelBlock(slot)
        }
        if line == .vl {
            mmprojBlock
        }
    }

    // MARK: - 行

    private func modelBlock(_ slot: ModelSlot) -> some View {
        let missing = isMissing(slot)
        let problem = store.validationProblem(for: slot)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(slot.title).font(.headline)
                if missing || problem != nil {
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

            if let problem = problem {
                Text(problem)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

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

    /// 用户可见的阶段分组（两条识别线共用「阶段2」这一块）。
    private static let visibleStages: [ModelStage] = [.scan, .recognize, .translate]

    @ViewBuilder
    private func stageFooter(_ stage: ModelStage) -> some View {
        switch stage {
        case .scan:
            Text("带外部权重的模型可同时勾选 .onnx 与 .onnx.data；只选 .onnx 时若 App 取不到同名权重，会弹窗让您补选。也可把两者放进本 App 的 Models 目录后重新扫描。")
        case .recognize:
            Text("两条识别线同属阶段二，各自独立配置，但**互斥驻留**：按预设加载只有「识别方案」选中的那条会进内存，切换方案会先卸下另一条。VL 识别缺版面分析或 OCR 模型无法开始；传统 OCR 识别缺文本检测、文本识别或字符表无法开始。")
        case .translate:
            Text("开始翻译会卸载阶段一与两条识别线；开始识别会卸载翻译模型。翻译与识别不会同时占用内存。")
        case .ocrRecognize:
            EmptyView()
        }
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
                errorMessage = "请选择一个 .\(slot.fileExtension) 文件。"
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
                    var missing: [String] = []
                    if url.pathExtension.lowercased() == "onnx" {
                        let scoped = url.startAccessingSecurityScopedResource()
                        let names = ONNXExternalDataProbe.referencedDataFiles(in: url)
                        if scoped { url.stopAccessingSecurityScopedResource() }
                        if !names.isEmpty {
                            missing = try await store.prepareExternalData(for: url, selected: companions, names: names)
                        }
                    }
                    if missing.isEmpty {
                        // 导入后不需要通知任何宿主：store 的签名变了，
                        // `ModelStageDirector` 会自动释放对应阶段的常驻引擎。
                        try await store.importFile(from: url, into: slot, companions: companions)
                    } else {
                        await MainActor.run {
                            pendingImport = PendingImport(slot: slot, modelURL: url,
                                                          companions: companions,
                                                          missingDataNames: missing)
                            showMissingWeightsDialog = true
                        }
                    }
                } catch {
                    await MainActor.run { errorMessage = "导入失败：\(error.localizedDescription)" }
                }
            }
        }
    }

    private func handleDataSelection(_ result: Result<[URL], Error>) {
        guard let pending = pendingImport else { return }
        switch result {
        case .failure(let error):
            errorMessage = "文件选择失败：\(error.localizedDescription)"
            pendingImport = nil
        case .success(let urls):
            guard !urls.isEmpty else {
                pendingImport = nil
                return
            }
            guard urls.allSatisfy({ pending.missingDataNames.contains($0.lastPathComponent) }) else {
                errorMessage = "请选择模型实际引用的伴生 .data 文件。"
                pendingImport = nil
                return
            }
            errorMessage = nil
            Task {
                do {
                    try await store.installDataFiles(urls)
                    try await store.importFile(from: pending.modelURL, into: pending.slot, companions: pending.companions)
                    await MainActor.run { pendingImport = nil }
                } catch {
                    await MainActor.run {
                        errorMessage = "导入失败：\(error.localizedDescription)"
                        pendingImport = nil
                    }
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
                } catch {
                    errorMessage = "导入失败：\(error.localizedDescription)"
                }
            }
        }
    }
}
