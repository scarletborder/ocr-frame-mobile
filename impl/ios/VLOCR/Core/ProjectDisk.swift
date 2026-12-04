import Foundation

struct ProjectDisk: Sendable {
    let root: URL

    static var applicationStorage: Self {
        Self(root: URL.applicationSupportDirectory.appending(path: "Projects", directoryHint: .isDirectory))
    }

    struct History {
        var projects: [LocalProject] = []
        var unreadableCount = 0
    }

    func load() throws -> History {
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let entries = try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var history = History()
        for entry in entries {
            if entry.lastPathComponent.hasPrefix(".removed-") {
                do { try files.removeItem(at: entry) }
                catch { history.unreadableCount += 1 }
                continue
            }
            guard let id = UUID(uuidString: entry.lastPathComponent) else { continue }
            do {
                let data = try Data(contentsOf: entry.appending(path: "project.json"))
                let project = try decoder.decode(LocalProject.self, from: data)
                guard project.id == id else { throw CocoaError(.fileReadCorruptFile) }
                history.projects.append(project)
            } catch {
                history.unreadableCount += 1
            }
        }
        return history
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
