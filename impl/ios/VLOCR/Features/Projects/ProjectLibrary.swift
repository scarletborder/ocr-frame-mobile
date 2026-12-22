import SwiftUI
import UIKit

/// 会占用常驻模型的两种批量任务。**互斥**：同一时刻最多一个在跑，
/// 另一个保持「暂停中」（队列意图还在，页状态不清），由首页横幅 / 项目详情一键继续。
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
    /// 清单是否已从磁盘读出（启动时异步加载，界面据此显示加载态）。
    @Published private(set) var isLoaded = false
    @Published var errorMessage: String?
    /// 正在跑的任务；nil 表示没有任务占用模型。
    @Published private(set) var activeTask: ProjectQueueTask?
    /// 扫描流程（阶段一）是否占用中：导入材料期间为 true，此时不启动任何队列。
    @Published private(set) var preparingScan = false

    private let disk: ProjectDisk
    private var worker: Task<Void, Never>?
    /// 当前 worker 的身份：让位 / 收尾只动自己这一代，不抹掉别人刚启动的任务。
    private var workerToken = UUID()
    /// 让位信号：**绑定到被要求让位的那一代 worker**，而不是全局布尔。
    /// 两个入口几乎同时点继续时，上一条让位请求不会把别人刚启动的新 worker 判停。
    private var yieldToken: UUID?

    /// 待处理顺序（按入队时间）。队列开始时重建一次，之后只弹头部，
    /// 避免每处理一页都全表扫描所有项目的所有页。
    private var recognitionWork: [QueuedPage] = []
    private var translationWork: [QueuedPage] = []

    private struct QueuedPage: Sendable {
        let projectID: UUID
        let pageID: UUID
        let pageIndex: Int
        let queuedAt: Date
    }

    /// 这一代 worker 是否已被要求让位。
    private func shouldYield(_ token: UUID) -> Bool { yieldToken == token }

    init(disk: ProjectDisk = .applicationStorage) {
        self.disk = disk
    }

    // MARK: - 加载

    /// 异步读盘：清单可能上百个，不放在首帧同步做。
    func load() async {
        guard !isLoaded else { return }
        let history = await Task.detached(priority: .userInitiated) { [disk] in
            try? disk.load()
        }.value
        isLoaded = true
        guard let history else {
            report("无法读取项目列表。", CocoaError(.fileReadUnknown))
            return
        }
        projects = history.projects
        rebuildWorkList()
        if !history.quarantined.isEmpty {
            errorMessage = "有 \(history.quarantined.count) 个本地项目无法读取，已隔离并清理："
                + history.quarantined.prefix(3).joined(separator: "、")
                + (history.quarantined.count > 3 ? " 等" : "")
            VLOCRLogging.note("项目：已隔离无法读取的目录 \(history.quarantined.joined(separator: "、"))",
                              level: .warn)
        }
    }

    // MARK: - 查询

    var hasQueuedPages: Bool { projects.contains(where: \.hasQueuedPages) }
    var hasQueuedTranslations: Bool { projects.contains(where: \.hasQueuedTranslations) }
    var hasPendingWork: Bool { hasQueuedPages || hasQueuedTranslations }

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

    func append(_ image: UIImage, to projectID: UUID?, enqueue: Bool,
                defaultName: String? = nil) async throws -> (UUID, UUID) {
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
                                   name: defaultName ?? ProjectOrigin.imageUpload.defaultProjectName(at: now),
                                   createdAt: now, updatedAt: now)
        }
        let page = LocalProjectPage(id: UUID(), pageIndex: (project.pages.map(\.pageIndex).max() ?? 0) + 1,
                                    queuedAt: enqueue || project.hasQueuedPages ? now : nil)
        project.pages.append(page)
        project.updatedAt = now
        try disk.append(page, to: project, image: original, thumbnail: thumb)
        publish(project)
        rebuildWorkList()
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

    func createEmpty(named name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let now = Date()
        let project = LocalProject(id: UUID(), documentID: UUID(), name: trimmed,
                                   createdAt: now, updatedAt: now)
        do { try save(project); return true }
        catch { report("无法新建空白项目。", error); return false }
    }

    func saveScanSettings(_ id: UUID, _ settings: ProjectScanSettings) -> Bool {
        guard var project = project(id) else { return false }
        project.scanSettings = settings
        project.updatedAt = Date()
        do { try save(project); return true }
        catch { report("无法保存项目识别设置。", error); return false }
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
        rebuildWorkList()
    }

    // MARK: - 入队

    /// 把项目里待处理的页加入识别队列。返回是否真的有页入队：
    /// 没有就不必去拉起全局队列（否则会在一个没东西可跑的项目上把别人的任务拉起来）。
    @discardableResult
    func enqueue(_ id: UUID, reprocess: Bool) -> Bool {
        guard var project = project(id), !project.hasQueuedPages else { return false }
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
        guard project.hasQueuedPages else { return false }
        project.updatedAt = now
        do { try save(project); rebuildWorkList() }
        catch { report("无法将项目加入识别队列。", error); return false }
        return true
    }

    /// 把项目里已识别的页加入翻译队列；**已按当前目标语言译完**的页跳过。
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
        do { try save(project); rebuildWorkList() }
        catch { report("无法将项目加入翻译队列。", error); return false }
        return true
    }

    // MARK: - 队列启停（互斥）

    /// 请求当前任务让位，并等它把手头这一页做完。
    ///
    /// 导入材料、切换任务、用户点「暂停」都走这里。期间若另一个入口已经启动了新 worker
    /// （`workerToken` 变了），就不去动它的状态 —— 让位信号也只绑定本代，
    /// 否则新 worker 会被上一条让位请求立刻判停。
    func pauseActiveTask() async {
        // 没有任务在跑就什么都不动：并发的另一个入口可能正要启动新 worker，
        // 这时清 `activeTask` 会把它刚建立的状态抹掉。
        guard let current = worker else { return }
        let token = workerToken
        yieldToken = token
        await current.value
        // 只收拾自己这一代：期间别人可能已经启动了新 worker。
        if yieldToken == token { yieldToken = nil }
        if workerToken == token { activeTask = nil }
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
        // 同一条队列已经在跑：入队时工作列表已重建（`enqueue` / `append`），
        // 当前 worker 会按入队顺序接着处理新项目的页 —— 不把正在跑的任务停下来重启一遍。
        if activeTask == .recognize, worker != nil, yieldToken == nil { return }
        // 两条队列互斥：恢复一条必须先把另一条停下来。
        await pauseActiveTask()
        guard worker == nil, !preparingScan, hasQueuedPages else { return }
        rebuildWorkList()
        let token = UUID()
        workerToken = token
        activeTask = .recognize
        stages.setQueueBusy(true)
        worker = Task {
            defer { finishWorker(token, stages: stages) }
            // 具体装 VL 线还是传统 OCR 线由「识别方案」决定，队列只认协议。
            let pipeline: RecognizeRunning
            do {
                pipeline = try await stages.pipeline()
            } catch {
                // 装载失败（缺模型 / 内存不足）：保留队列意图，不把整队标失败。
                report("识别无法开始。", error)
                return
            }
            while !shouldYield(token), let next = nextWork(.recognize) {
                await recognize(next, pipeline: pipeline)
            }
        }
    }

    /// 启动翻译队列。若识别正在跑，先让它让位。
    func startTranslation(stages: ModelStageDirector, language: TranslationLanguage) async {
        guard !preparingScan, hasQueuedTranslations else { return }
        // 同一条队列已经在跑：新项目的页已经在工作列表里，不重启当前 worker。
        if activeTask == .translate, worker != nil, yieldToken == nil { return }
        await pauseActiveTask()
        guard worker == nil, !preparingScan, hasQueuedTranslations else { return }
        rebuildWorkList()
        let token = UUID()
        workerToken = token
        activeTask = .translate
        stages.setQueueBusy(true)
        worker = Task {
            defer { finishWorker(token, stages: stages) }
            let runner: TranslationRunner
            do {
                runner = try await stages.translator()
            } catch {
                report("翻译无法开始。", error)
                return
            }
            while !shouldYield(token), let next = nextWork(.translate) {
                await translate(next, runner: runner, language: language, token: token)
            }
        }
    }

    /// 把当前排队的任务跑完（后台 BGProcessingTask 用）：返回是否全部排空。
    func drain(stages: ModelStageDirector, language: TranslationLanguage) async -> Bool {
        if hasQueuedPages {
            await startRecognition(stages: stages)
        } else if hasQueuedTranslations {
            await startTranslation(stages: stages, language: language)
        }
        await worker?.value
        return !hasPendingWork
    }

    private func finishWorker(_ token: UUID, stages: ModelStageDirector) {
        guard workerToken == token else { return }
        worker = nil
        activeTask = nil
        if yieldToken == token { yieldToken = nil }
        // 队列结束后补上运行期间记账的失效释放。
        stages.setQueueBusy(false)
    }

    // MARK: - 工作列表

    private func rebuildWorkList() {
        var recognition: [QueuedPage] = []
        var translation: [QueuedPage] = []
        for project in projects {
            for page in project.pages {
                if let queuedAt = page.queuedAt {
                    recognition.append(QueuedPage(projectID: project.id, pageID: page.id,
                                                  pageIndex: page.pageIndex, queuedAt: queuedAt))
                }
                if let queuedAt = page.translationQueuedAt {
                    translation.append(QueuedPage(projectID: project.id, pageID: page.id,
                                                  pageIndex: page.pageIndex, queuedAt: queuedAt))
                }
            }
        }
        // 全序：入队时间 → 项目 → 页码。同一批入队的页时间戳相同，`sorted` 本身不保证稳定，
        // 不补齐比较键的话同项目内的处理顺序会随机（页序乱跳）。
        let order: (QueuedPage, QueuedPage) -> Bool = {
            if $0.queuedAt != $1.queuedAt { return $0.queuedAt < $1.queuedAt }
            if $0.projectID != $1.projectID { return $0.projectID.uuidString < $1.projectID.uuidString }
            return $0.pageIndex < $1.pageIndex
        }
        recognitionWork = recognition.sorted(by: order)
        translationWork = translation.sorted(by: order)
    }

    /// 弹出下一条仍然有效的待处理页；顺手丢掉已被移除 / 已出队的条目。
    private func nextWork(_ task: ProjectQueueTask) -> QueuedPage? {
        var list = task == .recognize ? recognitionWork : translationWork
        var found: QueuedPage?
        while let item = list.first, found == nil {
            list.removeFirst()
            if isStillQueued(item, task) { found = item }
        }
        if task == .recognize { recognitionWork = list } else { translationWork = list }
        return found
    }

    private func isStillQueued(_ item: QueuedPage, _ task: ProjectQueueTask) -> Bool {
        guard let page = project(item.projectID)?.pages.first(where: { $0.id == item.pageID }) else { return false }
        return task == .recognize ? page.queuedAt != nil : page.translationQueuedAt != nil
    }

    // MARK: - 识别（单页失败只影响这一页）

    private func recognize(_ next: QueuedPage, pipeline: RecognizeRunning) async {
        let assets = assets(projectID: next.projectID, pageID: next.pageID)
        var failure: String?
        do {
            try await Task.detached(priority: .userInitiated) {
                let output = try await pipeline.recognize(image: assets.original())
                try assets.saveResult(output)
                // 正文变了，旧译文不再对应任何一块文本。
                assets.removeTranslation()
            }.value
        } catch {
            guard project(next.projectID) != nil else { return }
            VLOCRLogging.note("识别：页面 \(next.pageID) 处理失败，\(error.localizedDescription)", level: .error)
            failure = "此页识别失败：\(error.localizedDescription)"
        }
        updatePage(next) { page in
            page.status = failure == nil ? .done : .failed
            page.error = failure
            page.queuedAt = nil
            if failure == nil {
                page.translationQueuedAt = nil
                page.translationStatus = nil
                page.translationTarget = nil
                page.translationError = nil
            }
        }
    }

    // MARK: - 翻译

    private func translate(_ next: QueuedPage, runner: TranslationRunner,
                           language: TranslationLanguage, token: UUID) async {
        let assets = assets(projectID: next.projectID, pageID: next.pageID)
        let result: PageResult
        do {
            result = try assets.resultMetadata()
        } catch {
            VLOCRLogging.note("翻译：页面 \(next.pageID) 读取识别结果失败，\(error.localizedDescription)",
                              level: .error)
            updatePage(next) { page in
                page.translationQueuedAt = nil
                page.translationStatus = .failed
                page.translationTarget = nil
                page.translationError = "此页识别结果无法读取：\(error.localizedDescription)"
            }
            return
        }

        // 上次已经按同一目标语言译过（App 中途被杀后恢复）：直接收尾，不重复付算力。
        if let existing = try? assets.translation(),
           existing.target == language.code, existing.hasAnyText,
           existing.segments.count == result.blocks.count {
            updatePage(next) { page in
                page.translationQueuedAt = nil
                page.translationStatus = .done
                page.translationError = nil
                page.translationTarget = language.code
            }
            return
        }

        var segments = [String](repeating: "", count: result.blocks.count)
        var elapsed: Double = 0
        var attempted = 0
        var failed: [Int] = []
        for (index, block) in result.blocks.enumerated() {
            // 只译正文类块：插图 / 公式 / 表格（OTSL 原文）/ 页码都不适合逐块翻译。
            guard block.recognized, block.isTextLike, block.regionType != "page_number" else { continue }
            let text = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            // 让位：整页重译，不落半成品（页仍在队列里）。
            if shouldYield(token) { return }
            attempted += 1
            do {
                let (translated, metrics) = try await runner.translate(text, to: language)
                segments[index] = translated
                elapsed += metrics.seconds
            } catch {
                failed.append(index)
                VLOCRLogging.note("翻译：页面 \(next.pageID) 第 \(index) 块失败，\(error.localizedDescription)",
                                  level: .warn)
            }
        }
        guard !shouldYield(token) else { return }

        // 有块失败就不写译文文件：半成品落盘会让「已按该语言译过」的判断成立，
        // 之后永远跳不过这一页。页标失败 + 不记目标语言，重试时整页重译。
        if !failed.isEmpty {
            updatePage(next) { page in
                page.translationQueuedAt = nil
                page.translationStatus = .failed
                page.translationTarget = nil
                page.translationError = "有 \(failed.count) / \(attempted) 个块翻译失败，可重新开始翻译。详情见设置中的日志。"
            }
            return
        }

        let translation = PageTranslation(target: language.code,
                                          targetName: language.name,
                                          model: runner.model,
                                          segments: segments,
                                          seconds: elapsed,
                                          createdAt: Date())
        do {
            try assets.saveTranslation(translation)
        } catch {
            VLOCRLogging.note("翻译：页面 \(next.pageID) 写入译文失败，\(error.localizedDescription)", level: .error)
            updatePage(next) { page in
                page.translationQueuedAt = nil
                page.translationStatus = .failed
                page.translationTarget = nil
                page.translationError = "无法保存译文：\(error.localizedDescription)"
            }
            return
        }
        updatePage(next) { page in
            page.translationQueuedAt = nil
            page.translationStatus = .done
            page.translationError = nil
            page.translationTarget = language.code
        }
    }

    /// 改一页并落盘。写盘失败时**不动内存**（以磁盘为准），
    /// 否则界面显示失败、重启后队列又「复活」，两边对不上。
    private func updatePage(_ next: QueuedPage, _ mutate: (inout LocalProjectPage) -> Void) {
        guard var project = project(next.projectID),
              let index = project.pages.firstIndex(where: { $0.id == next.pageID }) else { return }
        mutate(&project.pages[index])
        project.updatedAt = Date()
        do { try save(project) }
        catch { report("无法保存项目状态（设备存储可能已满）。", error) }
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

    /// 错误文案必须可行动：把底层原因一起显示出来（缺哪个模型、存储满……）。
    private func report(_ message: String, _ error: Error) {
        errorMessage = "\(message)\n\(error.localizedDescription)"
        VLOCRLogging.note("项目：\(message) \(error.localizedDescription)", level: .error)
    }
}
