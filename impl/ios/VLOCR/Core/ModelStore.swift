//
//  ModelStore.swift
//  「设置 → 模型」的槽位管理：模型角色写死，用户只选择文件位置。
//
//  iOS 沙盒里没有后端那种目录约定，因此这里做两件事：
//    1. 用户从「文件」App 选中的模型统一复制进 Documents/Models/（已开启
//       UIFileSharingEnabled，可用 Finder / 文件 App 直接拖入大文件）；
//    2. 只持久化文件名 —— 复制后路径稳定，llama.cpp / ONNX Runtime 可直接按路径 mmap。
//

import Combine
import Foundation

/// 流程中固定的模型角色。顺序即拍摄 → 识别 → 翻译的流水线顺序。
enum ModelSlot: String, Identifiable, CaseIterable {
    case docaligner
    case orientation
    case uvdoc
    case docres
    case layout
    case vlm
    case translation

    var id: String { rawValue }

    var title: String {
        switch self {
        case .docaligner: return "拍摄实时框图"
        case .orientation: return "方向纠正"
        case .uvdoc: return "曲面展平"
        case .docres: return "图像增强"
        case .layout: return "版面分析"
        case .vlm: return "OCR 识别"
        case .translation: return "翻译"
        }
    }

    /// 设置页与预设页共用的一行用途描述。
    var purpose: String {
        switch self {
        case .docaligner: return "拍摄或选图时自动检测纸张四角，供手动微调。"
        case .orientation: return "自动判断 0/90/180/270，把倒置或侧放的页面转正。"
        case .uvdoc: return "把卷曲、弯曲的书页展平成平面，减少文字扭曲。"
        case .docres: return "图像增强：一个模型切换提示词，实现增白、去阴影、去模糊。"
        case .layout: return "检测版面区域（标题、正文、表格、公式等），决定识别顺序。"
        case .vlm: return "逐块识别文字内容，生成整页 Markdown。"
        case .translation: return "把识别结果逐块译成所选目标语言；与识别模型互斥驻留。"
        }
    }

    var fileExtension: String {
        switch self {
        case .docaligner, .orientation, .uvdoc, .docres, .layout: return "onnx"
        case .vlm, .translation: return "gguf"
        }
    }

    /// 流程必需：版面 + OCR。其余缺失只降级，不阻断识别。
    var isRequired: Bool { self == .layout || self == .vlm }

    var isOptional: Bool { !isRequired }

    /// 该槽位属于哪个常驻阶段（模型文件页按阶段分组展示，装载互斥见 `ModelStage`）。
    var stage: ModelStage {
        switch self {
        case .docaligner, .orientation, .uvdoc, .docres: return .scan
        case .layout, .vlm: return .recognize
        case .translation: return .translate
        }
    }
}

/// 拍摄/选图时的实时框图来源。
enum CaptureFrameMode: String, CaseIterable, Identifiable {
    case none
    case vision
    case docaligner

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "无（整张照片）"
        case .vision: return "iOS 原生（Vision）"
        case .docaligner: return "docaligner-lcnet100（.onnx）"
        }
    }

    var subtitle: String {
        switch self {
        case .none: return "不做实时框图，拍完整张照片。"
        case .vision: return "使用 iOS 系统文档检测，无需额外模型文件。"
        case .docaligner: return "端侧 ONNX 四角点检测，需要单独选择模型文件。"
        }
    }

    /// 拍摄时是否显示实时框图（显示时相机页出现「网格顶点 / 相机」双按钮）。
    var showsLiveFrame: Bool { self != .none }

    /// 该模式是否需要 docaligner 模型文件。
    var requiresDocAlignerModel: Bool { self == .docaligner }
}

/// OCR 生成长度上限（tokens）。
enum OcrMaxNewTokens: Int, CaseIterable, Identifiable {
    case t2048 = 2048
    case t4096 = 4096

    var id: Int { rawValue }
    var title: String { "\(rawValue) tokens" }
}

/// DocRes 增强的分块策略。`automatic` 按可用内存选 256 或 128。
enum DocResTile: Int, CaseIterable, Identifiable {
    case memorySaving = 128
    case automatic = 0
    case fast = 256

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .memorySaving: return "省内存"
        case .automatic: return "自动（推荐）"
        case .fast: return "更快"
        }
    }

    var halo: Int {
        switch self {
        case .memorySaving, .automatic: return 16
        case .fast: return 32
        }
    }
}

