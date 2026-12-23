//
//  ModelDownload.swift
//  「设置 → 模型文件」的模型下载目录与下载管理器。
//
//  - 目录只记录模型子仓库（https://huggingface.co/scb13/VLRecog）里的远端路径与
//    预期大小；下载源做成独立枚举，后续接国内镜像只需新增一个 case。
//  - 每个模型可以有多个文件（如 UVDoc 的 .onnx + .onnx.data），按顺序下载，
//    每个文件独立维护进度 / 速度 / ETA；界面按文件逐条展示进度条。
//  - 下载完成后先落到临时目录，再由调用方安装进 Documents/Models/。
//  - 许可证受限的模型（Moire-Zero / MZNet）不提供直接下载，只返回教程链接。
//

import Combine
import Foundation

// MARK: - 下载源

enum ModelDownloadSource: String, CaseIterable, Identifiable {
    case huggingFace

    var id: String { rawValue }

    var title: String {
        switch self {
        case .huggingFace: return "HuggingFace"
        }
    }

    /// 分支列表右侧展示的来源图标（复用外部账号页的官方标识）。
    var iconAssetName: String {
        switch self {
        case .huggingFace: return "HuggingFace"
        }
    }

    /// 由仓库名与仓库内相对路径构造下载地址。
    func resolveURL(repository: String, remotePath: String) -> URL? {
        let encodedPath = remotePath
            .split(separator: "/")
            .map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
            .joined(separator: "/")
        let encodedRepo = repository
            .split(separator: "/")
            .map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
            .joined(separator: "/")
        switch self {
        case .huggingFace:
            return URL(string: "https://huggingface.co/\(encodedRepo)/resolve/main/\(encodedPath)?download=true")
        }
    }
}

// MARK: - 下载目录

struct ModelDownloadFile: Identifiable, Equatable {
    let id = UUID()
    let remotePath: String
    let fileName: String
    let expectedBytes: Int64
}

/// 同一模型槽位下的一个可下载分支（例如 PaddleOCR-VL 原版 / 本项目 SFT 版本）。
struct ModelDownloadBranch: Identifiable, Equatable {
    let id: String
    let name: String
    /// HuggingFace 仓库名（`owner/name`），默认指向 `scb13/VLRecog`。
    let repository: String
    let files: [ModelDownloadFile]
    /// 该分支允许的下载源；分支列表右侧按顺序展示对应图标。
    let sources: [ModelDownloadSource]
}

enum ModelDownloadDescriptor {
    /// 有直接文件：先让用户选择一个分支，再选择下载源。
    case direct(branches: [ModelDownloadBranch])
    /// 许可证原因不能直接下载：只提供转换脚本仓库地址。
    case licenseRestricted(url: URL)
    /// 尚未配置下载源（例如其它识别方案的第三方模型）。
    case unavailable(String)
}

/// 下载目标：模型文件页的三类行。
enum ModelDownloadTarget: Equatable {
    case slot(ModelSlot)
    case recognize(scheme: RecognizeScheme, role: RecognizeModelRole)
    case demoire
}

enum ModelDownloadCatalog {
    /// 本项目的模型仓库。
    static let defaultRepository = "scb13/VLRecog"
    /// 上游 PaddleOCR-VL-1.8 原版 GGUF 仓库。
    static let upstreamVLRepository = "PaddlePaddle/PaddleOCR-VL-1.8-GGUF"
    /// Moire-Zero / MZNet 的转换脚本与 README 所在目录。
    static let licenseRestrictedURL = URL(string: "https://huggingface.co/scb13/VLRecog/tree/main/moire-zero-mznet")!

