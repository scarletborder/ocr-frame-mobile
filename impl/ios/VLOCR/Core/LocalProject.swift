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

    /// 已有译文的页数（与识别进度同口径，用于「翻译中 x/y」）。
    var translatedPageCount: Int { pages.reduce(0) { $0 + ($1.translationStatus == .done ? 1 : 0) } }
    var hasQueuedTranslations: Bool { pages.contains { $0.translationQueuedAt != nil } }
    /// 所有页都已识别且已翻译（用于「已翻译」状态）。
    var isFullyTranslated: Bool {
        pageCount > 0 && pages.allSatisfy { $0.status == .done && $0.translationStatus == .done }
    }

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

    /// 译文状态与识别状态分开记：识别完成但还没翻译的页是 `status == .done` + `translationStatus == nil`。
    enum TranslationStatus: String, Codable, Sendable {
        case pending, done, failed
    }

    let id: UUID
    let pageIndex: Int
    var status: Status = .pending
    var queuedAt: Date?
    var error: String?

    // MARK: 翻译（新增字段一律可选，旧清单可直接解码）
    var translationQueuedAt: Date?
    var translationStatus: TranslationStatus?
    var translationError: String?
    /// 译文对应的目标语言 code；换语言后据此判断是否需要重译。
    var translationTarget: String?

    enum CodingKeys: String, CodingKey {
        case id, status, error
        case pageIndex = "page_index"
        case queuedAt = "queued_at"
        case translationQueuedAt = "translation_queued_at"
        case translationStatus = "translation_status"
        case translationError = "translation_error"
        case translationTarget = "translation_target"
    }
}