/// VLM 的来源。共享核心同时支持「本地 GGUF」与「远程回调」，两者走同一条编排。
enum VLMEngineMode: String, CaseIterable, Identifiable {
    case local
    case remote

    var id: String { rawValue }

    var title: String {
        switch self {
        case .local: return "本地 GGUF（llama.cpp）"
        case .remote: return "远程服务（OpenAI 兼容）"
        }
    }
}

@MainActor
final class ModelStore: ObservableObject {

    @Published private(set) var docalignerName: String? = nil
    @Published private(set) var orientationName: String? = nil
    @Published private(set) var uvdocName: String? = nil
    @Published private(set) var docresName: String? = nil
    @Published private(set) var layoutName: String? = nil
    @Published private(set) var vlmName: String? = nil
    @Published private(set) var mmprojName: String? = nil
    @Published private(set) var translationName: String? = nil

    @Published private(set) var captureFrameMode: CaptureFrameMode = .none
    @Published private(set) var maxNewTokens: OcrMaxNewTokens = .t2048
    @Published private(set) var docresTile: DocResTile = .automatic
    @Published private(set) var docresMemoryMB: Int = 4096
    @Published private(set) var docresThreads: Int = 4
    @Published private(set) var docresUseCoreML: Bool = false
    @Published private(set) var mode: VLMEngineMode = .local
    @Published var remoteBaseURL: String = ""
    /// 翻译目标语言（`TranslationLanguage.code`）。只存 code，语言表改动后仍能回查中文名。
    @Published private(set) var translationTargetCode: String = TranslationLanguage.fallbackCode

    private let defaults = UserDefaults.standard
    // 统一的 models.* 命名空间：后续再加检测 / 增强 / 语种识别等槽位时按同一规律扩展。
    private let docalignerKey = "models.docaligner"
    private let orientationKey = "models.orientation"
    private let uvdocKey = "models.uvdoc"
    private let docresKey = "models.docres"
    private let layoutKey = "models.layout"
    private let vlmKey = "models.vlm"
    private let mmprojKey = "models.vlm.mmproj"
    private let translationKey = "models.translation"
    private let captureModeKey = "capture.frameMode"
    private let maxTokensKey = "ocr.maxNewTokens"
    private let docresTileKey = "enhance.docres.tile"
    private let docresMemoryKey = "enhance.docres.memoryMB"
    private let docresThreadsKey = "enhance.docres.threads"
    private let docresCoreMLKey = "enhance.docres.coreml"
    private let coreMLDeviceCheckedKey = "enhance.coreml.deviceChecked"
    private let modeKey = "engine.vlm.mode"
    private let remoteKey = "engine.vlm.remoteURL"
    private let translationTargetKey = "translate.target"

    /// 旧版本用的是 `model.*` / `engine.*` 扁平 key，启动时一次性搬到新命名空间，
    /// 避免升级后用户已选的模型丢失。
    private static let legacyKeys: [(old: String, new: String)] = [
        ("model.layout", "models.layout"),
        ("model.orientation", "models.orientation"),
        ("model.vlm", "models.vlm"),
        ("model.mmproj", "models.vlm.mmproj"),
        ("engine.mode", "engine.vlm.mode"),
        ("engine.remote", "engine.vlm.remoteURL"),
    ]

    static let modelsDirectory: URL = {
        let directory = ONNXModelFiles.modelsDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }()