    static func descriptor(for target: ModelDownloadTarget) -> ModelDownloadDescriptor {
        switch target {
        case .slot(let slot):
            switch slot {
            case .docaligner:
                return direct([
                    branch("docaligner-lcnet100",
                           "DocAligner LCNet100",
                           files: [file("docaligner-lcnet100-onnx/docaligner-lcnet100.onnx",
                                        "docaligner-lcnet100.onnx", 4_767_987)])
                ])
            case .mlsd:
                return direct([
                    branch("mlsd-320-large-fp32",
                           "M-LSD 320 large（fp32）",
                           files: [file("mlsd-onnx/M-LSD_320_large_fp32.onnx",
                                        "M-LSD_320_large_fp32.onnx", 6_241_209)]),
                    branch("mlsd-320-tiny-fp16",
                           "M-LSD 320 tiny（fp16）",
                           files: [file("mlsd-onnx/M-LSD_320_tiny_fp16.onnx",
                                        "M-LSD_320_tiny_fp16.onnx", 2_561_768)]),
                    branch("mlsd-512-tiny-fp32",
                           "M-LSD 512 tiny（fp32）",
                           files: [file("mlsd-onnx/M-LSD_512_tiny_fp32.onnx",
                                        "M-LSD_512_tiny_fp32.onnx", 2_560_542)]),
                ])
            case .orientation:
                return direct([
                    branch("pp-lcnet-doc-ori",
                           "PP-LCNet_x1_0_doc_ori",
                           files: [file("pp-lcnet-x1-0-doc-ori-onnx/PP-LCNet_x1_0_doc_ori_onnx.onnx",
                                        "PP-LCNet_x1_0_doc_ori_onnx.onnx", 6_788_069)])
                ])
            case .uvdoc:
                return direct([
                    branch("uvdoc-grid",
                           "UVDoc_grid",
                           files: [
                               file("uvdoc-grid-onnx/UVDoc_grid.onnx", "UVDoc_grid.onnx", 242_890),
                               file("uvdoc-grid-onnx/UVDoc_grid.onnx.data", "UVDoc_grid.onnx.data", 31_588_352),
                           ])
                ])
            case .docres:
                return direct([
                    branch("docres",
                           "DocRes",
                           files: [file("docres-onnx/docres.onnx", "docres.onnx", 61_077_020)])
                ])
            case .layout:
                return descriptor(for: .recognize(scheme: .vl, role: .layout))
            case .vlm:
                return descriptor(for: .recognize(scheme: .vl, role: .vlm))
            case .demoire:
                return .licenseRestricted(url: licenseRestrictedURL)
            default:
                return .unavailable("「\(slot.title)」暂未提供应用内下载源。")
            }
        case .recognize(let scheme, let role):
            guard scheme.isVLLine else {
                return .unavailable("「\(scheme.title)」方案的模型暂未提供应用内下载源。")
            }
            switch role {
            case .layout:
                return direct([
                    branch("pp-doclayout-v4",
                           "PP-DocLayout V4（PP-DocLayoutV4）",
                           files: [file("pp-doclayout-v4-onnx/PP-DocLayoutV4.onnx",
                                        "PP-DocLayoutV4.onnx", 136_864_450)])
                ])
            case .vlm:
                guard scheme == .vl else {
                    return .unavailable("「\(scheme.title)」方案的模型暂未提供应用内下载源。")
                }
                return direct([
                    branch("paddleocr-vl-1.8-original",
                           "PaddleOCR-VL-1.8 原版",
                           repository: upstreamVLRepository,
                           files: [file("PaddleOCR-VL-1.8-GGUF.gguf",
                                        "PaddleOCR-VL-1.8-GGUF.gguf", 935_768_736)]),
                    branch("paddleocr-vl-1.8-epoch12-sft",
                           "PaddleOCR-VL-1.8 epoch12 SFT（本项目）",
                           files: [file("paddleocr-vl-1.8-epoch12-gguf/PaddleOCR-VL-1.8-epoch12-BF16.gguf",
                                        "PaddleOCR-VL-1.8-epoch12-BF16.gguf", 935_768_192)]),
                ])
            case .mmproj:
                guard scheme == .vl else {
                    return .unavailable("「\(scheme.title)」方案的模型暂未提供应用内下载源。")
                }
                return direct([
                    branch("paddleocr-vl-1.8-original-mmproj",
                           "PaddleOCR-VL-1.8 原版（视觉投影器）",
                           repository: upstreamVLRepository,
                           files: [file("PaddleOCR-VL-1.8-GGUF-mmproj.gguf",
                                        "PaddleOCR-VL-1.8-GGUF-mmproj.gguf", 881_770_560)]),
                    branch("paddleocr-vl-1.8-epoch12-sft-mmproj",
                           "PaddleOCR-VL-1.8 epoch12 SFT（视觉投影器）",
                           files: [file("paddleocr-vl-1.8-epoch12-gguf/PaddleOCR-VL-1.8-epoch12-BF16-mmproj.gguf",
                                        "PaddleOCR-VL-1.8-epoch12-BF16-mmproj.gguf", 881_770_080)]),
                ])
            }
        case .demoire:
            return .licenseRestricted(url: licenseRestrictedURL)
        }
    }

