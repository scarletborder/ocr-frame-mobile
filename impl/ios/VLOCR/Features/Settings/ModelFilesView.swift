//
//  ModelFilesView.swift
//  「模型文件」二级页：每个模型标题下固定「下载模型权重」与
//  「历史模型选择 / 选择文件」两个并排按钮。
//
//  阶段一（拍摄与图像处理）的「文档边缘检测」有两条端侧分支（docaligner / M-LSD）：
//  顶部下拉只切换「现在给哪条分支挑模型」，本页只选文件、不改检测方案；
//  方案（无 / Vision / docaligner / M-LSD）只在「模型预设 → 文档边缘检测」里改。
//
//  阶段二（版面与文字识别）里有**五套互斥的识别方案**：
//    · Paddle VL / dots ocr / nuqta / surya ocr（VL 线：版面可选 + OCR 模型 + 视觉投影器）
//    · 传统 OCR 识别（版面区域检测 + 文本检测 + 文本识别 + 可选子产线）
//  对用户而言都是「第二阶段」。这一块顶部有一个下拉：选哪个方案就只显示哪一组模型，
//  同一时刻只有一组模型文件可见，避免四套 VL 模型混在一起。
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 导入目标：传统槽位，或某个 VL 方案的某个角色。
private enum ImportTarget: Equatable {
    case slot(ModelSlot)
    case recognize(RecognizeModelKey)
    /// 去摩尔纹按「检测方案」选择文件：mlpackage 与 onnx 各存一份。
    case demoire(MoireScheme)

    var fileExtension: String {
        switch self {
        case .slot(let slot): return slot.fileExtension
        case .recognize(let key): return key.role.fileExtension
        case .demoire(let scheme): return scheme.fileExtension
        }
    }

    var title: String {
        switch self {
        case .slot(let slot): return slot.title
        case .recognize(let key): return key.role.title
        case .demoire: return ModelSlot.demoire.title
        }
    }
}

/// 已选中 .onnx、但外部权重没能落地时的待办；取消即整笔放弃，不写槽位。
private struct PendingImport {
    let target: ImportTarget
    let modelURL: URL
    let companions: [URL]
    let missingDataNames: [String]
}

/// 分支选择对话框状态。
private struct BranchSelection: Identifiable {
    let id = UUID()
    let target: ImportTarget
    let title: String
    let branches: [ModelDownloadBranch]
}

/// 下载源选择对话框状态。
private struct SourceSelection: Identifiable {
    let id = UUID()
    let target: ImportTarget
    let title: String
    let branch: ModelDownloadBranch
}

/// 历史模型选择浮层状态。
private struct HistorySelection: Identifiable {
    let id = UUID()
    let target: ImportTarget
    let title: String
}

/// 模型文件页的弹窗类型（统一用一个 alert(item:)，避免同页多个 alert 互相覆盖）。
private enum ModelFilesAlert: String, Identifiable {
    case missingWeights
    case licenseRestricted
    case unavailable

    var id: String { rawValue }
}

struct ModelFilesView: View {

    @EnvironmentObject private var store: ModelStore
    // 模型文件页只改 store；阶段的装载 / 释放由 ModelStageDirector 自己发现签名变化。

    /// 阶段二当前展示哪一套方案（只影响本页显示，不改「当前识别方案」）。
    @State private var stageTwoScheme: RecognizeScheme = .vl

    /// 阶段一「文档边缘检测」当前给哪条分支挑模型文件。
    /// 只是本页的浏览状态：进入页面时按当前检测方案展开一次，之后不跟随、也不回写方案。
    @State private var frameBranch: ModelSlot = .docaligner

    @State private var pendingTarget: ImportTarget?
    @State private var showImporter = false
    @State private var showMMProjImporter = false
    @State private var pendingMMProjScheme: RecognizeScheme = .vl
    @State private var showDataImporter = false
    @State private var pendingImport: PendingImport?
    @State private var errorMessage: String?

