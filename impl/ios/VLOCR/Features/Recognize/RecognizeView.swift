//
//  RecognizeView.swift
//  「识别」tab：一个大的相机按钮 + 相册 / 文件两条上传途径，选完即一次性识别。
//

import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct RecognizeView: View {

    @EnvironmentObject private var store: ModelStore
    @EnvironmentObject private var host: EngineHost
    @EnvironmentObject private var scanModels: ScanModelHost
    @StateObject private var model = RecognizeViewModel()

    @State private var showScan = false
    @State private var scanImage: UIImage?
    @State private var showFileImporter = false
    @State private var photoItems: [PhotosPickerItem] = []
    /// 点「拍摄识别」后正在等框图模型（阶段一）常驻：主界面显示轻量等待，不进相机。
    @State private var preparingScan = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    statusCard
                    cameraButton
                    HStack(spacing: 12) {
                        photoPicker
                        fileButton
                    }
                    if let message = model.errorMessage {
                        errorCard(message)
                    }
                    if !model.items.isEmpty {
                        itemList
                    }
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .overlay {
                if preparingScan {
                    preparingOverlay
                }
            }
            .navigationTitle("VL 识别")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !model.items.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("清空") { model.clear() }
                            .disabled(model.isRunning)
                    }
                }
            }
            .fullScreenCover(isPresented: $showScan) {
                ScanFlowView(
                    initialImage: scanImage,
                    captureFrameMode: store.captureFrameMode,
                    models: scanModels,
                    paths: scanPaths,
                    // 加载 DocRes 之前再把阶段二卸一次（正常情况下进扫描流程时已经卸过，这里是兜底）。
                    onPrepareEnhance: { Task { await host.unloadStageTwo() } }
                ) { processed in
                    // 阶段一 → 阶段二的交接发生在 recognize 里：先卸阶段一，再装版面 + OCR。
                    model.recognize([processed], store: store, host: host, scanModels: scanModels)
                }
            }
            .fileImporter(isPresented: $showFileImporter,
                          allowedContentTypes: [.image],
                          allowsMultipleSelection: false) { result in
                handleFileImport(result)
            }
            .onChange(of: photoItems) { _, newValue in
                loadPhotos(newValue)
            }
        }
    }

    // MARK: - 状态

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: store.isReady ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(store.isReady ? Color.green : Color.orange)
                Text(store.isReady ? "模型已就绪" : "模型未就绪")
                    .font(.headline)
            }
            Text("预设：\(VLPreset.name) \(VLPreset.version)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text("产线 \(VLPreset.pipelineVersion) · \(store.mode.title)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text(store.orientationEnabled ? "扫描时自动纠正页面方向" : "未配置页面方向纠正")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if !store.isReady {
                Text("请到「设置」里选择版面分析模型与视觉语言识别模型。")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private func errorCard(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                Text(message).font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
            }
            // 技术细节（llama.cpp 的真实报错、token 数、上下文数值）只在日志审计页出现，
            // 这里给一句指路，避免用户只能盯着这句兜底文案。
            Text("详细原因见「设置 → 日志审计」，可直接复制或导出。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - 入口

    /// 阶段一四个槽位的当前路径：扫描流程按单元加载时用。
    @MainActor
    private var scanPaths: ScanModelPaths {
        ScanModelPaths(frameMode: store.captureFrameMode,
                       docaligner: store.docalignerURL?.path,
                       orientation: store.orientationURL?.path,
                       uvdoc: store.uvdocURL?.path,
                       docres: store.docresURL?.path,
                       docresTile: store.docresTile.rawValue,
                       docresHalo: store.docresTile.halo,
                       docresMemoryMB: store.docresMemoryMB,
                       docresThreads: store.docresThreads,
                       docresUseCoreML: store.docresUseCoreML)
    }

    /// 进扫描流程的统一动作：先卸阶段二腾出内存，再把阶段一装回来
    /// （框图优先，方向/展平、增强在后台排队）。两阶段互斥，峰值内存取较大值而不是相加。
    @MainActor
    private func beginScanStage() {
        VLOCRLogging.note("模型：进入扫描流程，切换到阶段一")
        let paths = scanPaths
        Task {
            await host.unloadStageTwo()
            scanModels.loadStageOneInBackground(paths: paths)
        }
    }

    /// 点「拍摄识别」：框图模型没常驻时先在主界面等它装好，装好立刻进相机 ——
    /// 不让用户对着一个「还不能画框」的相机预览干等。
    @MainActor
    private func openCamera() {
        guard !preparingScan else { return }
        VLOCRLogging.note("扫描：打开拍摄识别")
        scanImage = nil
        let paths = scanPaths
        let needsFrame = store.captureFrameMode == .docaligner && !scanModels.isLoaded(.frame)

        guard needsFrame else {
            // 框图已常驻：卸阶段二与补齐其余单元都放后台，相机立刻开。
            Task {
                await host.unloadStageTwo()
                scanModels.loadStageOneInBackground(paths: paths)
            }
            showScan = true
            return
        }

        preparingScan = true
        Task {
            await host.unloadStageTwo()
            await scanModels.loadStageOne([.frame], paths: paths)
            scanModels.loadStageOneInBackground([.geometry, .enhance], paths: paths)
            preparingScan = false
            showScan = true
        }
    }

    private var preparingOverlay: some View {
        FullScreenStage(background: .black.opacity(0.35)) {
            VStack(spacing: 10) {
                ProgressView().tint(.white)
                Text("正在加载框图模型…")
                    .font(.subheadline)
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 18)
            .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private var cameraButton: some View {
        Button {
            openCamera()
        } label: {
            VStack(spacing: 12) {
                Image(systemName: "camera.fill")
                    .font(.system(size: 42, weight: .semibold))
                Text("拍摄识别")
                    .font(.headline)
            }
            .foregroundStyle(.white)
            .frame(width: 200, height: 200)
            .background(
                LinearGradient(colors: [Color.accentColor, Color.accentColor.opacity(0.7)],
                               startPoint: .topLeading,
                               endPoint: .bottomTrailing),
                in: Circle()
            )
            .shadow(color: Color.accentColor.opacity(0.3), radius: 16, y: 8)
        }
        .buttonStyle(.plain)
        .disabled(model.isRunning)
        .opacity(model.isRunning ? 0.5 : 1)
    }

    private var photoPicker: some View {
        PhotosPicker(selection: $photoItems, maxSelectionCount: 1, matching: .images) {
            entryLabel(title: "从相册选择", systemImage: "photo.on.rectangle")
        }
        // 系统选图面板一弹出，用户就在挑图；这段时间正好把阶段一装回来，
        // 选完图时框图模型通常已经就绪，直接进下一步。
        .simultaneousGesture(TapGesture().onEnded { beginScanStage() })
        .disabled(model.isRunning)
    }

    private var fileButton: some View {
        Button {
            beginScanStage()
            showFileImporter = true
        } label: {
            entryLabel(title: "从文件选择", systemImage: "folder")
        }
        .buttonStyle(.plain)
        .disabled(model.isRunning)
    }

    private func entryLabel(title: String, systemImage: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
            Text(title).font(.subheadline.weight(.medium))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - 结果列表

    private var itemList: some View {
        VStack(spacing: 12) {
            ForEach(model.items) { item in
                if case .done(let output) = item.status {
                    NavigationLink {
                        PageDetailView(output: output)
                    } label: {
                        itemRow(item)
                    }
                    .buttonStyle(.plain)
                } else {
                    itemRow(item)
                }
            }
        }
    }

    private func itemRow(_ item: RecognizeViewModel.Item) -> some View {
        HStack(spacing: 12) {
            Image(uiImage: item.thumbnail)
                .resizable()
                .scaledToFill()
                .frame(width: 56, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 4) {
                Text(title(for: item.status))
                    .font(.subheadline.weight(.medium))
                Text(detail(for: item.status))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            switch item.status {
            case .preparing:
                ProgressView().frame(width: 20, height: 20)
            case .pending:
                Image(systemName: "clock").foregroundStyle(.secondary)
            case .running(let done, let total):
                ProgressView(value: total > 0 ? Double(done) / Double(total) : 0)
                    .frame(width: 44)
            case .done:
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            case .failed:
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private func title(for status: RecognizeViewModel.Status) -> String {
        switch status {
        case .preparing: return "准备识别"
        case .pending: return "等待识别"
        case .running: return "识别中…"
        case .done: return "识别完成"
        case .failed: return "识别失败"
        }
    }

    private func detail(for status: RecognizeViewModel.Status) -> String {
        switch status {
        case .preparing:
            // 这一段是「阶段二模型正在装载」，不是排队；「排队中」留给将来多图批量识别。
            return "加载识别器中"
        case .pending:
            return "排队中"
        case .running(let done, let total):
            return total > 0 ? "已处理 \(done)/\(total) 个版面块" : "正在分析版面…"
        case .done(let output):
            return String(format: "%.1f 秒 · %d 个版面块", output.seconds, output.blocks.count)
        case .failed(let message):
            return message
        }
    }

    // MARK: - 输入

    @MainActor
    private func loadPhotos(_ selections: [PhotosPickerItem]) {
        guard !selections.isEmpty else { return }
        // 兜底：即使点选图时的手势没触发，读图这一刻也要把阶段一装起来。
        beginScanStage()
        VLOCRLogging.note("扫描：开始读取相册图片（\(selections.count) 张）")
        Task {
            var images: [UIImage] = []
            for item in selections {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let image = UIImage(data: data) {
                    images.append(image)
                }
            }
            photoItems = []
            if let image = images.first {
                scanImage = image
                showScan = true
            } else {
                VLOCRLogging.note("扫描：相册图片无法读取", level: .warn)
                model.errorMessage = "选中的图片无法读取。"
            }
        }
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            model.errorMessage = "文件选择失败：\(error.localizedDescription)"
        case .success(let urls):
            guard !urls.isEmpty else { return }
            VLOCRLogging.note("扫描：开始读取文件图片（\(urls.count) 张）")
            Task {
                var images: [UIImage] = []
                for url in urls {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer {
                        if scoped { url.stopAccessingSecurityScopedResource() }
                    }
                    if let data = try? Data(contentsOf: url), let image = UIImage(data: data) {
                        images.append(image)
                    }
                }
                if let image = images.first {
                    scanImage = image
                    showScan = true
                } else {
                    model.errorMessage = "选中的文件不是可识别的图片。"
                }
            }
        }
    }
}