    private static func direct(_ branches: [ModelDownloadBranch]) -> ModelDownloadDescriptor {
        .direct(branches: branches)
    }

    private static func branch(_ id: String,
                               _ name: String,
                               repository: String = defaultRepository,
                               files: [ModelDownloadFile],
                               sources: [ModelDownloadSource] = [.huggingFace]) -> ModelDownloadBranch {
        ModelDownloadBranch(id: id, name: name, repository: repository, files: files, sources: sources)
    }

    private static func file(_ remotePath: String, _ fileName: String, _ bytes: Int64) -> ModelDownloadFile {
        ModelDownloadFile(remotePath: remotePath, fileName: fileName, expectedBytes: bytes)
    }
}

// MARK: - 下载前可用性

enum ModelDownloadAvailability: Equatable {
    case checking
    case available
    case unavailable(String)

    var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    var isChecking: Bool {
        if case .checking = self { return true }
        return false
    }

    var unavailableReason: String? {
        if case .unavailable(let reason) = self { return reason }
        return nil
    }
}

extension ModelDownloadBranch {
    func availabilityKey(for source: ModelDownloadSource) -> String {
        "\(source.rawValue)|\(repository)|\(id)"
    }
}

private final class ModelDownloadProbeDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// 下载前探测：只发 HEAD 且不跟随重定向。
/// 公开文件的 302 指向 CDN；受审批保护的仓库会直接返回 401/403（GatedRepo），
/// 因此不会把 121 字节错误页面当成模型，也能在分支 / 下载源列表提前标灰。
@MainActor
enum ModelDownloadAvailabilityChecker {
    static func check(branch: ModelDownloadBranch,
                      source: ModelDownloadSource) async -> ModelDownloadAvailability {
        let token = try? await ExternalAccountStore.shared.validAccessToken()
        let signedIn = !(token ?? "").isEmpty
        guard !branch.files.isEmpty else {
            return .unavailable("该模型没有可下载的文件。")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 25
        configuration.timeoutIntervalForResource = 40
        let session = URLSession(configuration: configuration,
                                 delegate: ModelDownloadProbeDelegate(),
                                 delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        for file in branch.files {
            guard let url = source.resolveURL(repository: branch.repository,
                                              remotePath: file.remotePath) else {
                return .unavailable("下载地址无效。")
            }
            var request = URLRequest(url: url)
            request.httpMethod = "HEAD"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
            if let token, !token.isEmpty {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            do {
                let (_, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    return .unavailable("下载源响应无效。")
                }
                let result = evaluate(http: http, signedIn: signedIn)
                if result.isAvailable { continue }
                return result
            } catch {
                return .unavailable("无法检查下载权限，请检查网络后重试。")
            }
        }
        return .available
    }

    private static func evaluate(http: HTTPURLResponse,
                                 signedIn: Bool) -> ModelDownloadAvailability {
        let status = http.statusCode
        let code = (http.value(forHTTPHeaderField: "X-Error-Code") ?? "").lowercased()
        let mime = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        func loginMessage() -> String {
            signedIn
                ? "当前 HuggingFace 账号尚未获得该仓库的访问审批，请先申请并等待通过。"
                : "需要先登录 HuggingFace 账号，或该仓库尚未批准访问申请。"
        }
        if (200..<300).contains(status) {
            if mime.contains("text/html")
                || mime.contains("text/plain")
                || mime.contains("application/json") {
                return .unavailable(loginMessage())
            }
            let length = http.expectedContentLength
            if length > 0 && length < 1024 {
                return .unavailable("下载源返回了错误页面，而不是模型文件。")
            }
            return .available
        }
        if [301, 302, 303, 307, 308].contains(status) {
            let location = (http.value(forHTTPHeaderField: "Location") ?? "").lowercased()
            if location.isEmpty {
                return .unavailable("下载源未给出有效跳转地址。")
            }
            if location.contains("/login")
                || location.contains("/join")
                || location.contains("/oauth")
                || location.contains("next=") {
                return .unavailable(loginMessage())
            }
            return .available
        }
        if status == 401 {
            return .unavailable(loginMessage())
        }
        if status == 403 {
            if code.contains("gated") || code.contains("access") || signedIn {
                return .unavailable("当前账号没有该仓库的下载权限，请先申请并等待审批。")
            }
            return .unavailable(loginMessage())
        }
        if status == 404 || code.contains("reponotfound") {
            return .unavailable("仓库或模型文件不存在。")
        }
        if status == 429 {
            return .unavailable("请求过于频繁，请稍后重试。")
        }
        return .unavailable("下载源暂时不可用，请稍后重试。")
    }
}

// MARK: - 进度状态

enum ModelDownloadFileStatus {
    case waiting
    case downloading
    case paused
    case completed
    case cancelled
    case failed
}

struct ModelDownloadFileState: Identifiable {
    let id = UUID()
    let file: ModelDownloadFile
    var downloaded: Int64 = 0
    var total: Int64
    var speed: Double = 0
    var eta: TimeInterval?
    var status: ModelDownloadFileStatus = .waiting

    init(file: ModelDownloadFile) {
        self.file = file
        self.total = file.expectedBytes
    }

    var progress: Double {
        guard total > 0 else { return 0 }
        return min(max(Double(downloaded) / Double(total), 0), 1)
    }
}

enum ModelDownloadFormat {
    static func bytes(_ value: Int64) -> String {
        if value < 1024 { return "\(value) B" }
        let kb = Double(value) / 1024
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024
        if mb < 1024 { return String(format: "%.1f MB", mb) }
        return String(format: "%.2f GB", mb / 1024)
    }

    static func speed(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond > 0, bytesPerSecond.isFinite else { return "--" }
        return "\(bytes(Int64(bytesPerSecond)))/s"
    }

    static func eta(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "--" }
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total)秒" }
        let minutes = total / 60
        let remainder = total % 60
        if minutes < 60 { return "\(minutes)分\(remainder)秒" }
        return "\(minutes / 60)小时\(minutes % 60)分"
    }
}

private enum ModelDownloadContentValidator {
    static func looksLikeErrorPage(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: 512)) ?? Data()
        guard let sample = String(data: data, encoding: .utf8) else { return false }
        let text = sample.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return text.hasPrefix("<!doctype html")
            || text.hasPrefix("<html")
            || text.hasPrefix("{")
            || text.hasPrefix("access to model")
    }
}

