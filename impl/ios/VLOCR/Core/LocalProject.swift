import Foundation

// IDs, timestamps and page status names follow ocr.v1.Project and PageSummary.
struct LocalProject: Codable, Identifiable, Sendable {
    let id: UUID
    let documentID: UUID
    var name: String
    let createdAt: Date
    var updatedAt: Date
    var pages: [LocalProjectPage] = []

    var pageCount: Int { pages.count }
    var donePageCount: Int { pages.reduce(0) { $0 + ($1.status == .done ? 1 : 0) } }
    var hasQueuedPages: Bool { pages.contains { $0.queuedAt != nil } }

    enum CodingKeys: String, CodingKey {
        case id, name, pages
        case documentID = "document_id"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

struct LocalProjectPage: Codable, Identifiable, Sendable {
    enum Status: String, Codable, Sendable {
        case pending, done, failed
    }

    let id: UUID
    let pageIndex: Int
    var status: Status = .pending
    var queuedAt: Date?
    var error: String?

    enum CodingKeys: String, CodingKey {
        case id, status, error
        case pageIndex = "page_index"
        case queuedAt = "queued_at"
    }
}
