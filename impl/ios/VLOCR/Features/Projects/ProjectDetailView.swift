import SwiftUI
import UIKit

struct ProjectDetailView: View {
    @EnvironmentObject private var library: ProjectLibrary
    @EnvironmentObject private var store: ModelStore

    let projectID: UUID
    let focusedPage: UUID?
    let startRecognition: (Bool) -> Void
    let startTranslation: () -> Void
    /// 队列已被暂停时（被另一条任务挤下 / 被导入让位）直接在这里接回来。
    let resumeRecognition: () -> Void
    let resumeTranslation: () -> Void
    /// 识别中 / 翻译中时让当前任务让位（做完手头这一页就停，队列意图留在页上）。
    let pauseTask: () -> Void
    let addMaterial: () -> Void

    @State private var showReprocess = false
    @State private var openPage: LocalProjectPage?
    @State private var showMore = false
    @State private var showRename = false
    @State private var renameText = ""
    @State private var showExport = false
    @State private var showScanSettings = false
    @State private var showDelete = false
    let onDelete: () -> Void

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 2)

    var body: some View {
        if let project = library.project(projectID) {
            detailContent(project)
        }
    }

    /// 滚动区与一堆弹层拆成独立方法：Release(-O) 下 SwiftUI 类型检查器对单个超长
    /// body 表达式会超时（"unable to type-check this expression in reasonable time"）。
    /// 每段各自返回 `some View`，调用点只看到不透明类型，检查复杂度随之降下来。
    private func detailContent(_ project: LocalProject) -> some View {
        scrollArea(project)
            .background(Color(.systemGroupedBackground))
            .safeAreaInset(edge: .bottom, spacing: 0) { ProjectAddButton(action: addMaterial) }
            .navigationTitle("项目详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showMore = true } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("更多")
                }
            }
            .confirmationDialog("更多", isPresented: $showMore, titleVisibility: .visible) {
                moreActions(project)
            }
            .alert("修改项目名称", isPresented: $showRename) {
                TextField("项目名称", text: $renameText)
                Button("保存") { _ = library.rename(projectID, to: renameText) }
                Button("取消", role: .cancel) {}
            }
            .confirmationDialog("删除本项目？", isPresented: $showDelete, titleVisibility: .visible) {
                deleteActions
            } message: {
                Text("材料和识别结果会从设备上删除，此操作不可撤销。")
            }
            .sheet(isPresented: $showExport) {
                ProjectExportView(projectID: projectID)
                    .environmentObject(library)
            }
            .sheet(isPresented: $showScanSettings) {
                ProjectScanSettingsView(projectID: projectID)
                    .environmentObject(library)
            }
            .confirmationDialog("此项目部分材料已经处理，对他们怎么做？",
                                isPresented: $showReprocess, titleVisibility: .visible) {
                reprocessActions(project)
            }
            .sheet(item: $openPage) { page in
                NavigationStack {
                    StoredProjectPageView(projectID: projectID, pageID: page.id)
                }
            }
    }

    private func scrollArea(_ project: LocalProject) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    summary(project)
                    actions(project)
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(project.pages) { page in
                            Button { openPage = page } label: {
                                ProjectPageTile(page: page, assets: library.assets(projectID: projectID, pageID: page.id))
                            }
                            .buttonStyle(.plain)
                            .id(page.id)
                        }
                        addTile
                    }
                }
                .padding(16)
            }
            .task(id: focusedPage) {
                guard let focusedPage else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                withAnimation { proxy.scrollTo(focusedPage, anchor: .bottom) }
            }
        }
    }

    @ViewBuilder
    private func moreActions(_ project: LocalProject) -> some View {
        Button("修改项目名称") { renameText = project.name; showRename = true }
        Button("导出") { showExport = true }
        Button("识别设置") { showScanSettings = true }
        Button("删除本项目", role: .destructive) { showDelete = true }
        Button("取消", role: .cancel) {}
    }

    @ViewBuilder
    private var deleteActions: some View {
        Button("删除", role: .destructive) {
            library.remove([projectID])
            onDelete()
        }
        Button("取消", role: .cancel) {}
    }

    @ViewBuilder
    private func reprocessActions(_ project: LocalProject) -> some View {
        Button("仅处理新材料") { startRecognition(false) }
            .disabled(project.donePageCount == project.pageCount)
        Button("重新处理", role: .destructive) { startRecognition(true) }
        Button("取消", role: .cancel) {}
    }

    private func summary(_ project: LocalProject) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(project.name)
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            HStack {
                Text(project.pageCountLabel(translationTarget: store.translationTargetCode))
                    .foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                ProjectStatusLabel(project: project,
                                   target: store.translationTargetCode,
                                   activeTask: library.activeTask)
            }
            Divider()
            LabeledContent("创建时间", value: project.createdAt.formatted(date: .abbreviated, time: .shortened))
            LabeledContent("更新时间", value: project.updatedAt.formatted(date: .abbreviated, time: .shortened))
            LabeledContent("翻译目标", value: store.translationTargetLanguage.name)
        }
    }

    private func actions(_ project: LocalProject) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // 两个入口同一行、各占一半宽度。
            HStack(spacing: 8) {
                recognitionButton(project)
                translationButton(project)
            }

            Text(translationHint(project))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)

            ProjectProgressSection(project: project,
                                   target: store.translationTargetCode,
                                   activeTask: library.activeTask,
                                   pause: pauseTask)
        }
    }

    @ViewBuilder
    private func recognitionButton(_ project: LocalProject) -> some View {
        if project.hasQueuedPages, library.activeTask != .recognize {
            // 队列被另一条任务挤下或被导入让位：在这里就能接回来，不必回首页找横幅。
            Button(action: resumeRecognition) {
                Label("继续识别", systemImage: "play.circle").frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.borderedProminent)
        } else {
            Button {
                if project.donePageCount > 0 { showReprocess = true }
                else { startRecognition(false) }
            } label: {
                Label("开始识别", systemImage: "viewfinder").frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.borderedProminent)
            .disabled(project.hasQueuedPages || project.pages.isEmpty)
        }
    }

    @ViewBuilder
    private func translationButton(_ project: LocalProject) -> some View {
        if project.hasQueuedTranslations, library.activeTask != .translate {
            Button(action: resumeTranslation) {
                Label("继续翻译", systemImage: "play.circle").frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.bordered)
        } else {
            Button(action: startTranslation) {
                Label(project.hasQueuedTranslations ? "翻译中…" : "开始翻译",
                      systemImage: "character.bubble")
                    .frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.bordered)
            .disabled(!canTranslate(project))
        }
    }

    private func canTranslate(_ project: LocalProject) -> Bool {
        store.translationURL != nil
            && project.donePageCount > 0
            && !project.hasQueuedPages
            && !project.hasQueuedTranslations
            // 换目标语言后旧译文不算数：必须允许重译，否则按钮会被永久焊死。
            && project.needsTranslation(target: store.translationTargetCode)
    }

    private func translationHint(_ project: LocalProject) -> String {
        if store.translationURL == nil {
            return "尚未选择翻译模型：请到「设置 → 模型文件 → 翻译」选择 Hy-MT 系列 .gguf。"
        }
        if project.donePageCount == 0 {
            return "先完成识别，再开始翻译。"
        }
        let target = store.translationTargetCode
        if project.translationSummary(target: target).isComplete {
            return "已按「\(store.translationTargetLanguage.name)」译完全部页面。"
        }
        // 文案只说页上**实际记录**的语言，不用当前设置冒充。
        if let recorded = project.recordedTranslationTargets.first(where: { $0 != target }) {
            let name = TranslationLanguage.language(code: recorded)?.name ?? recorded
            return "已有「\(name)」译文；当前目标是「\(store.translationTargetLanguage.name)」，开始翻译会覆盖旧译文。"
        }
        return "翻译会暂停识别任务并卸载识别模型；目标语言在「设置 → 翻译设置」里修改。"
    }

    private var addTile: some View {
        Button(action: addMaterial) {
            Image(systemName: "plus")
                .font(.title2)
                .frame(maxWidth: .infinity, minHeight: 162)
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.secondary, style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("添加一页")
    }
}