// MARK: - 单个下载任务

/// 一个模型下载任务：内部按文件顺序下载，可独立暂停 / 恢复 / 终止。
/// URLSession 的 delegateQueue 固定为主队列，因此 @Published 更新都在主线程。
final class ModelDownloadJob: NSObject, ObservableObject, Identifiable, URLSessionDownloadDelegate {

    enum Phase {
        case idle
        case preparing
        case downloading
        case paused
        case installing
        case completed
        case failed
        case cancelled
    }

    let id = UUID()
    let title: String
    let branchName: String
    let sourceTitle: String
    let createdAt = Date()

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var files: [ModelDownloadFileState] = []
    @Published private(set) var errorMessage: String?

    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private let source: ModelDownloadSource
    private let repository: String
    private var accessToken: String?
    private var tokenPrepared = false
    private var tempDir: URL?
    private var installHandler: (@MainActor (URL) async throws -> Void)?
    private var currentIndex = 0
    private var currentTaskIdentifier: Int?
    private var currentFileName: String?
    private var pendingHTTPError: String?

    private var lastSampleTime: TimeInterval?
    private var lastSampleBytes: Int64 = 0
    private var smoothedSpeed: Double = 0

    init(title: String,
         branch: ModelDownloadBranch,
         source: ModelDownloadSource,
         install: @escaping @MainActor (URL) async throws -> Void) {
        self.title = title
        self.branchName = branch.name
        self.sourceTitle = source.title
        self.source = source
        self.repository = branch.repository
        self.files = branch.files.map { ModelDownloadFileState(file: $0) }
        self.installHandler = install
        super.init()
    }