    @ObservedObject private var downloads = ModelDownloadCenter.shared
    @State private var branchSelection: BranchSelection?
    @State private var sourceSelection: SourceSelection?
    @State private var historySelection: HistorySelection?
    @State private var pendingLicenseURL: URL?
    @State private var unavailableMessage: String?
    @State private var activeAlert: ModelFilesAlert?
    @State private var showDownloadManager = false
    @State private var availability: [String: ModelDownloadAvailability] = [:]
    @State private var toastText: String?
    @State private var availabilityGeneration = 0

    private var importTypes: [UTType] {
        let ext = pendingTarget?.fileExtension ?? "data"
        if ext == "onnx" { return [.data] }
        if ext == "mlpackage" {
            // Core ML 模型包是**目录**：必须声明成 package 类型，否则文件选择器里是灰的、点不进去。
            return [UTType("com.apple.coreml.mlpackage") ?? .package, .package, .data]
        }
        return [UTType(filenameExtension: ext) ?? .data]
    }
    private var ggufTypes: [UTType] { [UTType(filenameExtension: "gguf") ?? .data] }

    var body: some View {
        List {
            // 用户可见的三个阶段分组。阶段二内部有五套方案，各自成块渲染。
            ForEach(Self.visibleStages) { stage in
                Section {
                    if stage == .recognize {
                        // 方案行 / 方案说明 / 模型行三块之间只留两道**全长**分隔线：
                        // List 的行分隔线是内缩的，且单独放一个 Divider 行会叠出三道线，
                        // 所以把两道线嵌进「方案说明」这一行里、并关掉它自己的行分隔线。
                        stageTwoPicker
                        stageTwoSummary
                        stageTwoModels
                    } else if stage == .scan {
                        // 与下面组件之间只保留 List 自带的一道分隔线（原先多插的 Divider 会叠成三道）。
                        scanFramePicker
                        modelBlock(frameBranch, title: frameBranch.frameBranchName)
                        ForEach(ModelSlot.allCases.filter {
                            $0.stage == .scan && $0.captureFrameMode == nil && $0 != .demoire
                        }) { slot in
                            modelBlock(slot)
                        }
                        demoireBlock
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
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                downloadManagerButton
            }
        }
        .onAppear {
            stageTwoScheme = store.recognizeScheme
            if let slot = store.captureFrameMode.requiredSlot { frameBranch = slot }
        }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: importTypes,
                      allowsMultipleSelection: pendingTarget?.fileExtension == "onnx") { result in
            if let target = pendingTarget { importModel(result, target: target) }
            pendingTarget = nil
        }
        .fileImporter(isPresented: $showMMProjImporter,
                      allowedContentTypes: ggufTypes,
                      allowsMultipleSelection: false) { result in
            importMMProj(result, scheme: pendingMMProjScheme)
        }
        .fileImporter(isPresented: $showDataImporter,
                      allowedContentTypes: [.data],
                      allowsMultipleSelection: true) { result in
            handleDataSelection(result)
        }
        .alert(item: $activeAlert) { alert in
            switch alert {
            case .missingWeights:
                return Alert(
                    title: Text("选择的模型缺失参数权重，请选择伴生.onnx.data文件"),
                    primaryButton: .default(Text("选择 .data")) {
                        Task { @MainActor in showDataImporter = true }
                    },
                    secondaryButton: .destructive(Text("取消")) {
                        pendingImport = nil
                    }
                )
            case .licenseRestricted:
                return Alert(
                    title: Text("无法直接下载"),
                    message: Text("由于许可证原因，该模型无法在应用内直接下载。请前往转换脚本仓库，按照 README 教程获取权重并完成转换。"),
                    primaryButton: .default(Text("前往")) {
                        if let url = pendingLicenseURL {
                            UIApplication.shared.open(url)
                        }
                        pendingLicenseURL = nil
                    },
                    secondaryButton: .cancel(Text("取消")) {
                        pendingLicenseURL = nil
                    }
                )
            case .unavailable:
                return Alert(
                    title: Text("暂未提供下载"),
                    message: Text(unavailableMessage ?? ""),
                    dismissButton: .cancel(Text("取消")) {
                        unavailableMessage = nil
                    }
                )
            }
        }
        .sheet(isPresented: $showDownloadManager) {
            ModelDownloadManagerView(center: downloads)
        }
        .overlay {
            if let selection = branchSelection {
                ModelDownloadChoiceOverlay(
                    title: "选择一个分支",
                    subtitle: selection.title,
                    onCancel: { branchSelection = nil }
                ) {
                    ForEach(selection.branches) { branch in
                        branchRow(branch)
                    }
                }
            } else if let selection = sourceSelection {
                ModelDownloadChoiceOverlay(
                    title: "选择下载源",
                    subtitle: selection.title,
                    onCancel: { sourceSelection = nil }
                ) {
                    ForEach(selection.branch.sources) { source in
                        sourceRow(source, branch: selection.branch)
                    }
                }
            } else if let selection = historySelection {
                historyOverlay(selection)
            }
        }
        .overlay(alignment: .bottom) {
            if let toastText {
                Text(toastText)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 16))
                    .padding(.horizontal, 24)
                    .padding(.bottom, 24)
                    .transition(.opacity)
            }
        }
    }

    // MARK: - 下载入口 / 可用性

    private var downloadManagerButton: some View {
        let count = downloads.activeFileCount
        return Button {
            showDownloadManager = true
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "arrow.down.circle")
                if count > 0 {
                    Text(count > 99 ? "99+" : "\(count)")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 16, minHeight: 16)
                        .background(Color.red, in: Capsule())
                        .offset(x: 8, y: -8)
                }
            }
            .frame(width: 28, height: 28)
        }
        .accessibilityLabel(count > 0 ? "下载管理，\(count) 个文件正在下载" : "下载管理")
    }

    private func availabilityBackground(_ state: ModelDownloadAvailability) -> some View {
        RoundedRectangle(cornerRadius: 10)
            .fill(state.isAvailable ? Color.green.opacity(0.16) : Color.secondary.opacity(0.08))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(state.isAvailable ? Color.green.opacity(0.55) : Color.clear, lineWidth: 1)
            )
    }

    @ViewBuilder
    private func availabilityIndicator(_ state: ModelDownloadAvailability) -> some View {
        if state.isChecking {
            ProgressView()
                .controlSize(.mini)
        } else if state.isAvailable {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        } else {
            Image(systemName: "lock.fill")
                .foregroundStyle(.secondary)
        }
    }

    private func branchRow(_ branch: ModelDownloadBranch) -> some View {
        let state = branchAvailability(branch)
        return Button {
            handleBranchTap(branch)
        } label: {
            HStack(spacing: 10) {
                MarqueeText(text: branch.name,
                            color: state.isAvailable ? .green : .primary)
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    ForEach(branch.sources) { source in
                        Image(source.iconAssetName)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 20, height: 20)
                            .accessibilityLabel(source.title)
                    }
                }
                availabilityIndicator(state)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(availabilityBackground(state))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func sourceRow(_ source: ModelDownloadSource,
                           branch: ModelDownloadBranch) -> some View {
        let state = sourceAvailability(branch, source)
        return Button {
            handleSourceTap(branch, source)
        } label: {
            HStack(spacing: 10) {
                Image(source.iconAssetName)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 22, height: 22)
                Text(source.title)
                    .font(.subheadline)
                    .foregroundStyle(state.isAvailable ? Color.green : Color.primary)
                Spacer()
                if state.isChecking {
                    Text("检查中")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if state.isAvailable {
                    Text("可下载")
                        .font(.caption)
                        .foregroundStyle(.green)
                } else {
                    Text("不可用")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                availabilityIndicator(state)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(availabilityBackground(state))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func startAvailabilityCheck(for branches: [ModelDownloadBranch]) {
        availabilityGeneration += 1
        let generation = availabilityGeneration
        availability = [:]
        for branch in branches {
            for source in branch.sources {
                let key = branch.availabilityKey(for: source)
                availability[key] = .checking
                Task { @MainActor in
                    let result = await ModelDownloadAvailabilityChecker.check(branch: branch,
                                                                              source: source)
                    guard generation == availabilityGeneration, availability[key] != nil else { return }
                    availability[key] = result
                }
            }
        }
    }

    private func sourceAvailability(_ branch: ModelDownloadBranch,
                                    _ source: ModelDownloadSource) -> ModelDownloadAvailability {
        availability[branch.availabilityKey(for: source)] ?? .checking
    }

    private func branchAvailability(_ branch: ModelDownloadBranch) -> ModelDownloadAvailability {
        let states = branch.sources.map { sourceAvailability(branch, $0) }
        if states.contains(where: { $0.isAvailable }) { return .available }
        if states.contains(where: { $0.isChecking }) { return .checking }
        if let reason = states.compactMap({ $0.unavailableReason }).first {
            return .unavailable(reason)
        }
        return .checking
    }

    private func handleBranchTap(_ branch: ModelDownloadBranch) {
        let state = branchAvailability(branch)
        switch state {
        case .available:
            chooseBranch(branch)
        case .checking:
            showToast("正在检查下载权限，请稍候。")
        case .unavailable(let reason):
            showToast(reason)
        }
    }

    private func handleSourceTap(_ branch: ModelDownloadBranch,
                                 _ source: ModelDownloadSource) {
        let state = sourceAvailability(branch, source)
        switch state {
        case .available:
            chooseSource(source)
        case .checking:
            showToast("正在检查下载权限，请稍候。")
        case .unavailable(let reason):
            showToast(reason)
        }
    }

    private func showToast(_ text: String) {
        withAnimation {
            toastText = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            if toastText == text {
                withAnimation {
                    toastText = nil
                }
            }
        }
    }

    // MARK: - 阶段一：文档边缘检测分支

    /// 本页只选文件：下拉决定「现在给哪条分支挑模型」，不回写检测方案。
    /// 检测方案只在「模型预设 → 文档边缘检测」改。
    private var frameBranchBinding: Binding<ModelSlot> {
        Binding(
            get: { frameBranch },
            set: { frameBranch = $0 }
        )
    }

    private var scanFramePicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("文档边缘检测", selection: frameBranchBinding) {
                ForEach(ModelSlot.frameBranches) { slot in
                    Text(slot.frameBranchName ?? slot.title).tag(slot)
                }
            }
            .pickerStyle(.menu)

            Text("两条分支各自保存模型文件；这里只切换要配置哪条分支，检测方案请在「模型预设 → 文档边缘检测」修改。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    // MARK: - 阶段二：方案下拉

    private var stageTwoPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Picker("识别方案", selection: $stageTwoScheme) {
                    ForEach(RecognizeScheme.allCases) { scheme in
                        Text(scheme.title).tag(scheme)
                    }
                }
                .pickerStyle(.menu)

                if stageTwoScheme == store.recognizeScheme {
                    Text("当前方案")
                        .font(.caption2.bold())
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                }
                Spacer()
            }
            Text("只显示所选方案的模型文件；切换下拉不会改变识别方案。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    /// 阶段二的「方案说明」块：上下各一道全长分隔线，把它与上面的方案下拉、下面的模型行分开。
    private var stageTwoSummary: some View {
        let scheme = stageTwoScheme
        let missingCount = scheme == .ocr
            ? store.missingRequiredSlots(for: .ocr).count
            : store.missingRequiredRecognizeModels(for: scheme).count
        return VStack(spacing: 0) {
            fullWidthRule
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(scheme.lineTitle).font(.subheadline.bold())
                    if missingCount > 0 {
                        Text("缺 \(missingCount) 项必需模型")
                            .font(.caption2)
                            .foregroundStyle(.red)
                    }
                    Spacer()
                }
                Text(scheme.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            fullWidthRule
        }
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
    }

    /// 顶到列表卡片两侧的分隔线（List 自带的行分隔线是内缩的，这里要「全长」）。
    private var fullWidthRule: some View {
        Divider().frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var stageTwoModels: some View {
        if stageTwoScheme == .ocr {
            ocrModelRows
        } else {
            vlModelRows(stageTwoScheme)
        }
    }

    // MARK: - VL 方案的三行

    @ViewBuilder
    private func vlModelRows(_ scheme: RecognizeScheme) -> some View {
        ForEach(RecognizeModelRole.allCases) { role in
            recognizeModelBlock(scheme: scheme, role: role)
        }
    }

    private func recognizeModelBlock(scheme: RecognizeScheme, role: RecognizeModelRole) -> some View {
        let required = isRequired(scheme: scheme, role: role)
        let missing = required && !store.hasFile(scheme: scheme, role: role)
        let problem = store.validationProblem(scheme: scheme, role: role)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(role.title).font(.headline)
                if missing || problem != nil {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .accessibilityLabel("缺少必需模型")
                }
                Spacer()
                Text(required ? "必需" : "可选")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Text(role.purpose)
                .font(.caption)
                .foregroundStyle(.secondary)

            Text(store.fileName(scheme: scheme, role: role) ?? "未选择")
                .font(.caption)
                .foregroundStyle(store.hasFile(scheme: scheme, role: role) ? Color.secondary : Color.orange)
                .lineLimit(1)

            if let problem {
                Text(problem)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                beginDownload(for: .recognize(RecognizeModelKey(scheme: scheme, role: role)))
            } label: {
                Label("下载模型权重", systemImage: "arrow.down.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)

            HStack(spacing: 8) {
                Button {
                    historySelection = HistorySelection(
                        target: .recognize(RecognizeModelKey(scheme: scheme, role: role)),
                        title: "\(scheme.title) · \(role.title)"
                    )
                } label: {
                    Label("历史模型选择", systemImage: "clock.arrow.circlepath")
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button {
                    if role == .mmproj {
                        pendingMMProjScheme = scheme
                        showMMProjImporter = true
                    } else {
                        pendingTarget = .recognize(RecognizeModelKey(scheme: scheme, role: role))
                        showImporter = true
                    }
                } label: {
                    HStack(spacing: 4) {
                        if missing { Image(systemName: "exclamationmark.triangle.fill") }
                        Label("选择文件", systemImage: "folder")
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(missing ? .red : .accentColor)
            }
        }
        .padding(.vertical, 6)
    }

    /// 版面模型：只有 Paddle VL 必需；新增三族可跳过 / 不配（整页一次生成）。
    private func isRequired(scheme: RecognizeScheme, role: RecognizeModelRole) -> Bool {
        switch role {
        case .vlm, .mmproj: return true
        case .layout:
            guard scheme.layoutRequired else { return false }
            // 注意：这里必须看「该方案」的配置，不能看当前选中方案的开关。
            return !store.config(for: scheme).skipLayout
        }
    }

    // MARK: - 传统 OCR 线的模型行

    @ViewBuilder
    private var ocrModelRows: some View {
        ForEach(ModelSlot.allCases.filter { $0.line == .ocr }) { slot in
            modelBlock(slot)
        }
    }

    // MARK: - 通用行

    /// `title` 用于文档边缘检测分支：分支名已经在下拉里，块标题不再重复「文档边缘检测 · 」。
    private func modelBlock(_ slot: ModelSlot, title: String? = nil) -> some View {
        let missing = isMissing(slot)
        let problem = store.validationProblem(for: slot)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(title ?? slot.title).font(.headline)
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
                beginDownload(for: .slot(slot))
            } label: {
                Label("下载模型权重", systemImage: "arrow.down.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)

            HStack(spacing: 8) {
                Button {
                    historySelection = HistorySelection(
                        target: .slot(slot),
                        title: title ?? slot.title
                    )
                } label: {
                    Label("历史模型选择", systemImage: "clock.arrow.circlepath")
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button {
                    pendingTarget = .slot(slot)
                    showImporter = true
                } label: {
                    HStack(spacing: 4) {
                        if missing { Image(systemName: "exclamationmark.triangle.fill") }
                        Label("选择文件", systemImage: "folder")
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(missing ? .red : .accentColor)
            }
        }
        .padding(.vertical, 6)
    }

    /// 去摩尔纹：一个槽位、两种检测方案。下拉只决定「现在配置哪一份权重」，
    /// 两份文件各存各的；切回另一种方案不需要重新导入。
    private var demoireBlock: some View {
        let scheme = store.demoireScheme
        let problem = store.validationProblem(for: .demoire)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(ModelSlot.demoire.title).font(.headline)
                if problem != nil {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .accessibilityLabel("模型文件不可用")
                }
                Spacer()
                Text("可选")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Text(ModelSlot.demoire.purpose)
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("检测方案", selection: Binding(
                get: { store.demoireScheme },
                set: { store.setDemoireScheme($0) }
            )) {
                ForEach(MoireScheme.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.menu)

            Text(scheme.detail)
                .font(.caption2)
                .foregroundStyle(.secondary)

            Text(store.fileName(for: .demoire) ?? "未选择")
                .font(.caption)
                .foregroundStyle(store.hasFile(for: .demoire) ? Color.secondary : Color.orange)
                .lineLimit(1)

            if let problem {
                Text(problem)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                beginDownload(for: .demoire(scheme))
            } label: {
                Label("下载模型权重", systemImage: "arrow.down.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)

            HStack(spacing: 8) {
                Button {
                    historySelection = HistorySelection(
                        target: .demoire(scheme),
                        title: "\(ModelSlot.demoire.title) · \(scheme.shortTitle)"
                    )
                } label: {
                    Label("历史模型选择", systemImage: "clock.arrow.circlepath")
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button {
                    pendingTarget = .demoire(scheme)
                    showImporter = true
                } label: {
                    Label("选择文件", systemImage: "folder")
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.vertical, 6)
    }

    /// 用户可见的阶段分组（阶段二内部五套方案共用一个 Section）。
    private static let visibleStages: [ModelStage] = [.scan, .recognize, .translate]

    @ViewBuilder
    private func stageFooter(_ stage: ModelStage) -> some View {
        switch stage {
        case .scan:
            Text("文档边缘检测的 docaligner 与 M-LSD 两条分支各自保存模型文件，下拉只切换要配置的分支，实际检测方案在「模型预设」里改。带外部权重的模型可同时勾选 .onnx 与 .onnx.data；只选 .onnx 时若 App 取不到同名权重，会弹窗让您补选。也可把两者放进本 App 的 Models 目录后重新扫描。「去除摩尔纹」有 MZNet Core ML（.mlpackage，选择整个文件夹）与 MZNet ONNX（.onnx）两种检测方案，下拉决定现在配置哪一份；是否启用由「模型预设 → 去除摩尔纹」的开关控制。")
        case .recognize:
            Text("阶段二五套方案各自独立配置，但**互斥驻留**：按「模型预设 → 识别方案」选中的那一套会进内存，其余在切换时释放。Paddle VL 缺版面分析或 OCR 模型无法开始；dots / nuqta / surya 可跳过版面（整页一次生成），但仍需 OCR 模型与视觉投影器；传统 OCR 识别缺文本检测、文本识别或字符表无法开始。")
        case .translate:
            Text("开始翻译会卸载阶段一与阶段二；开始识别会卸载翻译模型。翻译与识别不会同时占用内存。")
        case .ocrRecognize:
            EmptyView()
        }
    }

    private func isMissing(_ slot: ModelSlot) -> Bool {
        guard slot.isRequired else { return false }
        return !store.hasFile(for: slot)
    }

    // MARK: - 历史模型

    private func historyOverlay(_ selection: HistorySelection) -> some View {
        let entries = historyEntries(for: selection.target)
        let current = currentHistoryName(for: selection.target)
        return ModelDownloadChoiceOverlay(
            title: "历史模型选择",
            subtitle: selection.title,
            onCancel: { historySelection = nil }
        ) {
            if entries.isEmpty {
                Text("暂无历史模型。请先使用「选择文件」或下载模型，之后这里会保留该槽位的历史选择。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            } else {
                ForEach(entries, id: \.self) { name in
                    historyRow(name, target: selection.target, isCurrent: name == current)
                }
            }
        }
    }

    private func historyRow(_ name: String, target: ImportTarget, isCurrent: Bool) -> some View {
        let exists = store.modelExists(name)
        return Button {
            guard exists else { return }
            selectHistory(name, target: target)
            historySelection = nil
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .font(.subheadline)
                        .foregroundStyle(exists ? Color.primary : Color.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if !exists {
                        Text("文件已不存在")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                if isCurrent {
                    Text("当前")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                } else if exists {
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Image(systemName: "lock.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(isCurrent ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(isCurrent ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!exists)
    }

    private func historyEntries(for target: ImportTarget) -> [String] {
        switch target {
        case .slot(let slot):
            return store.history(for: slot)
        case .recognize(let key):
            return store.history(scheme: key.scheme, role: key.role)
        case .demoire(let scheme):
            return store.history(for: .demoire, scheme: scheme)
        }
    }

    private func currentHistoryName(for target: ImportTarget) -> String? {
        switch target {
        case .slot(let slot):
            return store.fileName(for: slot)
        case .recognize(let key):
            return store.fileName(scheme: key.scheme, role: key.role)
        case .demoire(let scheme):
            return scheme == .coreML ? store.demoireName : store.demoireOnnxName
        }
    }

    private func selectHistory(_ name: String, target: ImportTarget) {
        switch target {
        case .slot(let slot):
            store.selectHistory(name, for: slot)
        case .recognize(let key):
            store.selectHistory(name, scheme: key.scheme, role: key.role)
        case .demoire(let scheme):
            store.selectHistory(name, for: .demoire, scheme: scheme)
        }
    }

    // MARK: - 下载

    private func downloadTarget(for target: ImportTarget) -> ModelDownloadTarget {
        switch target {
        case .slot(let slot): return .slot(slot)
        case .recognize(let key): return .recognize(scheme: key.scheme, role: key.role)
        case .demoire: return .demoire
        }
    }

    private func beginDownload(for target: ImportTarget) {
        let descriptor = ModelDownloadCatalog.descriptor(for: downloadTarget(for: target))
        switch descriptor {
        case .direct(let branches):
            guard !branches.isEmpty else {
                unavailableMessage = "该模型暂未提供可下载的分支。"
                activeAlert = .unavailable
                return
            }
            startAvailabilityCheck(for: branches)
            branchSelection = BranchSelection(target: target, title: target.title, branches: branches)
        case .licenseRestricted(let url):
            pendingLicenseURL = url
            activeAlert = .licenseRestricted
        case .unavailable(let message):
            unavailableMessage = message
            activeAlert = .unavailable
        }
    }

    private func chooseBranch(_ branch: ModelDownloadBranch) {
        guard let selection = branchSelection else { return }
        branchSelection = nil
        sourceSelection = SourceSelection(target: selection.target,
                                          title: "\(selection.title) · \(branch.name)",
                                          branch: branch)
    }

    private func chooseSource(_ source: ModelDownloadSource) {
        guard let selection = sourceSelection else { return }
        sourceSelection = nil
        startDownload(target: selection.target, branch: selection.branch, source: source)
    }

    private func startDownload(target: ImportTarget,
                               branch: ModelDownloadBranch,
                               source: ModelDownloadSource) {
        let store = self.store
        downloads.start(title: target.title,
                        branch: branch,
                        source: source) { directory in
            try await Self.installDownloaded(target: target,
                                             branch: branch,
                                             directory: directory,
                                             store: store)
        }
        // 等来源选择对话框完全收起后再打开下载管理页，避免同时呈现两个模态。
        DispatchQueue.main.async {
            showDownloadManager = true
        }
    }

    @MainActor
    private static func installDownloaded(target: ImportTarget,
                                          branch: ModelDownloadBranch,
                                          directory: URL,
                                          store: ModelStore) async throws {
        let files = branch.files
        guard !files.isEmpty else {
            throw VLError("该模型没有可直接下载的文件。")
        }

        func localURL(_ name: String) -> URL {
            directory.appendingPathComponent(name)
        }

        switch target {
        case .slot(let slot):
            switch slot {
            case .layout:
                try await store.importRecognizeFile(from: localURL(files[0].fileName),
                                                    scheme: .vl, role: .layout)
            case .vlm:
                try await store.importRecognizeFile(from: localURL(files[0].fileName),
                                                    scheme: .vl, role: .vlm)
            case .uvdoc:
                guard let onnx = files.first(where: { $0.fileName.lowercased().hasSuffix(".onnx") }) else {
                    throw VLError("缺少 UVDoc 模型文件。")
                }
                let companions = files
                    .filter { $0.fileName != onnx.fileName }
                    .map { localURL($0.fileName) }
                try await store.importFile(from: localURL(onnx.fileName),
                                           into: .uvdoc, companions: companions)
            default:
                let companions = files.dropFirst().map { localURL($0.fileName) }
                try await store.importFile(from: localURL(files[0].fileName),
                                           into: slot, companions: Array(companions))
            }
        case .recognize(let key):
            try await store.importRecognizeFile(from: localURL(files[0].fileName),
                                                scheme: key.scheme, role: key.role)
        case .demoire:
            throw VLError("该模型需要手动转换后导入。")
        }
    }

    // MARK: - 导入

    private func importModel(_ result: Result<[URL], Error>, target: ImportTarget) {
        switch result {
        case .failure(let error):
            errorMessage = "文件选择失败：\(error.localizedDescription)"
        case .success(let urls):
            guard !urls.isEmpty else { return }
            let expectedExtension = target.fileExtension
            let models = urls.filter { url in
                if url.pathExtension.lowercased() == expectedExtension { return true }
                guard expectedExtension == "onnx" else { return false }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                return ONNXModelFiles.looksLikeOnnx(url)
            }
            guard models.count == 1, let url = models.first else {
                errorMessage = expectedExtension == "onnx"
                    ? "请选择一个 .onnx 文件（官方无扩展名 ONNX 也可直接选择）。"
                    : "请选择一个 .\(expectedExtension) 文件。"
                return
            }
            let companions = urls.filter { $0 != url }
            let scopedForNames = url.startAccessingSecurityScopedResource()
            let expected = ONNXModelFiles.companionNames(for: url)
            if scopedForNames { url.stopAccessingSecurityScopedResource() }
            guard companions.allSatisfy({ expected.contains($0.lastPathComponent) }) else {
                errorMessage = "请只勾选模型和它对应的 .data 权重文件。"
                return
            }
            errorMessage = nil
            Task {
                do {
                    var missing: [String] = []
                    let scoped = url.startAccessingSecurityScopedResource()
                    let isOnnx = url.pathExtension.lowercased() == "onnx"
                        || ONNXModelFiles.looksLikeOnnx(url)
                    var names: [String] = []
                    if isOnnx {
                        names = ONNXExternalDataProbe.referencedDataFiles(in: url)
                    }
                    if scoped { url.stopAccessingSecurityScopedResource() }
                    if isOnnx {
                        if !names.isEmpty {
                            missing = try await store.prepareExternalData(for: url, selected: companions, names: names)
                        }
                    }
                    if missing.isEmpty {
                        // 导入后不需要通知任何宿主：store 的签名变了，
                        // `ModelStageDirector` 会自动释放对应阶段的常驻引擎。
                        try await install(url, target: target, companions: companions)
                    } else {
                        await MainActor.run {
                            pendingImport = PendingImport(target: target, modelURL: url,
                                                          companions: companions,
                                                          missingDataNames: missing)
                            activeAlert = .missingWeights
                        }
                    }
                } catch {
                    await MainActor.run { errorMessage = "导入失败：\(error.localizedDescription)" }
                }
            }
        }
    }

    private func install(_ url: URL, target: ImportTarget, companions: [URL]) async throws {
        switch target {
        case .slot(let slot):
            try await store.importFile(from: url, into: slot, companions: companions)
        case .recognize(let key):
            try await store.importRecognizeFile(from: url, scheme: key.scheme, role: key.role)
        case .demoire(let scheme):
            try await store.importFile(from: url, into: .demoire, companions: companions, scheme: scheme)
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
                    try await install(pending.modelURL, target: pending.target,
                                      companions: pending.companions + urls)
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

    private func importMMProj(_ result: Result<[URL], Error>, scheme: RecognizeScheme) {
        switch result {
        case .failure(let error):
            errorMessage = "文件选择失败：\(error.localizedDescription)"
        case .success(let urls):
            guard let url = urls.first else { return }
            errorMessage = nil
            Task {
                do {
                    try await store.selectMMProj(from: url, scheme: scheme)
                } catch {
                    errorMessage = "导入失败：\(error.localizedDescription)"
                }
            }
        }
    }
}
