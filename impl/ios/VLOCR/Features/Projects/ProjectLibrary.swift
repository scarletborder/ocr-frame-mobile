import SwiftUI
import UIKit

/// 会占用常驻模型的两种批量任务。**互斥**：同一时刻最多一个在跑，
/// 另一个保持「暂停中」（队列意图还在，页状态不清），由首页横幅一键继续。
enum ProjectQueueTask: String, Sendable {
    case recognize
    case translate

    var runningTitle: String {
        switch self {
        case .recognize: return "当前识别任务正在进行中"
        case .translate: return "当前翻译任务正在进行中"
        }
    }

    var pausedTitle: String {
        switch self {
        case .recognize: return "当前识别任务暂停中，可以继续"
        case .translate: return "当前翻译任务暂停中，可以继续"
        }
    }
}

@MainActor
final class ProjectLibrary: ObservableObject {

    @Published private(set) var projects: [LocalProject] = []
    @Published var errorMessage: String?
    /// 正在跑的任务；nil 表示没有任务占用模型。
    @Published private(set) var activeTask: ProjectQueueTask?
    /// 扫描流程（阶段一）是否占用中：导入材料期间为 true，此时不启动任何队列。
    @Published private(set) var preparingScan = false

    private let disk: ProjectDisk
    private var worker: Task<Void, Never>?
    /// 让位信号：置 true 后当前 worker 处理完手头这一页就退出。
    private var yielding = false

    init(disk: ProjectDisk = .applicationStorage) {
        self.disk = disk
        do {
            let history = try disk.load()
            projects = history.projects
            if history.unreadableCount > 0 {
                errorMessage = "部分本地项目无法读取或清理。请在设置中查看日志。"
                VLOCRLogging.note("项目：\(history.unreadableCount) 个本地目录无法读取或清理", level: .warn)
            }
        } catch {
            report("无法读取项目列表。", error)
        }
    }

    // MARK: - 查询

    var hasQueuedPages: Bool { projects.contains(where: \.hasQueuedPages) }
    var hasQueuedTranslations: Bool { projects.contains(where: \.hasQueuedTranslations) }

    /// 有剩余识别页但没在跑 = 识别任务暂停中（被导入让位或被翻译任务挤下）。
    var isRecognitionPaused: Bool { activeTask != .recognize && hasQueuedPages }
    /// 有剩余译文但没在跑 = 翻译任务暂停中。
    var isTranslationPaused: Bool { activeTask != .translate && hasQueuedTranslations }
    var hasPausedTasks: Bool { isRecognitionPaused || isTranslationPaused }

    var recentProjects: [LocalProject] {
        projects.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    func project(_ id: UUID) -> LocalProject? { projects.first { $0.id == id } }

    func assets(projectID: UUID, pageID: UUID) -> ProjectPageAssets {
        ProjectPageAssets(folder: disk.pageDirectory(projectID, pageID))
    }

    // MARK: - 导入

    func append(_ image: UIImage, to projectID: UUID?, enqueue: Bool) async throws -> (UUID, UUID) {
        let (original, thumb) = try await Task.detached(priority: .userInitiated) {
            guard let original = image.pngData(),
                  let thumb = ImageTools.thumbnail(image, maxDimension: 360).jpegData(compressionQuality: 0.85) else {
                throw CocoaError(.fileWriteUnknown)
            }
            return (original, thumb)
        }.value
        let now = Date()
        var project: LocalProject
        if let projectID {
            guard let existing = self.project(projectID) else { throw VLError("项目已移除。") }
            project = existing
        } else {
            project = LocalProject(id: UUID(), documentID: UUID(),
                                   name: "扫描 \(now.formatted(date: .abbreviated, time: .shortened))",
                                   createdAt: now, updatedAt: now)
        }
        let page = LocalProjectPage(id: UUID(), pageIndex: (project.pages.last?.pageIndex ?? 0) + 1,
                                    queuedAt: enqueue || project.hasQueuedPages ? now : nil)
        project.pages.append(page)
        project.updatedAt = now
        try disk.append(page, to: project, image: original, thumbnail: thumb)
        publish(project)
        return (project.id, page.id)
    }

    func rename(_ id: UUID, to name: String) -> Bool {
        guard var project = project(id) else { return false }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return false }
        guard project.name != name else { return true }
        project.name = name
        project.updatedAt = Date()
        do { try save(project); return true }
        catch { report("无法重命名项目。", error); return false }
    }

    func remove(_ ids: Set<UUID>) {
        for id in ids {
            guard project(id) != nil else { continue }
            do {
                let removed = try disk.detach(id)
                projects.removeAll { $0.id == id }
                try FileManager.default.removeItem(at: removed)
            } catch {
                let message = project(id) == nil ? "项目已移除，磁盘清理将在下次启动时重试。" : "无法移除项目。"
                report(message, error)
            }
        }
    }

    // MARK: - 入队