    deinit {
        session?.invalidateAndCancel()
        if let dir = tempDir {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    var isPaused: Bool { phase == .paused }
    var isInstalling: Bool { phase == .installing }
    var isFinished: Bool {
        switch phase {
        case .completed, .failed, .cancelled: return true
        default: return false
        }
    }
    var canPause: Bool { phase == .preparing || phase == .downloading }
    var canResume: Bool { phase == .paused }
    var canTerminate: Bool {
        phase == .preparing || phase == .downloading || phase == .paused
    }

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }

    private func invalidateSession() {
        session?.invalidateAndCancel()
        session = nil
        task = nil
    }

    func start() {
        guard phase == .idle else { return }
        errorMessage = nil
        guard !files.isEmpty else {
            fail("没有可下载的文件。")
            return
        }
        do {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("VLOCRModelDownloads", isDirectory: true)
                .appendingPathComponent(id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            tempDir = root
        } catch {
            fail("无法创建下载目录：\(error.localizedDescription)")
            return
        }
        phase = .preparing
        session = makeSession()

        Task { @MainActor [weak self] in
            let token = try? await ExternalAccountStore.shared.validAccessToken()
            guard let self else { return }
            self.accessToken = token
            self.tokenPrepared = true
            if self.phase == .preparing {
                self.beginNext()
            }
        }
    }

    func pause() {
        guard canPause else { return }
        phase = .paused
        task?.suspend()
        if currentIndex < files.count, files[currentIndex].status == .downloading {
            files[currentIndex].status = .paused
            files[currentIndex].speed = 0
            files[currentIndex].eta = nil
        }
    }

    func resume() {
        guard canResume else { return }
        if let task, currentTaskIdentifier != nil {
            phase = .downloading
            if currentIndex < files.count, files[currentIndex].status == .paused {
                files[currentIndex].status = .downloading
            }
            lastSampleTime = Date().timeIntervalSinceReferenceDate
            lastSampleBytes = currentIndex < files.count ? files[currentIndex].downloaded : 0
            smoothedSpeed = 0
            task.resume()
        } else if tokenPrepared {
            phase = .downloading
            beginNext()
        } else {
            // 令牌还没取回：先回到准备中，等 start() 里的令牌任务完成后自动开始。
            phase = .preparing
        }
    }

    func terminate() {
        guard canTerminate else { return }
        phase = .cancelled
        currentTaskIdentifier = nil
        let runningTask = task
        task = nil
        runningTask?.cancel()
        invalidateSession()
        installHandler = nil
        for index in files.indices {
            switch files[index].status {
            case .downloading, .paused, .waiting:
                files[index].status = .cancelled
                files[index].speed = 0
                files[index].eta = nil
            default:
                break
            }
        }
        cleanupTemp()
    }

    private func beginNext() {
        guard phase == .preparing || phase == .downloading else { return }
        guard currentIndex < files.count else {
            finishDownloading()
            return
        }
        phase = .downloading
        let file = files[currentIndex].file
        guard let url = source.resolveURL(repository: repository, remotePath: file.remotePath) else {
            fail("无法构造下载地址：\(file.remotePath)")
            return
        }

        files[currentIndex].status = .downloading
        files[currentIndex].downloaded = 0
        files[currentIndex].speed = 0
        files[currentIndex].eta = nil
        currentFileName = file.fileName
        pendingHTTPError = nil
        lastSampleTime = Date().timeIntervalSinceReferenceDate
        lastSampleBytes = 0
        smoothedSpeed = 0

        var request = URLRequest(url: url)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        if let token = accessToken, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        guard let session else {
            fail("下载会话已失效，请重试。")
            return
        }
        let task = session.downloadTask(with: request)
        self.task = task
        currentTaskIdentifier = task.taskIdentifier
        task.resume()
    }

    private func finishDownloading() {
        guard let directory = tempDir else {
            fail("下载目录丢失，请重试。")
            return
        }
        invalidateSession()
        phase = .installing
        let handler = installHandler
        installHandler = nil
        Task { @MainActor [weak self] in
            do {
                guard let handler else { throw VLError("缺少安装步骤。") }
                try await handler(directory)
                guard let self, self.phase == .installing else { return }
                self.cleanupTemp()
                self.phase = .completed
            } catch {
                self?.fail("安装模型失败：\(error.localizedDescription)")
            }
        }
    }

    private func fail(_ message: String) {
        guard phase != .cancelled, phase != .completed else { return }
        for index in files.indices where files[index].status == .downloading || files[index].status == .paused {
            files[index].status = .failed
            files[index].speed = 0
            files[index].eta = nil
        }
        errorMessage = message
        phase = .failed
        currentTaskIdentifier = nil
        installHandler = nil
        invalidateSession()
        cleanupTemp()
    }

    private func cleanupTemp() {
        if let dir = tempDir {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDir = nil
    }

    private func httpErrorMessage(_ status: Int) -> String {
        switch status {
        case 401, 403:
            return "无法下载：需要 HuggingFace 登录或仓库访问授权。请到「设置 → 外部账号」登录，并确认账号已获得该仓库访问权限。"
        case 404:
            return "下载失败：仓库中找不到该模型文件（404）。"
        case 429:
            return "下载失败：请求过于频繁（429），请稍后重试。"
        default:
            return "下载失败：服务器返回 HTTP \(status)。"
        }
    }

    static func clearDownloadCache() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("VLOCRModelDownloads", isDirectory: true)
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - URLSessionDownloadDelegate

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let id = currentTaskIdentifier, id == downloadTask.taskIdentifier else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.allow)
            return
        }
        guard (200..<300).contains(http.statusCode) else {
            pendingHTTPError = httpErrorMessage(http.statusCode)
            completionHandler(.cancel)
            return
        }
        let mime = (http.value(forHTTPHeaderField: "Content-Type") ?? http.mimeType ?? "").lowercased()
        if mime.contains("text/html")
            || mime.contains("text/plain")
            || mime.contains("application/json") {
            pendingHTTPError = "下载源返回了错误页面，而不是模型文件。请确认已登录 HuggingFace 并获得仓库访问审批。"
            completionHandler(.cancel)
            return
        }
        if response.expectedContentLength > 0 && response.expectedContentLength < 1024 {
            pendingHTTPError = "下载源返回了错误页面，而不是模型文件。"
            completionHandler(.cancel)
            return
        }
        if currentIndex < files.count {
            let expected = files[currentIndex].file.expectedBytes
            if response.expectedContentLength > 0,
               expected > 0,
               response.expectedContentLength != expected {
                pendingHTTPError = "下载文件大小与预期不符（可能模型文件已更新，或下载源返回了错误页面）。"
                completionHandler(.cancel)
                return
            }
            var state = files[currentIndex]
            state.total = expected > 0 ? expected : response.expectedContentLength
            files[currentIndex] = state
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard let id = currentTaskIdentifier, id == downloadTask.taskIdentifier,
              currentIndex < files.count else { return }
        var state = files[currentIndex]
        if totalBytesExpectedToWrite > 0 {
            state.total = totalBytesExpectedToWrite
        }
        state.downloaded = totalBytesWritten
        files[currentIndex] = state
        updateSpeed(at: currentIndex, written: totalBytesWritten)
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let id = currentTaskIdentifier, id == downloadTask.taskIdentifier else { return }
        currentTaskIdentifier = nil
        task = nil

        guard let directory = tempDir, let name = currentFileName else {
            fail("下载目录丢失，请重试。")
            return
        }
        let destination = directory.appendingPathComponent(name)
        let expected = currentIndex < files.count ? files[currentIndex].file.expectedBytes : 0
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: location.path)
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            if expected > 0 && size != expected {
                throw VLError("下载文件大小与预期不符（可能模型文件已更新，或下载源返回了错误页面）。")
            }
            if ModelDownloadContentValidator.looksLikeErrorPage(at: location) {
                throw VLError("下载源返回了错误页面，而不是模型文件。")
            }
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            fail(error.localizedDescription)
            return
        }

