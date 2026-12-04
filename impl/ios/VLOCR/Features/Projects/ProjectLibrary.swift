import SwiftUI
import UIKit

@MainActor
final class ProjectLibrary: ObservableObject {
    @Published private(set) var projects: [LocalProject] = []
    @Published var errorMessage: String?

    private let disk: ProjectDisk
    private var worker: Task<Void, Never>?
    private var scanning = false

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

    var hasQueuedPages: Bool { projects.contains(where: \.hasQueuedPages) }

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

    func enqueue(_ id: UUID, reprocess: Bool) {
        guard var project = project(id), !project.hasQueuedPages else { return }
        let now = Date()
        for index in project.pages.indices where reprocess || project.pages[index].status != .done {
            project.pages[index].status = .pending
            project.pages[index].queuedAt = now
            project.pages[index].error = nil
        }
        guard project.hasQueuedPages else { return }
        project.updatedAt = now
        do { try save(project) }
        catch { report("无法将项目加入识别队列。", error) }
    }

    func beginScan() {
        scanning = true
    }

    func waitForRecognitionToYield() async {
        await worker?.value
    }

    func endScan() {
        scanning = false
    }

    func resumeQueue(store: ModelStore, host: EngineHost, scanModels: ScanModelHost) {
        guard !scanning, worker == nil, hasQueuedPages else { return }
        worker = Task {
            defer { worker = nil }
            await scanModels.unloadStageOne()
            guard !scanning, hasQueuedPages else { return }
            do {
                let pipeline = try await host.loadStageTwo(for: store)
                while !scanning, let next = nextPage() {
                    try await recognize(next, pipeline: pipeline)
                }
            } catch {
                report("识别已停止，请检查模型或设备存储后重试。", error)
                for var project in projects where project.hasQueuedPages {
                    for index in project.pages.indices where project.pages[index].queuedAt != nil {
                        project.pages[index].queuedAt = nil
                        project.pages[index].status = .failed
                        project.pages[index].error = "识别中断，请重新开始识别。"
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
        }
    }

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

    private func recognize(_ next: QueuedPage, pipeline: VLPipeline) async throws {
        let assets = assets(projectID: next.projectID, pageID: next.pageID)
        let failure: String?
        do {
            try await Task.detached(priority: .userInitiated) {
                let output = try await pipeline.recognize(image: assets.original())
                try assets.saveResult(output)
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
        project.updatedAt = Date()
        try save(project)
    }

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