    init() {
        migrateLegacyKeysIfNeeded()
        docalignerName = defaults.string(forKey: docalignerKey)
        orientationName = defaults.string(forKey: orientationKey)
        uvdocName = defaults.string(forKey: uvdocKey)
        docresName = defaults.string(forKey: docresKey)
        layoutName = defaults.string(forKey: layoutKey)
        vlmName = defaults.string(forKey: vlmKey)
        mmprojName = defaults.string(forKey: mmprojKey)
        translationName = defaults.string(forKey: translationKey)
        captureFrameMode = CaptureFrameMode(rawValue: defaults.string(forKey: captureModeKey) ?? "") ?? .none
        maxNewTokens = OcrMaxNewTokens(rawValue: defaults.integer(forKey: maxTokensKey)) ?? .t2048
        docresTile = DocResTile(rawValue: defaults.integer(forKey: docresTileKey)) ?? .automatic
        let storedDocResMB = defaults.integer(forKey: docresMemoryKey)
        // 旧默认 1536 会让手机误选慢的 256 块，迁移到 4096；用户手动改过的值保留。
        docresMemoryMB = (storedDocResMB > 0 && storedDocResMB != 1536) ? storedDocResMB : 4096
        let storedThreads = defaults.integer(forKey: docresThreadsKey)
        docresThreads = storedThreads > 0 ? storedThreads : 4
        docresUseCoreML = defaults.bool(forKey: coreMLDeviceCheckedKey) && defaults.bool(forKey: docresCoreMLKey)
        if let phase = CoreMLAttempt.recoverInterrupted() {
            setDocResUseCoreML(false)
            VLOCRLogging.note("Core ML：上次在\(phase)时中断，已关闭加速并恢复 CPU。", level: .warn)
        }
        mode = VLMEngineMode(rawValue: defaults.string(forKey: modeKey) ?? "") ?? .local
        remoteBaseURL = defaults.string(forKey: remoteKey) ?? "http://192.168.1.10:8118/v1"
        translationTargetCode = defaults.string(forKey: translationTargetKey)
            ?? TranslationLanguage.fallbackCode
        // 上次记录的模型被删掉时自动清空，避免用旧名字去加载。
        clearMissingFiles()
        // iTunes 文件共享把模型丢进 Documents 根目录时，这里自动收纳并选好槽位
        rescanLooseModels()
    }

    // MARK: - 路径

    var docalignerURL: URL? { docalignerName.flatMap(url(for:)) }
    var orientationURL: URL? { orientationName.flatMap(url(for:)) }
    var uvdocURL: URL? { uvdocName.flatMap(url(for:)) }
    var docresURL: URL? { docresName.flatMap(url(for:)) }
    var layoutURL: URL? { layoutName.flatMap(url(for:)) }
    var vlmURL: URL? { vlmName.flatMap(url(for:)) }
    var mmprojURL: URL? { mmprojName.flatMap(url(for:)) }
    var translationURL: URL? { translationName.flatMap(url(for:)) }

    /// 槽位当前文件名（mmproj 不是独立槽位，通过 vlm 的附属文件处理）。
    func fileName(for slot: ModelSlot) -> String? {
        switch slot {
        case .docaligner: return docalignerName
        case .orientation: return orientationName
        case .uvdoc: return uvdocName
        case .docres: return docresName
        case .layout: return layoutName
        case .vlm: return vlmName
        case .translation: return translationName
        }
    }

    func hasFile(for slot: ModelSlot) -> Bool {
        switch slot {
        case .docaligner: return docalignerURL != nil
        case .orientation: return orientationURL != nil
        case .uvdoc: return uvdocURL != nil
        case .docres: return docresURL != nil
        case .layout: return layoutURL != nil
        case .vlm: return vlmURL != nil
        case .translation: return translationURL != nil
        }
    }

    /// 缺失的必需模型（用于设置页 / 预设页的红色 warning）。
    var missingRequiredSlots: [ModelSlot] {
        var missing: [ModelSlot] = []
        if layoutURL == nil { missing.append(.layout) }
        if mode == .local {
            if vlmURL == nil || mmprojURL == nil { missing.append(.vlm) }
        }
        return missing
    }

    /// 方向分类是可选的：没选模型或没链接 ONNX Runtime 时，几何归一化会跳过这一步。
    var orientationEnabled: Bool {
        orientationURL != nil && VLOCREngine.orientationEngineAvailable()
    }

    var isReady: Bool {
        guard layoutURL != nil, VLOCREngine.layoutEngineAvailable() else { return false }
        switch mode {
        case .local:
            return vlmURL != nil && mmprojURL != nil && VLOCREngine.localVlmAvailable()
        case .remote:
            return !remoteBaseURL.isEmpty && URL(string: remoteBaseURL) != nil
        }
    }

    // MARK: - 偏好

    func setMode(_ value: VLMEngineMode) {
        mode = value
        defaults.set(value.rawValue, forKey: modeKey)
    }

    func saveRemoteURL() {
        defaults.set(remoteBaseURL, forKey: remoteKey)
    }

    /// 翻译目标语言。只影响**新发起**的翻译；已有译文按自身记录的 target 判断是否需要重译。
    var translationTargetLanguage: TranslationLanguage {
        TranslationLanguage.language(code: translationTargetCode) ?? Self.defaultTranslationTarget
    }

