//
//  RootView.swift
//  底部导航、扫描流程入口，以及「识别 / 翻译」两条互斥队列的启停。
//
//  两条队列同一时刻只跑一条：另一条保持「暂停中」（队列意图留在页上），
//  首页导航上方的黄色横幅负责把它们接回来 —— 恢复一条会自动暂停另一条。
//

import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct RootView: View {
    @EnvironmentObject private var store: ModelStore
    /// 阶段模型的唯一生命周期入口：只表达「现在要用哪个阶段」。
    @EnvironmentObject private var stages: ModelStageDirector
    @StateObject private var library = ProjectLibrary()

    private enum Tab { case recognize, projects, settings }

    /// 被「添加材料」拦下来的导入请求：用户确认暂停当前任务后再执行。
    private struct PendingImport {
        let source: ProjectImport.Source
        let target: UUID?
    }

    @State private var tab: Tab = .recognize
    @State private var projectPath: [UUID] = []
    @State private var focusedProject: UUID?
    @State private var focusedPage: UUID?
    @State private var addTarget: UUID?
    @State private var showAdd = false
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var importRequest: ProjectImport?
    @State private var importedDestination: (projectID: UUID, pageID: UUID)?
    @State private var preparingScan = false
    @State private var appendToActiveProject = false
    @State private var didLaunch = false
    @State private var pendingImport: PendingImport?
    /// 非 nil 时弹「当前识别/翻译任务正在进行中」确认框。
    @State private var busyTask: ProjectQueueTask?

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack {
                RecognizeView(takePhoto: { beginImport(.camera, target: nil) },
                              selectPhotos: { addTarget = nil; showPhotos = true },
                              selectFiles: { addTarget = nil; showFiles = true },
                              openProject: { openProject($0) })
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
                                          library.enqueue(id, reprocess: reprocess)
                                          startRecognition()
                                      },
                                      startTranslation: {
                                          guard library.enqueueTranslation(id, target: store.translationTargetLanguage) else { return }
                                          startTranslation()
                                      },
                                      addMaterial: { chooseSource(for: id) })
                }
            }
            .tabItem { Label("项目", systemImage: "folder") }
            .tag(Tab.projects)

            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape") }
                .tag(Tab.settings)
        }
        .environmentObject(library)
        .confirmationDialog("添加材料", isPresented: $showAdd, titleVisibility: .visible) {
            Button("拍照识别") { beginImport(.camera, target: addTarget) }
            Button("从相册中添加") { showPhotos = true }
            Button("取消", role: .cancel) {}
        }
        .photosPicker(isPresented: $showPhotos, selection: $photoItems, maxSelectionCount: nil,
                      selectionBehavior: .ordered, matching: .images)
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            photoItems = []
            beginImport(.photos(items), target: addTarget)
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.image], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                if !urls.isEmpty { beginImport(.files(urls), target: nil) }
            case .failure(let error):
                library.errorMessage = "无法打开所选文件，请重新选择。"
                VLOCRLogging.note("扫描：文件选择失败，\(error.localizedDescription)", level: .warn)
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
            ProjectImportView(request: request, paths: ScanModelPaths(store: store)) { projectID, pageID in
                if let projectID, let pageID { importedDestination = (projectID, pageID) }
                importRequest = nil
            }
            .environmentObject(library)
            .environmentObject(stages.scan)
        }
        .overlay {
            if preparingScan {
                FullScreenStage(background: .black.opacity(0.45)) {
                    ProgressView("正在准备扫描…").tint(.white).foregroundStyle(.white)
                }
            }
        }
        .alert(busyTask?.runningTitle ?? "", isPresented: Binding(get: { busyTask != nil }, set: {
            if !$0 { busyTask = nil; pendingImport = nil }
        })) {
            Button("暂停并添加") { startPendingImport() }
            Button("取消", role: .cancel) {
                busyTask = nil
                pendingImport = nil
            }
        } message: {
            Text("添加材料会暂停当前任务，材料处理完后可以在首页继续。")
        }
        .alert("项目", isPresented: Binding(get: { library.errorMessage != nil }, set: {
            if !$0 { library.errorMessage = nil }
        })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(library.errorMessage ?? "")
        }
        .task {
            guard !didLaunch else { return }
            didLaunch = true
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

    private func openProject(_ id: UUID, page: UUID? = nil) {
        focusedProject = id
        focusedPage = page
        projectPath = [id]
        tab = .projects
    }

    private func chooseSource(for id: UUID?) {
        addTarget = id
        appendToActiveProject = id.flatMap { library.project($0)?.hasQueuedPages } ?? false
        showAdd = true
    }

    // MARK: - 导入

    /// 识别按钮 / 相册 / 文件的统一入口。
    ///
    /// 阶段一（拍摄与图像处理）活跃时直接进流程；否则说明阶段二或阶段三正占着内存，
    /// 先明确告知用户「当前哪个任务在进行、添加材料会暂停它」，确认后再让位。
    private func beginImport(_ source: ProjectImport.Source, target: UUID?) {
        guard !preparingScan, importRequest == nil else { return }
        if let task = library.activeTask {
            pendingImport = PendingImport(source: source, target: target)
            busyTask = task
            return
        }
        performImport(source, target: target)
    }

    private func startPendingImport() {
        guard let request = pendingImport else { return }
        pendingImport = nil
        busyTask = nil
        performImport(source: request.source, target: request.target)
    }

    private func performImport(_ source: ProjectImport.Source, target: UUID?) {
        guard !preparingScan, importRequest == nil else { return }
        let enqueue = target != nil && appendToActiveProject
        preparingScan = true
        library.beginScan()
        Task {
            await library.pauseActiveTask()
            // 切到阶段一（顺带卸掉阶段二/三）；框图模型留给相机页自己按需等。
            let paths = await stages.beginScanning()
            if case .camera = source, paths.frameMode == .docaligner {
                await stages.scan.load([.frame], paths: paths)
            }
            importRequest = ProjectImport(projectID: target, enqueue: enqueue, source: source)
            preparingScan = false
        }
    }

    /// 导入结束后：新材料要识别就先跑识别；否则把之前被暂停的翻译接回来。
    private func resumeAfterImport() {
        if library.hasQueuedPages {
            startRecognition()
        } else if library.hasQueuedTranslations {
            startTranslation()
        }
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
    RootView()
        .environmentObject(store)
        .environmentObject(ModelStageDirector(store: store))
}