        if currentIndex < files.count {
            var state = files[currentIndex]
            if state.total <= 0 { state.total = state.downloaded }
            state.downloaded = state.total
            state.speed = 0
            state.eta = nil
            state.status = .completed
            files[currentIndex] = state
        }
        currentIndex += 1
        if phase == .paused { return }
        DispatchQueue.main.async { [weak self] in
            self?.beginNext()
        }
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didCompleteWithError error: Error?) {
        guard let id = currentTaskIdentifier, id == downloadTask.taskIdentifier else { return }
        if let message = pendingHTTPError {
            fail(message)
            return
        }
        if let error {
            let code = (error as NSError).code
            if code == NSURLErrorCancelled {
                if phase == .downloading {
                    fail("下载中断，请重试。")
                }
                return
            }
            fail("下载失败：\(error.localizedDescription)")
            return
        }
        fail("下载意外结束，请重试。")
    }

    private func updateSpeed(at index: Int, written: Int64) {
        let now = Date().timeIntervalSinceReferenceDate
        if let last = lastSampleTime {
            let elapsed = now - last
            if elapsed >= 0.25 {
                let delta = written - lastSampleBytes
                if delta > 0 {
                    let instant = Double(delta) / elapsed
                    smoothedSpeed = smoothedSpeed <= 0 ? instant : smoothedSpeed * 0.7 + instant * 0.3
                }
                lastSampleTime = now
                lastSampleBytes = written
            }
        } else {
            lastSampleTime = now
            lastSampleBytes = written
        }

        guard index < files.count else { return }
        var state = files[index]
        state.speed = smoothedSpeed
        if smoothedSpeed > 1, state.total > written {
            state.eta = Double(state.total - written) / smoothedSpeed
        } else {
            state.eta = nil
        }
        files[index] = state
    }
}