    func setTranslationTarget(_ language: TranslationLanguage) {
        translationTargetCode = language.code
        defaults.set(language.code, forKey: translationTargetKey)
    }

    private static let defaultTranslationTarget = TranslationLanguage.language(code: TranslationLanguage.fallbackCode)
        ?? TranslationLanguage(code: TranslationLanguage.fallbackCode, name: "中文",
                               englishName: "Chinese", tier: .hyMT2)

    func setCaptureFrameMode(_ value: CaptureFrameMode) {
        captureFrameMode = value
        defaults.set(value.rawValue, forKey: captureModeKey)
    }

    func setMaxNewTokens(_ value: OcrMaxNewTokens) {
        maxNewTokens = value
        defaults.set(value.rawValue, forKey: maxTokensKey)
    }

    func setDocResTile(_ value: DocResTile) {
        docresTile = value
        defaults.set(value.rawValue, forKey: docresTileKey)
    }

    func setDocResMemoryMB(_ value: Int) {
        let clamped = min(max(value, 512), 4096)
        docresMemoryMB = clamped
        defaults.set(clamped, forKey: docresMemoryKey)
    }

    func setDocResThreads(_ value: Int) {
        let clamped = min(max(value, 2), 8)
        docresThreads = clamped
        defaults.set(clamped, forKey: docresThreadsKey)
    }

    @discardableResult
    func setDocResUseCoreML(_ value: Bool) -> Bool {
        if value && !defaults.bool(forKey: coreMLDeviceCheckedKey) {
            let supported = VLOCREngine.coreMLAccelerationAvailable()
            VLOCRLogging.note("Core ML：设备\(supported ? "支持" : "不支持")硬件加速。")
            guard supported else { return false }
            defaults.set(true, forKey: coreMLDeviceCheckedKey)
        }
        docresUseCoreML = value
        defaults.set(value, forKey: docresCoreMLKey)
        return true
    }

    // MARK: - 导入

    /// 把选中的文件复制进 App 文档目录；同名文件直接覆盖。返回落地后的文件名。
    ///
    /// 带外部权重的 ONNX（`UVDoc_grid.onnx` + `UVDoc_grid.onnx.data`）必须成对复制，
    /// 否则 ONNX Runtime 加载时会报外部数据缺失。这里在选 `.onnx` 时自动带上同目录的 `.data`。
    @discardableResult
    private func copyIntoModels(_ source: URL, companions: [URL] = []) async throws -> String {
        let needsScope = source.startAccessingSecurityScopedResource()
        defer {
            if needsScope { source.stopAccessingSecurityScopedResource() }
        }
        let fileName = source.lastPathComponent
        let destination = Self.modelsDirectory.appendingPathComponent(fileName)

        try await Task.detached(priority: .userInitiated) {
            try ONNXModelFiles.installCompanions(for: source, beside: destination, selected: companions)
            try ONNXModelFiles.install(source, at: destination)
        }.value
        return fileName
    }

    /// 真正导入之前，先把外部权重搬进沙盒；返回仍缺失的文件名。
    /// 用户没勾选 .data 时，同目录的兄弟文件在 iOS 安全作用域下通常读不到，
    /// 这时由调用方弹窗让用户补选，而不是静默降级。
    func prepareExternalData(for source: URL, selected: [URL], names: [String]) async throws -> [String] {
        let destination = Self.modelsDirectory.appendingPathComponent(source.lastPathComponent)
        let needsScope = source.startAccessingSecurityScopedResource()
        defer {
            if needsScope { source.stopAccessingSecurityScopedResource() }
        }
        try await Task.detached(priority: .userInitiated) {
            try ONNXModelFiles.installCompanions(for: source, beside: destination, selected: selected, names: names)
        }.value
        return names.filter { !ONNXModelFiles.isCompanionAvailable($0) }
    }