    func enqueue(_ id: UUID, reprocess: Bool) {
        guard var project = project(id), !project.hasQueuedPages else { return }
        let now = Date()
        for index in project.pages.indices where reprocess || project.pages[index].status != .done {
            project.pages[index].status = .pending
            project.pages[index].queuedAt = now
            project.pages[index].error = nil
            // 正文会变，旧译文一并作废（文件在识别成功那一页时删）。
            project.pages[index].translationQueuedAt = nil
            project.pages[index].translationStatus = nil
            project.pages[index].translationError = nil
            project.pages[index].translationTarget = nil
        }
        guard project.hasQueuedPages else { return }
        project.updatedAt = now
        do { try save(project) }
        catch { report("无法将项目加入识别队列。", error) }
    }

    /// 把项目里已识别的页加入翻译队列；已是当前目标语言的页跳过。
    @discardableResult
    func enqueueTranslation(_ id: UUID, target: TranslationLanguage) -> Bool {
        guard var project = project(id), !project.hasQueuedPages else { return false }
        let now = Date()
        var queued = 0
        for index in project.pages.indices where project.pages[index].status == .done {
            let page = project.pages[index]
            if page.translationStatus == .done, page.translationTarget == target.code { continue }
            project.pages[index].translationQueuedAt = now
            project.pages[index].translationStatus = .pending
            project.pages[index].translationError = nil
            queued += 1
        }
        guard queued > 0 else { return false }
        project.updatedAt = now
        do { try save(project) }
        catch { report("无法将项目加入翻译队列。", error); return false }
        return true
    }

    // MARK: - 队列启停（互斥）

    /// 导入材料前调用：请求当前任务让位，并等它把手头这一页做完。
    /// 之后再置 `preparingScan`，避免阶段一与阶段二/三抢内存。
    func pauseActiveTask() async {
        yielding = true
        await worker?.value
        yielding = false
        activeTask = nil
    }

    func beginScan() {
        preparingScan = true
    }

    func endScan() {
        preparingScan = false
    }

    /// 启动识别队列。若翻译正在跑，先让它让位（页状态保留，横幅可继续）。
    ///
    /// 阶段切换（卸阶段一/三、装阶段二）全交给 `ModelStageDirector`，这里只说「我要识别」。
    func startRecognition(stages: ModelStageDirector) async {
        guard !preparingScan, hasQueuedPages else { return }
        // 两条队列互斥：恢复一条必须先把另一条停下来。
        await pauseActiveTask()
        guard worker == nil, !preparingScan, hasQueuedPages else { return }
        activeTask = .recognize
        worker = Task {
            defer {
                worker = nil
                activeTask = nil
            }
            guard !yielding, hasQueuedPages else { return }
            do {
                let pipeline = try await stages.pipeline()
                while !yielding, let next = nextPage() {
                    try await recognize(next, pipeline: pipeline)
                }
            } catch {
                failQueuedPages(message: "识别已停止，请检查模型或设备存储后重试。",
                                pageError: "识别中断，请重新开始识别。", cause: error)
            }
        }
    }

    /// 启动翻译队列。若识别正在跑，先让它让位。
    func startTranslation(stages: ModelStageDirector, language: TranslationLanguage) async {
        guard !preparingScan, hasQueuedTranslations else { return }
        // 两条队列互斥：恢复一条必须先把另一条停下来。
        await pauseActiveTask()
        guard worker == nil, !preparingScan, hasQueuedTranslations else { return }
        activeTask = .translate
        worker = Task {
            defer {
                worker = nil
                activeTask = nil
            }
            guard !yielding, hasQueuedTranslations else { return }
            do {
                let runner = try await stages.translator()
                while !yielding, let next = nextTranslationPage() {
                    try await translate(next, runner: runner, language: language)
                }
            } catch {
                failQueuedTranslations(message: "翻译已停止，请检查模型或设备存储后重试。",
                                       pageError: "翻译中断，请重新开始翻译。", cause: error)
            }
        }
    }

    // MARK: - 识别

    private struct QueuedPage {
        let projectID: UUID
        let pageID: UUID
        let queuedAt: Date
    }

    private func nextPage() -> QueuedPage? {
        projects.compactMap { project -> QueuedPage? in
            guard let page = project.pages.first(where: { $0.queuedAt != nil }),
                  let queuedAt = page.queuedAt else { return nil }
            return QueuedPage(projectID: project.id, pageID: page.id, queuedAt: queuedAt)
        }.min {
            if $0.queuedAt != $1.queuedAt { return $0.queuedAt < $1.queuedAt }
            return $0.projectID.uuidString < $1.projectID.uuidString
        }
    }

    private func nextTranslationPage() -> QueuedPage? {
        projects.compactMap { project -> QueuedPage? in
            guard let page = project.pages.first(where: { $0.translationQueuedAt != nil }),
                  let queuedAt = page.translationQueuedAt else { return nil }
            return QueuedPage(projectID: project.id, pageID: page.id, queuedAt: queuedAt)
        }.min {
            if $0.queuedAt != $1.queuedAt { return $0.queuedAt < $1.queuedAt }
            return $0.projectID.uuidString < $1.projectID.uuidString
        }
    }

