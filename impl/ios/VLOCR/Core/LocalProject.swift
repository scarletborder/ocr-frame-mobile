import Foundation

// IDs, timestamps and page status names follow ocr.v1.Project and PageSummary.
struct LocalProject: Codable, Identifiable, Sendable {
    let id: UUID
    let documentID: UUID
    var name: String
    let createdAt: Date
    var updatedAt: Date
    var pages: [LocalProjectPage] = []
    /// 项目生命周期的识别覆盖设置；默认 disabled，沿用全局「模型预设」。
    var scanSettings: ProjectScanSettings = ProjectScanSettings()

    var pageCount: Int { pages.count }
    var donePageCount: Int { pages.reduce(0) { $0 + ($1.status == .done ? 1 : 0) } }
    var hasQueuedPages: Bool { pages.contains { $0.queuedAt != nil } }
    var hasQueuedTranslations: Bool { pages.contains { $0.translationQueuedAt != nil } }

    /// 按**当前目标语言**统计译文进度：分子 = 已按该语言译完的页，分母 = 已识别（可翻译）的页。
    ///
    /// 口径必须带目标语言：换语言后旧译文不算数，否则会出现「3/5 页」但实际 5 页都待重译。
    func translationSummary(target: String) -> TranslationSummary {
        var translated = 0
        var translatable = 0
        for page in pages where page.status == .done {
            translatable += 1
            if page.translationStatus == .done, page.translationTarget == target { translated += 1 }
        }
        return TranslationSummary(translated: translated, translatable: translatable)
    }

    /// 还有页需要（重新）翻译：未译的，或译成了别的目标语言的。
    func needsTranslation(target: String) -> Bool {
        translationSummary(target: target).needsWork
    }

    /// 页上实际记录过译文的目标语言（文案用它，不拿当前设置冒充）。
    var recordedTranslationTargets: [String] {
        Array(Set(pages.compactMap { $0.translationStatus == .done ? $0.translationTarget : nil })).sorted()
    }

    enum CodingKeys: String, CodingKey {
        case id, name, pages
        case documentID = "document_id"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case scanSettings = "scan_settings"
    }
}

/// 项目级识别覆盖：开启后只覆盖「跳过摩尔纹 / 跳过方向分类 / 跳过曲面展平」。
struct ProjectScanSettings: Codable, Sendable {
    var enabled: Bool = false
    var skipMoire: Bool = false
    var skipOrientation: Bool = false
    var skipUnwarp: Bool = false

    enum CodingKeys: String, CodingKey {
        case enabled
        case skipMoire = "skip_moire"
        case skipOrientation = "skip_orientation"
        case skipUnwarp = "skip_unwarp"
    }
}

/// 译文进度（按当前目标语言）。
struct TranslationSummary: Sendable, Equatable {
    /// 已按当前目标语言译完的页数。
    let translated: Int
    /// 已识别、可以翻译的页数（未识别的页不计入分母）。
    let translatable: Int

    var needsWork: Bool { translated < translatable }
    var isComplete: Bool { translatable > 0 && translated == translatable }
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
