//
//  RootView.swift
//  底部导航、扫描流程入口，以及「识别 / 翻译」两条互斥队列的启停。
//
//  两条队列同一时刻只跑一条：另一条保持「暂停中」（队列意图留在页上），
//  首页导航上方的黄色横幅与项目详情页的「继续」按钮负责把它们接回来 ——
//  恢复一条会自动暂停另一条。
//

import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct RootView: View {
    @EnvironmentObject private var store: ModelStore
    /// 阶段模型的唯一生命周期入口：只表达「现在要用哪个阶段」。
    @EnvironmentObject private var stages: ModelStageDirector
    @EnvironmentObject private var library: ProjectLibrary
    @EnvironmentObject private var backgroundQueue: BackgroundQueue
    @EnvironmentObject private var quickTranslate: QuickTranslateCoordinator
    @Environment(\.scenePhase) private var scenePhase

    private enum Tab { case recognize, projects, settings }

    /// 被「添加材料」拦下来的导入请求：用户确认暂停当前任务后再执行。
    private struct PendingImport {
        let source: ProjectImport.Source
        let origin: ProjectOrigin
        let target: UUID?
    }

    /// 单一弹窗通道：任务占用提示与项目错误共用一个 alert，避免两个 `.alert` 互相顶掉。
    private struct RootAlert: Identifiable {
        enum Kind {
            case busy(ProjectQueueTask)
            case error(String)
            case quickPreviewEmpty
        }
        let id = UUID()
        let kind: Kind
    }

    @State private var tab: Tab = .recognize
    @State private var projectPath: [UUID] = []
    @State private var focusedProject: UUID?
    @State private var focusedPage: UUID?
    @State private var addTarget: UUID?
    @State private var showAdd = false
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var showPDF = false
    /// 首页向下滑动后滑入的完整最近项目列表（盖住导航栏与底栏）。
    @State private var showingAllProjects = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var importRequest: ProjectImport?
    @State private var importedDestination: (projectID: UUID, pageID: UUID)?
    @State private var preparingScan = false
    @State private var didLaunch = false
    @State private var pendingImport: PendingImport?
    @State private var alert: RootAlert?
    /// 导入前被打断的是哪条队列：结束后优先把它接回来，而不是固定「先识别」。
    @State private var interruptedTask: ProjectQueueTask?
    /// 系统分享进入的待导入 id 与传输方式（App Group / 剪贴板）。
    @State private var pendingShareID: String?
    @State private var pendingShareTransport: ShareInbox.Transport?
    @State private var processingShare = false

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack {
                RecognizeView(takePhoto: { beginImport(.camera, origin: .camera, target: nil) },
                              selectPhotos: { addTarget = nil; showPhotos = true },
                              selectFiles: { addTarget = nil; showFiles = true },
                              selectPDF: { showPDF = true },
                              openProject: { openProject($0) },
                              showingAllProjects: $showingAllProjects)
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        PausedTaskBanner(recognitionPaused: library.isRecognitionPaused,
                                         translationPaused: library.isTranslationPaused,
                                         resumeRecognition: { startRecognition() },
                                         resumeTranslation: { startTranslation() })
                    }
            }
            .tabItem { Label("识别", systemImage: "camera.viewfinder") }
            .tag(Tab.recognize)

            NavigationStack(path: $projectPath) {
                ProjectsView(focusedProject: focusedProject, openProject: { openProject($0) },
                             addProject: { chooseSource(for: nil) })
                .navigationDestination(for: UUID.self) { id in
                    ProjectDetailView(projectID: id, focusedPage: focusedPage,
                                      startRecognition: { reprocess in
                                          // 入队失败（没有可处理的页）就不要顺手把全局队列拉起来。
                                          guard library.enqueue(id, reprocess: reprocess) else { return }
                                          startRecognition()
                                      },
                                      startTranslation: {
                                          guard library.enqueueTranslation(id, target: store.translationTargetLanguage) else { return }
                                          startTranslation()
                                      },
                                      resumeRecognition: { startRecognition() },
                                      resumeTranslation: { startTranslation() },
                                      pauseTask: { Task { await library.pauseActiveTask() } },
                                      addMaterial: { chooseSource(for: id) },
                                      onDelete: { projectPath = [] })
                }
            }
            .tabItem { Label("项目", systemImage: "folder") }
            .tag(Tab.projects)

            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape") }
                .tag(Tab.settings)
        }
        // 首页「下滑」滑入的完整最近项目列表：盖在整个 TabView 之上（导航栏与底栏都被遮住）。
        // 首页在上、列表在下，所以列表从下方滑入；列表页「上滑」时再向下滑回去。
        .overlay {
            if showingAllProjects {
                RecentProjectsPage(openProject: { id in
                                       showingAllProjects = false
                                       openProject(id)
                                   },
                                   close: { withAnimation(.snappy) { showingAllProjects = false } })
                    .transition(.move(edge: .bottom))
            }
        }
        .confirmationDialog("添加材料", isPresented: $showAdd, titleVisibility: .visible) {
            Button("拍照识别") { beginImport(.camera, origin: .camera, target: addTarget) }
            Button("从相册中添加") { showPhotos = true }
            if addTarget == nil {
            // 新建空白项目的输入框在「项目」页的 + 菜单里；这里只保留添加材料。
            }
            Button("取消", role: .cancel) {}
        }
        .photosPicker(isPresented: $showPhotos, selection: $photoItems, maxSelectionCount: nil,
                      selectionBehavior: .ordered, matching: .images)
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            photoItems = []
            beginImport(.photos(items), origin: .imageUpload, target: addTarget)
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.image], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                if !urls.isEmpty {
                    beginImport(.files(urls), origin: .imageUpload, target: nil)
                }
            case .failure(let error):
                library.errorMessage = "无法打开所选文件，请重新选择。"
                VLOCRLogging.note("扫描：文件选择失败，\(error.localizedDescription)", level: .warn)
            }
        }
        .fileImporter(isPresented: $showPDF, allowedContentTypes: [.pdf], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                importPDF(url: url)
            case .failure:
                library.errorMessage = "无法打开所选 PDF，请重新选择。"
            }
        }
        .fullScreenCover(item: $importRequest, onDismiss: {
            library.endScan()
            if let destination = importedDestination {
                openProject(destination.projectID, page: destination.pageID)
                importedDestination = nil
            }
            resumeAfterImport()
        }) { request in
            ProjectImportView(request: request, paths: ScanModelPaths(store: store),
                              projectSettings: request.projectID.flatMap { library.project($0)?.scanSettings }) { projectID, pageID, cancelled in
                if !cancelled, let projectID, let pageID { importedDestination = (projectID, pageID) }
                importRequest = nil
            }
            // 显式再注入一次：全屏 cover 的环境继承在个别 iOS 版本上不稳，缺环境对象会 fatalError。
            .environmentObject(library)
            .environmentObject(stages.scan)
        }
        .fullScreenCover(item: $quickTranslate.pendingRequest, onDismiss: {
            quickTranslate.dismiss()
        }) { request in
            QuickTranslateView(request: request, onClose: {
                quickTranslate.dismiss()
            })
            .environmentObject(store)
            .environmentObject(stages)
            .environmentObject(library)
        }
        .overlay {
            if !library.isLoaded {
                ZStack {
                    Color(.systemBackground).ignoresSafeArea()
                    ProgressView("正在读取项目…")
                }
            } else if preparingScan {
                FullScreenStage(background: .black.opacity(0.45)) {
                    ProgressView("正在准备扫描…").tint(.white).foregroundStyle(.white)
                }
            }
        }
        .alert(alertTitle, isPresented: Binding(get: { alert != nil }, set: { if !$0 { alert = nil } }),
               presenting: alert) { item in
            switch item.kind {
            case .busy:
                Button("暂停并添加") {
                    alert = nil
                    startPendingImport()
                }
                Button("取消", role: .cancel) {
                    alert = nil
                    pendingImport = nil
                }
            case .error:
                Button("好", role: .cancel) {
                    alert = nil
                    library.errorMessage = nil
                }
            case .quickPreviewEmpty:
                Button("好", role: .cancel) {
                    alert = nil
                }
            }
        } message: { item in
            switch item.kind {
            case .busy:
                Text("添加材料会暂停当前任务，材料处理完后可以在首页继续。")
            case .error(let message):
                Text(message)
            case .quickPreviewEmpty:
                Text("还没有屏幕翻译结果，请先运行一次「一键屏幕翻译」。")
            }
        }
        .onChange(of: library.errorMessage) { _, message in
            guard let message else { return }
            alert = RootAlert(kind: .error(message))
        }
        .onChange(of: scenePhase) { _, phase in
            // 切后台前申请一次后台处理机会：有排队任务时系统会在合适时机唤醒我们继续跑。
            if phase == .background { backgroundQueue.scheduleIfNeeded() }
            if phase == .active { Task { await quickTranslate.loadPendingIfNeeded() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .vlocrShowProjectsTab)) { _ in
            tab = .projects
        }
        .onReceive(NotificationCenter.default.publisher(for: .quickTranslatePending)) { _ in
            Task { await quickTranslate.loadPendingIfNeeded() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .quickTranslateOpenPreview)) { _ in
            Task { await quickTranslate.loadPendingIfNeeded() }
        }
        .onChange(of: quickTranslate.previewUnavailable) { _, unavailable in
            guard unavailable else { return }
            if alert == nil {
                alert = RootAlert(kind: .quickPreviewEmpty)
            }
            quickTranslate.previewUnavailable = false
        }
        .onOpenURL { url in
            guard let id = ShareInbox.shareID(from: url) else { return }
            pendingShareID = id
            pendingShareTransport = ShareInbox.transport(from: url)
            Task { await processPendingShare() }
        }
        .task {
            guard !didLaunch else { return }
            didLaunch = true
            await quickTranslate.loadPendingIfNeeded()
            await library.load()
            if ShareInbox.hasPending() || pendingShareID != nil {
                await processPendingShare()
                return
            }
            if library.hasQueuedPages {
                await library.startRecognition(stages: stages)
            } else if library.hasQueuedTranslations {
                await library.startTranslation(stages: stages,
                                               language: store.translationTargetLanguage)
            } else {
                await stages.warmUpOnLaunch()
            }
        }
    }

    private var alertTitle: String {
        guard let kind = alert?.kind else { return "" }
        switch kind {
        case .busy(let task):
            return task.runningTitle
        case .quickPreviewEmpty:
            return "屏幕翻译预览"
        case .error:
            return "项目"
        }
    }

    private func openProject(_ id: UUID, page: UUID? = nil) {
        focusedProject = id
        focusedPage = page
        projectPath = [id]
        tab = .projects
    }

    private func chooseSource(for id: UUID?) {
        addTarget = id
        showAdd = true
    }

    // MARK: - 导入

    /// 识别按钮 / 相册 / 文件的统一入口。
    ///
    /// 阶段一（拍摄与图像处理）活跃时直接进流程；否则说明阶段二或阶段三正占着内存，
    /// 先明确告知用户「当前哪个任务在进行、添加材料会暂停它」，确认后再让位。
    private func beginImport(_ source: ProjectImport.Source, origin: ProjectOrigin, target: UUID?) {
        guard !preparingScan, importRequest == nil else { return }
        if let task = library.activeTask {
            pendingImport = PendingImport(source: source, origin: origin, target: target)
            alert = RootAlert(kind: .busy(task))
            return
        }
        performImport(source, origin: origin, target: target)
    }

    private func startPendingImport() {
        guard let request = pendingImport else { return }
        pendingImport = nil
        performImport(request.source, origin: request.origin, target: request.target)
    }

    private func performImport(_ source: ProjectImport.Source, origin: ProjectOrigin, target: UUID?) {
        guard !preparingScan, importRequest == nil else { return }
        preparingScan = true
        library.beginScan()
        interruptedTask = library.activeTask
        Task {
            await library.pauseActiveTask()
            // 切到阶段一（顺带卸掉阶段二/三）；检测模型留给相机页自己按需等。
            let paths = await stages.beginScanning()
            if case .camera = source, paths.frameMode.requiresModelFile {
                await stages.scan.load([.frame], paths: paths)
            }
            // 材料入库但**不入队**：增强结果采纳后进入项目页，识别只能由用户手动开启
            // （项目详情「开始识别」/「继续识别」或首页横幅），不在这里替用户开跑。
            importRequest = ProjectImport(projectID: target, enqueue: false, source: source, origin: origin)
            preparingScan = false
        }
    }

    // MARK: - PDF / 分享导入

    private func importPDF(url: URL) {
        Task {
            do {
                let data = try await Task.detached(priority: .userInitiated) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    return try Data(contentsOf: url)
                }.value
                let pages = try await Task.detached(priority: .userInitiated) {
                    try PDFImport.render(data: data)
                }.value
                guard !pages.isEmpty else { throw VLError("PDF 中没有可读取的页面。") }
                await MainActor.run {
                    beginImport(.images(pages),
                                origin: .pdfUpload(originalName: url.lastPathComponent),
                                target: nil)
                }
            } catch {
                await MainActor.run {
                    library.errorMessage = "无法读取所选 PDF：\(error.localizedDescription)"
                }
            }
        }
    }

    /// 处理分享扩展（或 `vlocr://share`）留下的待导入内容。
    private func processPendingShare() async {
        guard !processingShare, library.isLoaded else { return }
        processingShare = true
        defer { processingShare = false }
        let transport = pendingShareTransport
        guard let payload = ShareInbox.take(id: pendingShareID, transport: transport) else {
            let hadPending = pendingShareID != nil || ShareInbox.hasPending()
            pendingShareID = nil
            pendingShareTransport = nil
            if hadPending {
                library.errorMessage = "无法读取分享内容，请重试或从首页选择文件导入。"
            }
            return
        }
        pendingShareID = nil
        pendingShareTransport = nil
        defer { payload.cleanup() }
        do {
            switch payload.kind {
            case .image:
                let images = try await Task.detached(priority: .userInitiated) {
                    try payload.loadImages()
                }.value
                guard !images.isEmpty else { throw VLError("分享的图片无法读取。") }
                beginImport(.images(images),
                            origin: .sharedImage(sourceApp: payload.sourceApp),
                            target: nil)
            case .pdf:
                let pages = try await Task.detached(priority: .userInitiated) {
                    let data = try payload.loadPDFData()
                    return try PDFImport.render(data: data)
                }.value
                guard !pages.isEmpty else { throw VLError("分享的 PDF 没有可读取的页面。") }
                beginImport(.images(pages),
                            origin: .sharedPDF(sourceApp: payload.sourceApp),
                            target: nil)
            }
        } catch {
            library.errorMessage = "无法导入分享内容：\(error.localizedDescription)"
        }
    }

    /// 导入结束后**不自动开识别**：增强结果采纳后进入项目页，识别只能由用户手动开启
    /// （项目详情「开始识别 / 继续识别」或首页横幅），导入被打断的识别队列也留在「暂停中」等用户接回。
    /// 只有被打断的翻译任务仍在这里接回来 —— 翻译不涉及「采纳后自动开跑」的问题。
    private func resumeAfterImport() {
        let interrupted = interruptedTask
        interruptedTask = nil
        guard interrupted == ProjectQueueTask.translate, library.hasQueuedTranslations else { return }
        startTranslation()
    }

    // MARK: - 队列

    private func startRecognition() {
        Task { await library.startRecognition(stages: stages) }
    }

    private func startTranslation() {
        Task {
            await library.startTranslation(stages: stages,
                                           language: store.translationTargetLanguage)
        }
    }
}