    /// 用户补选的 .data 按原名落地，ORT 按这个名字查找，不能改名。
    func installDataFiles(_ urls: [URL]) async throws {
        try await Task.detached(priority: .userInitiated) {
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                try ONNXModelFiles.install(url, at: Self.modelsDirectory.appendingPathComponent(url.lastPathComponent))
            }
        }.value
    }

    func importFile(from source: URL, into slot: ModelSlot, companions: [URL] = []) async throws {
        let fileName = try await copyIntoModels(source, companions: companions)
        switch slot {
        case .docaligner:
            docalignerName = fileName
            defaults.set(fileName, forKey: docalignerKey)
        case .orientation:
            orientationName = fileName
            defaults.set(fileName, forKey: orientationKey)
        case .uvdoc:
            uvdocName = fileName
            defaults.set(fileName, forKey: uvdocKey)
        case .docres:
            docresName = fileName
            defaults.set(fileName, forKey: docresKey)
        case .layout:
            layoutName = fileName
            defaults.set(fileName, forKey: layoutKey)
        case .vlm:
            vlmName = fileName
            defaults.set(fileName, forKey: vlmKey)
            autoDetectMMProj()
        case .translation:
            translationName = fileName
            defaults.set(fileName, forKey: translationKey)
        }
    }

    /// 视觉投影器是独立文件（*-mmproj.gguf），优先自动在同目录找，找不到再手动选。
    func autoDetectMMProj() {
        guard let vlmURL else { return }
        let directory = vlmURL.deletingLastPathComponent()
        let candidates = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let match = candidates.first { url in
            let lower = url.lastPathComponent.lowercased()
            return lower.hasSuffix(".gguf") && (lower.contains("mmproj") || lower.contains("mm_proj"))
        }
        guard let match else { return }
        mmprojName = match.lastPathComponent
        defaults.set(match.lastPathComponent, forKey: mmprojKey)
    }

    func selectMMProj(from source: URL) async throws {
        let fileName = try await copyIntoModels(source)
        mmprojName = fileName
        defaults.set(fileName, forKey: mmprojKey)
    }

    func clear(slot: ModelSlot) {
        switch slot {
        case .docaligner:
            docalignerName = nil
            defaults.removeObject(forKey: docalignerKey)
        case .orientation:
            orientationName = nil
            defaults.removeObject(forKey: orientationKey)
        case .uvdoc:
            uvdocName = nil
            defaults.removeObject(forKey: uvdocKey)
        case .docres:
            docresName = nil
            defaults.removeObject(forKey: docresKey)
        case .layout:
            layoutName = nil
            defaults.removeObject(forKey: layoutKey)
        case .vlm:
            vlmName = nil
            mmprojName = nil
            defaults.removeObject(forKey: vlmKey)
            defaults.removeObject(forKey: mmprojKey)
        case .translation:
            translationName = nil
            defaults.removeObject(forKey: translationKey)
        }
    }

    private func url(for name: String) -> URL? {
        let candidate = Self.modelsDirectory.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    private func clearMissingFiles() {
        if let name = docalignerName, url(for: name) == nil { docalignerName = nil }
        if let name = orientationName, url(for: name) == nil { orientationName = nil }
        if let name = uvdocName, url(for: name) == nil { uvdocName = nil }
        if let name = docresName, url(for: name) == nil { docresName = nil }
        if let name = layoutName, url(for: name) == nil { layoutName = nil }
        if let name = vlmName, url(for: name) == nil { vlmName = nil }
        if let name = mmprojName, url(for: name) == nil { mmprojName = nil }
        if let name = translationName, url(for: name) == nil { translationName = nil }
    }

    /// Windows + iTunes 文件共享只能把文件放进 Documents 根目录（不能建子目录），
    /// 所以启动时/手动扫描时把根目录里的 .onnx / .gguf 收进 Models/，并自动填槽。
    func rescanLooseModels() {
        let manager = FileManager.default
        guard let documents = manager.urls(for: .documentDirectory, in: .userDomainMask).first,
              let items = try? manager.contentsOfDirectory(at: documents, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return
        }

        for item in items {
            let isDirectory = (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            guard !isDirectory else { continue }
            let ext = item.pathExtension.lowercased()
            guard ext == "onnx" || ext == "gguf" else { continue }
            let destination = Self.modelsDirectory.appendingPathComponent(item.lastPathComponent)
            do {
                try ONNXModelFiles.installCompanions(for: item, beside: destination)
                if manager.fileExists(atPath: destination.path) {
                    _ = try manager.replaceItemAt(destination, withItemAt: item)
                } else {
                    try manager.moveItem(at: item, to: destination)
                }
            } catch {
                VLOCRLogging.note("模型收纳失败：\(item.lastPathComponent)，\(error.localizedDescription)", level: .warn)
            }
        }

        let models = (try? manager.contentsOfDirectory(at: Self.modelsDirectory, includingPropertiesForKeys: nil)) ?? []

        // 多个 .onnx 槽位按文件名区分（命名不规范时用户可在设置页手动指定）。
        let onnxFiles = models.filter { $0.pathExtension.lowercased() == "onnx" }
        let nameOf = { (url: URL) -> String in url.lastPathComponent.lowercased() }
        let isOrientation = { (u: URL) -> Bool in
            let n = nameOf(u)
            return n.contains("doc_ori") || n.contains("docori") || n.contains("orientation") || n.contains("doc-ori")
        }
        let isDocAligner = { (u: URL) -> Bool in
            let n = nameOf(u)
            return n.contains("docaligner") || n.contains("docalign")
        }
        let isUVDoc = { (u: URL) -> Bool in nameOf(u).contains("uvdoc") }
        let isDocRes = { (u: URL) -> Bool in nameOf(u).contains("docres") }
        let isLayout = { (u: URL) -> Bool in
            !isOrientation(u) && !isDocAligner(u) && !isUVDoc(u) && !isDocRes(u)
        }

        if docalignerName == nil, let f = onnxFiles.first(where: isDocAligner) {
            docalignerName = f.lastPathComponent; defaults.set(f.lastPathComponent, forKey: docalignerKey)
        }
        if orientationName == nil, let f = onnxFiles.first(where: isOrientation) {
            orientationName = f.lastPathComponent; defaults.set(f.lastPathComponent, forKey: orientationKey)
        }
        if uvdocName == nil, let f = onnxFiles.first(where: isUVDoc) {
            uvdocName = f.lastPathComponent; defaults.set(f.lastPathComponent, forKey: uvdocKey)
        }
        if docresName == nil, let f = onnxFiles.first(where: isDocRes) {
            docresName = f.lastPathComponent; defaults.set(f.lastPathComponent, forKey: docresKey)
        }
        if layoutName == nil, let f = onnxFiles.first(where: isLayout) {
            layoutName = f.lastPathComponent; defaults.set(f.lastPathComponent, forKey: layoutKey)
        }

        let ggufs = models.filter { $0.pathExtension.lowercased() == "gguf" }
        let isMMProj = { (u: URL) -> Bool in nameOf(u).contains("mmproj") }
        let isTranslation = { (u: URL) -> Bool in
            let n = nameOf(u)
            return n.contains("translate") || n.contains("translation")
                || n.contains("opus-mt") || n.contains("nllb")
                || n.hasPrefix("mt-") || n.contains("-mt-")
                // Hy-MT2 / Hy-MT3 的官方权重名形如 `Hy-MT3-1.8B-Q8_0.gguf`。
                || n.contains("hy-mt")
        }

        if translationName == nil,
           let f = ggufs.first(where: { isTranslation($0) && !isMMProj($0) }) {
            translationName = f.lastPathComponent; defaults.set(f.lastPathComponent, forKey: translationKey)
        }
        if vlmName == nil,
           let f = ggufs.first(where: { !isMMProj($0) && !isTranslation($0) }) {
            vlmName = f.lastPathComponent; defaults.set(f.lastPathComponent, forKey: vlmKey)
        }
        if mmprojName == nil, let f = ggufs.first(where: isMMProj) {
            mmprojName = f.lastPathComponent; defaults.set(f.lastPathComponent, forKey: mmprojKey)
        }
    }

    /// 旧版 `model.*` / `engine.*` key 一次性迁移到 `models.*` / `engine.vlm.*`。
    private func migrateLegacyKeysIfNeeded() {
        for pair in Self.legacyKeys {
            guard defaults.object(forKey: pair.new) == nil,
                  let value = defaults.object(forKey: pair.old) else { continue }
            defaults.set(value, forKey: pair.new)
            defaults.removeObject(forKey: pair.old)
        }
    }
}

// MARK: - 引擎装配

/// 阶段二（版面 + OCR VL）的常驻宿主：引擎只创建一次并缓存（对应后端「模型常驻、绝不在请求里实例化」）。
///
/// 只负责「按当前配置把阶段二装起来」；与其它阶段的互斥、失效由 `ModelStageDirector` 调度，
/// 业务代码通过 `stages.pipeline()` 取用，不直接调用这里的 `load` / `release`。
@MainActor
final class EngineHost: ObservableObject {

    /// 本宿主负责的阶段：阶段二。
    let stage = ModelStage.recognize

    @Published private(set) var isLoading = false

    private var pipeline: VLPipeline?
    /// 装载时用的签名；与当前配置对不上就是「已过期」，需要重装。
    private var loadedSignature = ""

    var isStageTwoLoaded: Bool { pipeline != nil }

    /// 阶段二装载（幂等）：签名未变时直接复用已常驻的引擎。
    ///
    /// 装载要几秒，这期间用户可能在设置里换了文件；返回后必须重算签名，
    /// 对不上就丢弃刚装好的引擎重装，否则常驻的是旧权重而签名却是旧的。
    func load(store: ModelStore) async throws -> VLPipeline {
        var attempt = 0
        while true {
            let current = signature(for: store)
            if let pipeline, current == loadedSignature {
                return pipeline
            }
            // 配置变了：先卸旧的再装新的，避免两套权重同时在内存里（8 GB 机型的硬约束）。
            if pipeline != nil { await release() }

            guard let layoutURL = store.layoutURL else {
                throw VLError("请先在「设置 → 模型文件」里选择版面分析模型。")
            }
            guard VLOCREngine.layoutEngineAvailable() else {
                throw VLError("当前构建未链接 onnxruntime.xcframework，无法进行版面分析。请先运行 scripts/bootstrap.sh。")
            }

            let localVlm = store.mode == .local
            if localVlm {
                guard store.vlmURL != nil, store.mmprojURL != nil else {
                    throw VLError("请先在「设置 → 模型文件」里选择 OCR 模型与视觉投影器。")
                }
                guard VLOCREngine.localVlmAvailable() else {
                    throw VLError("当前构建未链接 llama.xcframework（含 libmtmd）。请先运行 scripts/bootstrap.sh，或改用远程服务模式。")
                }
            }

            isLoading = true
            defer { isLoading = false }

            let vlmPath = localVlm ? store.vlmURL?.path : nil
            let mmprojPath = localVlm ? store.mmprojURL?.path : nil
            let engine = try await Task.detached(priority: .userInitiated) {
                try VLOCREngine(layoutPath: ONNXModelFiles.prepareForLoading(layoutURL),
                                orientationPath: nil,
                                vlmPath: vlmPath,
                                mmprojPath: mmprojPath)
            }.value

            if !localVlm {
                guard let url = URL(string: store.remoteBaseURL) else {
                    throw VLError("远程服务地址无效。")
                }
                _ = try engine.useRemoteService(baseURL: url, model: "PaddleOCR-VL")
            }

            if signature(for: store) != current {
                await Task.detached(priority: .utility) { _ = engine }.value
                attempt += 1
                if attempt >= 2 { throw VLError("模型配置在加载过程中发生变化，请重试。") }
                continue
            }

            VLOCRLogging.note("平台：版面使用已选 ONNX，逐块 OCR 使用\(localVlm ? "设备内模型与视觉投影器" : "远程服务")")
            let created = VLPipeline(engine: engine)
            pipeline = created
            loadedSignature = current
            return created
        }
    }

    /// 释放阶段二：把引擎交给后台线程析构（llama.cpp 释放 0.9B 权重不便宜）。
    func release() async {
        guard let dropped = pipeline else { return }
        pipeline = nil
        loadedSignature = ""
        VLOCRLogging.note("模型：\(stage.title) · 卸载（版面 + OCR）")
        await Task.detached(priority: .utility) { _ = dropped }.value
    }

    /// 已常驻的引擎是否仍对应当前配置（设置页换了模型 / 运行方式就过期）。
    func isUpToDate(store: ModelStore) -> Bool {
        guard pipeline != nil else { return true }
        return loadedSignature == signature(for: store)
    }

    /// 阶段二这次要加载什么：文件指纹 + 运行方式 + 远程地址。
    private func signature(for store: ModelStore) -> String {
        [
            ModelFileSignature.of(path: store.layoutURL?.path),
            ModelFileSignature.of(path: store.vlmURL?.path),
            ModelFileSignature.of(path: store.mmprojURL?.path),
            store.mode.rawValue,
            store.remoteBaseURL,
        ].joined(separator: "|")
    }
}