// MARK: - 全局下载中心

/// 模型文件页与下载管理页共用的状态源：多个下载任务并行存在，各自暂停 / 恢复 / 终止。
final class ModelDownloadCenter: NSObject, ObservableObject {

    static let shared = ModelDownloadCenter()

    @Published private(set) var jobs: [ModelDownloadJob] = []
    private var cancellables: [UUID: AnyCancellable] = [:]

    private override init() {
        super.init()
    }

    /// 仅统计当前真正处于下载中的文件；等待、暂停、已完成、失败、已终止都不计入。
    var activeFileCount: Int {
        jobs.reduce(0) { partial, job in
            partial + job.files.filter { $0.status == .downloading }.count
        }
    }

    var hasInstallingJob: Bool {
        jobs.contains { $0.isInstalling }
    }

    @discardableResult
    func start(title: String,
               branch: ModelDownloadBranch,
               source: ModelDownloadSource,
               install: @escaping @MainActor (URL) async throws -> Void) -> ModelDownloadJob {
        let job = ModelDownloadJob(title: title, branch: branch, source: source, install: install)
        let id = job.id
        cancellables[id] = job.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        jobs.insert(job, at: 0)
        objectWillChange.send()
        job.start()
        return job
    }

    func pause(_ job: ModelDownloadJob) {
        job.pause()
    }

    func resume(_ job: ModelDownloadJob) {
        job.resume()
    }

    func terminate(_ job: ModelDownloadJob) {
        job.terminate()
    }

    /// 清空列表并删除下载缓存目录；不会删除已经安装到 Models/ 的模型。
    func clearAll() {
        guard !hasInstallingJob else { return }
        for job in jobs {
            job.terminate()
        }
        for cancellable in cancellables.values {
            cancellable.cancel()
        }
        cancellables.removeAll()
        jobs.removeAll()
        objectWillChange.send()
        ModelDownloadJob.clearDownloadCache()
    }
}