/// 首页导航上方的黄色横幅：每有一条暂停的任务就多一行，点哪行就继续哪条。
struct PausedTaskBanner: View {
    let recognitionPaused: Bool
    let translationPaused: Bool
    let resumeRecognition: () -> Void
    let resumeTranslation: () -> Void

    var body: some View {
        if recognitionPaused || translationPaused {
            VStack(spacing: 0) {
                if recognitionPaused {
                    row(ProjectQueueTask.recognize.pausedTitle,
                        systemImage: "viewfinder", action: resumeRecognition)
                }
                if recognitionPaused && translationPaused {
                    Divider().opacity(0.35)
                }
                if translationPaused {
                    row(ProjectQueueTask.translate.pausedTitle,
                        systemImage: "character.bubble", action: resumeTranslation)
                }
            }
            .background(Color.yellow.opacity(0.22))
            .overlay(alignment: .top) { Divider() }
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func row(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.footnote.weight(.semibold))
                Text(title)
                    .font(.footnote.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "play.circle.fill")
                    .font(.body)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("继续该任务，另一条任务会自动暂停")
    }
}

#Preview {
    let store = ModelStore()
    let stages = ModelStageDirector(store: store)
    let library = ProjectLibrary()
    RootView()
        .environmentObject(store)
        .environmentObject(stages)
        .environmentObject(library)
        .environmentObject(BackgroundQueue(library: library, stages: stages, store: store))
        .environmentObject(QuickTranslateCoordinator.shared)
        .environmentObject(ExternalAccountStore.shared)
}