/// 提示文案下方的进度条：显示本项目识别或翻译的 x/y 页；该队列正在跑时可以暂停。
private struct ProjectProgressSection: View {
    let project: LocalProject
    /// 当前翻译目标语言 code（翻译进度的分子分母都按它算）。
    let target: String
    /// 队列实际在跑的任务；nil 表示没有任何任务在跑。
    let activeTask: ProjectQueueTask?
    let pause: () -> Void

    /// 展示哪条队列的进度：优先排队中的那条；都没排队时退回识别进度。
    private var task: ProjectQueueTask {
        if project.hasQueuedPages { return .recognize }
        if project.hasQueuedTranslations { return .translate }
        return .recognize
    }

    private var queued: Bool { project.hasQueuedPages || project.hasQueuedTranslations }

    /// 只有本项目的这条队列真的在跑，暂停才有意义。
    private var running: Bool { queued && activeTask == task }

    private var counts: (done: Int, total: Int) {
        switch task {
        case .recognize:
            return (project.donePageCount, project.pageCount)
        case .translate:
            let summary = project.translationSummary(target: target)
            return (summary.translated, summary.translatable)
        }
    }

    private var title: String {
        let name = task == .recognize ? "识别" : "翻译"
        if running { return "\(name)中" }
        if queued { return "\(name)已暂停" }
        return "\(name)进度"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("\(title) \(counts.done)/\(counts.total) 页")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if running {
                    Button(action: pause) {
                        Label("暂停", systemImage: "pause.circle")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityHint("做完手头这一页后停下，可随时继续")
                }
            }
            ProgressView(value: Double(counts.done), total: Double(max(counts.total, 1)))
                .progressViewStyle(.linear)
                .tint(running ? .blue : .accentColor)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ProjectPageTile: View {
    let page: LocalProjectPage
    let assets: ProjectPageAssets

    @State private var thumbnail: UIImage?

    var body: some View {
        VStack(spacing: 5) {
            Color(.secondarySystemGroupedBackground)
                .overlay {
                    if let thumbnail { Image(uiImage: thumbnail).resizable().scaledToFit() }
                    else { Image(systemName: "doc").foregroundStyle(.secondary) }
                }
                .frame(height: 134)
                .clipped()
            HStack(spacing: 4) {
                Text("第 \(page.pageIndex) 页").font(.caption)
                Spacer(minLength: 0)
                if page.translationStatus == .failed {
                    Image(systemName: "character.bubble").foregroundStyle(.orange)
                        .accessibilityLabel("翻译失败")
                } else if page.translationStatus == .done {
                    Image(systemName: "character.bubble.fill").foregroundStyle(.blue)
                        .accessibilityLabel("已翻译")
                }
                if page.status == .failed {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(.red)
                        .accessibilityLabel("识别失败")
                } else if page.status == .done {
                    Image(systemName: "checkmark.circle").foregroundStyle(.green)
                        .accessibilityLabel("已识别")
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 5)
        }
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: assets.thumbnailURL) {
            let url = assets.thumbnailURL
            thumbnail = await Task.detached(priority: .utility) { UIImage(contentsOfFile: url.path) }.value
        }
        .accessibilityElement(children: .combine)
    }
}

private struct StoredProjectPageView: View {
    @EnvironmentObject private var library: ProjectLibrary
    @Environment(\.dismiss) private var dismiss

    let projectID: UUID
    let pageID: UUID

    @State private var image: UIImage?
    @State private var output: PageOutput?
    @State private var translation: PageTranslation?
    @State private var loadFailed = false

    private var page: LocalProjectPage? {
        library.project(projectID)?.pages.first { $0.id == pageID }
    }

    var body: some View {
        Group {
            if let output {
                PageDetailView(output: output, translation: translation)
            } else if let image, let page {
                ScrollView {
                    VStack(spacing: 12) {
                        Image(uiImage: image).resizable().scaledToFit()
                            .accessibilityLabel("第 \(page.pageIndex) 页")
                        if let error = page.error {
                            Text(error).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .padding(16)
                }
                .navigationTitle("第 \(page.pageIndex) 页")
            } else if loadFailed {
                ContentUnavailableView("无法打开页面", systemImage: "exclamationmark.circle")
            } else {
                ProgressView()
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .topBarLeading) { Button("关闭") { dismiss() } } }
        .task(id: page?.translationStatus) {
            output = nil
            translation = nil
            loadFailed = false
            guard let page else { loadFailed = true; return }
            let assets = library.assets(projectID: projectID, pageID: pageID)
            do {
                if page.status == .done {
                    let loaded = try await Task.detached(priority: .userInitiated) {
                        (try assets.result(), try? assets.translation())
                    }.value
                    if !Task.isCancelled {
                        output = loaded.0
                        translation = loaded.1
                    }
                } else {
                    let original = try await Task.detached(priority: .userInitiated) { try assets.original() }.value
                    if !Task.isCancelled { image = original }
                }
            } catch {
                if !Task.isCancelled { loadFailed = true; image = nil }
            }
        }
    }
}
