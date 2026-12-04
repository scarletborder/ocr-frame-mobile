//
//  RootView.swift
//  底部导航与扫描流程共用的项目入口。
//

import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct RootView: View {
    @EnvironmentObject private var store: ModelStore
    @EnvironmentObject private var host: EngineHost
    @EnvironmentObject private var scanModels: ScanModelHost
    @StateObject private var library = ProjectLibrary()

    private enum Tab { case recognize, projects, settings }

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

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack {
                RecognizeView(takePhoto: { beginImport(.camera, target: nil) },
                              selectPhotos: { addTarget = nil; showPhotos = true },
                              selectFiles: { addTarget = nil; showFiles = true },
                              openProject: { openProject($0) })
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
                                          resumeQueue()
                                      }, addMaterial: { chooseSource(for: id) })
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
            resumeQueue()
        }) { request in
            ProjectImportView(request: request, paths: ScanModelPaths(store: store)) { projectID, pageID in
                if let projectID, let pageID { importedDestination = (projectID, pageID) }
                importRequest = nil
            }
            .environmentObject(library)
            .environmentObject(scanModels)
        }
        .overlay {
            if preparingScan {
                FullScreenStage(background: .black.opacity(0.45)) {
                    ProgressView("正在准备扫描…").tint(.white).foregroundStyle(.white)
                }
            }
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
            if library.hasQueuedPages { resumeQueue() }
            else if !preparingScan { await scanModels.loadStageOneForLaunch(store: store) }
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

    private func beginImport(_ source: ProjectImport.Source, target: UUID?) {
        guard !preparingScan, importRequest == nil else { return }
        let enqueue = target != nil && appendToActiveProject
        preparingScan = true
        library.beginScan()
        Task {
            await library.waitForRecognitionToYield()
            await host.unloadStageTwo()
            let paths = ScanModelPaths(store: store)
            scanModels.loadStageOneInBackground(paths: paths)
            if case .camera = source, paths.frameMode == .docaligner {
                await scanModels.loadStageOne([.frame], paths: paths)
            }
            importRequest = ProjectImport(projectID: target, enqueue: enqueue, source: source)
            preparingScan = false
        }
    }

    private func resumeQueue() {
        library.resumeQueue(store: store, host: host, scanModels: scanModels)
    }
}

#Preview {
    RootView()
        .environmentObject(ModelStore())
        .environmentObject(EngineHost())
        .environmentObject(ScanModelHost())
}