    private func recognize(_ next: QueuedPage, pipeline: VLPipeline) async throws {
        let assets = assets(projectID: next.projectID, pageID: next.pageID)
        let failure: String?
        do {
            try await Task.detached(priority: .userInitiated) {
                let output = try await pipeline.recognize(image: assets.original())
                try assets.saveResult(output)
                // 正文变了，旧译文不再对应任何一块文本。
                assets.removeTranslation()
            }.value
            failure = nil
        } catch {
            guard project(next.projectID) != nil else { return }
            VLOCRLogging.note("识别：页面 \(next.pageID) 处理失败，\(error.localizedDescription)", level: .error)
            failure = "此页识别失败，请重新开始识别。详情见设置中的日志。"
        }
        guard var project = project(next.projectID),
              let index = project.pages.firstIndex(where: { $0.id == next.pageID }) else { return }
        project.pages[index].status = failure == nil ? .done : .failed
        project.pages[index].error = failure
        project.pages[index].queuedAt = nil
        if failure == nil {
            project.pages[index].translationStatus = nil
            project.pages[index].translationTarget = nil
            project.pages[index].translationError = nil
        }
        project.updatedAt = Date()
        try save(project)
    }

    // MARK: - 翻译

    private func translate(_ next: QueuedPage, runner: TranslationRunner,
                           language: TranslationLanguage) async throws {
        let assets = assets(projectID: next.projectID, pageID: next.pageID)
        let result = try assets.resultMetadata()

        // 上次已经按同一目标语言译过（App 中途被杀后恢复）：直接收尾，不重复付算力。
        if let existing = try? assets.translation(),
           existing.target == language.code, existing.hasAnyText,
           existing.segments.count == result.blocks.count {
            finishTranslation(next, target: language, failure: nil)
            return
        }

        var segments = [String](repeating: "", count: result.blocks.count)
        var elapsed: Double = 0
        var attempted = 0
        var failures = 0
        for (index, block) in result.blocks.enumerated() {
            // 只译正文类块：插图 / 公式 / 表格（OTSL 原文）/ 页码都不适合逐块翻译。
            guard block.recognized, block.isTextLike, block.regionType != "page_number" else { continue }
            let text = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            // 让位：整页重译，不落半成品（页仍在队列里）。
            if yielding { return }
            attempted += 1
            do {
                let (translated, metrics) = try await runner.translate(text, to: language)
                segments[index] = translated
                elapsed += metrics.seconds
            } catch {
                failures += 1
                VLOCRLogging.note("翻译：页面 \(next.pageID) 第 \(index) 块失败，\(error.localizedDescription)",
                                  level: .warn)
            }
        }
        guard !yielding else { return }

        if attempted > 0, failures == attempted {
            finishTranslation(next, target: language, failure: "此页翻译失败，请稍后重试。详情见设置中的日志。")
            return
        }

        let translation = PageTranslation(target: language.code,
                                          targetName: language.name,
                                          model: runner.model,
                                          segments: segments,
                                          seconds: elapsed,
                                          createdAt: Date())
        try assets.saveTranslation(translation)
        finishTranslation(next, target: language, failure: nil)
    }

    private func finishTranslation(_ next: QueuedPage, target: TranslationLanguage, failure: String?) {
        guard var project = project(next.projectID),
              let index = project.pages.firstIndex(where: { $0.id == next.pageID }) else { return }
        project.pages[index].translationQueuedAt = nil
        project.pages[index].translationStatus = failure == nil ? .done : .failed
        project.pages[index].translationError = failure
        project.pages[index].translationTarget = failure == nil ? target.code : nil
        project.updatedAt = Date()
        do { try save(project) }
        catch { report("无法写入翻译状态，请检查设备存储。", error) }
    }

    private func failQueuedTranslations(message: String, pageError: String, cause: Error) {
        report(message, cause)
        for var project in projects where project.hasQueuedTranslations {
            for index in project.pages.indices where project.pages[index].translationQueuedAt != nil {
                project.pages[index].translationQueuedAt = nil
                project.pages[index].translationStatus = .failed
                project.pages[index].translationError = pageError
            }
            project.updatedAt = Date()
            do { try save(project) }
            catch {
                publish(project)
                report("无法写入队列状态，请检查设备存储。", error)
            }
        }
    }

    private func failQueuedPages(message: String, pageError: String, cause: Error) {
        report(message, cause)
        for var project in projects where project.hasQueuedPages {
            for index in project.pages.indices where project.pages[index].queuedAt != nil {
                project.pages[index].queuedAt = nil
                project.pages[index].status = .failed
                project.pages[index].error = pageError
            }
            project.updatedAt = Date()
            do { try save(project) }
            catch {
                // Retain persisted queue intent for recovery after a storage failure.
                publish(project)
                report("无法写入队列状态，请检查设备存储。", error)
            }
        }
    }

    // MARK: - 持久化

    private func save(_ project: LocalProject) throws {
        try disk.save(project)
        publish(project)
    }

    private func publish(_ project: LocalProject) {
        if let index = projects.firstIndex(where: { $0.id == project.id }) {
            projects[index] = project
        } else {
            projects.append(project)
        }
    }

    private func report(_ message: String, _ error: Error) {
        errorMessage = message
        VLOCRLogging.note("项目：\(message) \(error.localizedDescription)", level: .error)
    }
}
