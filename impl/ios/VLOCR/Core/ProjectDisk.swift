import Foundation

struct ProjectDisk: Sendable {
    let root: URL

    static var applicationStorage: Self {
        Self(root: URL.applicationSupportDirectory.appending(path: "Projects", directoryHint: .isDirectory))
    }

    struct History: Sendable {
        var projects: [LocalProject] = []
        /// 读不出来、已改名隔离的目录（`.unreadable-…`），以及没能清掉的 `.removed-…`。
        var quarantined: [String] = []
    }

    func load() throws -> History {
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let entries = try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var history = History()
        for entry in entries {
            let name = entry.lastPathComponent
            // 上次删除到一半留下的：直接清掉。
            if name.hasPrefix(".removed-") {
                do { try files.removeItem(at: entry) }
                catch { history.quarantined.append(name) }
                continue
            }
            // 已被隔离的坏目录：留着等人工处理，不再反复告警（名字不是 UUID，下面会跳过）。
            guard let id = UUID(uuidString: name) else { continue }
            let manifest = entry.appending(path: "project.json")
            guard files.fileExists(atPath: manifest.path) else {
                // 连清单都没有：导入中途被杀留下的孤儿，直接删。
                try? files.removeItem(at: entry)
                history.quarantined.append(name)
                continue
            }
            do {
                let data = try Data(contentsOf: manifest)
                let project = try decoder.decode(LocalProject.self, from: data)
                guard project.id == id else { throw CocoaError(.fileReadCorruptFile) }
                history.projects.append(project)
                removeOrphanPages(of: project, in: entry, files: files)
            } catch {
                // 有清单但读不出来（schema 不兼容 / 损坏）：改名隔离，不直接删——
                // 下一轮启动不会重复告警，用户仍可从文件 App 里把 project.json 取回。
                let quarantined = root.appending(path: ".unreadable-\(name)-\(UUID().uuidString)",
                                                 directoryHint: .isDirectory)
                if (try? files.moveItem(at: entry, to: quarantined)) != nil {
                    history.quarantined.append(name)
                } else {
                    history.quarantined.append(name)
                }
            }
        }
        return history
    }

    /// 对账：项目目录下不在清单里的 UUID 子目录是孤儿页（写图后、写清单前被杀），直接删。
    private func removeOrphanPages(of project: LocalProject, in folder: URL, files: FileManager) {
        let known = Set(project.pages.map(\.id.uuidString))
        guard let children = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
        for child in children where UUID(uuidString: child.lastPathComponent) != nil {
            guard !known.contains(child.lastPathComponent) else { continue }
            try? files.removeItem(at: child)
        }
    }

    func save(_ project: LocalProject) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(project).write(to: directory(project.id).appending(path: "project.json"),
                                          options: .atomic)
    }

    func append(_ page: LocalProjectPage, to project: LocalProject, image: Data, thumbnail: Data) throws {
        let files = FileManager.default
        let folder = pageDirectory(project.id, page.id)
        let projectFolder = directory(project.id)
        let isNew = project.pageCount == 1
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try image.write(to: folder.appending(path: "original.png"), options: .atomic)
            try thumbnail.write(to: folder.appending(path: "thumb.jpg"), options: .atomic)
            try save(project)
        } catch {
            try? files.removeItem(at: isNew ? projectFolder : folder)
            throw error
        }
    }

    func detach(_ id: UUID) throws -> URL {
        let removed = root.appending(path: ".removed-\(id.uuidString)", directoryHint: .isDirectory)
        // 上次清理失败可能留下同名目录：先清掉，否则 moveItem 会因目标已存在而失败。
        try? FileManager.default.removeItem(at: removed)
        try FileManager.default.moveItem(at: directory(id), to: removed)
        return removed
    }

    func pageDirectory(_ projectID: UUID, _ pageID: UUID) -> URL {
        directory(projectID).appending(path: pageID.uuidString, directoryHint: .isDirectory)
    }

    private func directory(_ id: UUID) -> URL {
        root.appending(path: id.uuidString, directoryHint: .isDirectory)
    }
}
