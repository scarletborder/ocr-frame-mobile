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

// MARK: - 进度状态

enum ModelDownloadFileStatus {
    case waiting
    case downloading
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

// MARK: - 下载管理器

/// 顺序下载一个模型的全部文件；每个文件单独汇报进度、速度与 ETA。
/// URLSession 的 delegateQueue 固定为主队列，因此 @Published 更新都在主线程。
final class ModelDownloadManager: NSObject, ObservableObject, URLSessionDownloadDelegate {

    enum Phase {
        case idle
        case preparing
        case downloading
        case installing
        case completed
        case failed
        case cancelled
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var files: [ModelDownloadFileState] = []
    @Published private(set) var errorMessage: String?

    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var source: ModelDownloadSource = .huggingFace
    private var repository: String = ModelDownloadCatalog.defaultRepository
    private var accessToken: String?
    private var tempDir: URL?
    private var installHandler: (@MainActor (URL) async throws -> Void)?
    private var currentIndex = 0
    private var currentTaskIdentifier: Int?
    private var currentFileName: String?
    private var pendingHTTPError: String?

    private var lastSampleTime: TimeInterval?
    private var lastSampleBytes: Int64 = 0
    private var smoothedSpeed: Double = 0

    deinit {
        session?.invalidateAndCancel()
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

    var isActive: Bool {
        switch phase {
        case .preparing, .downloading, .installing: return true
        default: return false
        }
    }

    var canCancel: Bool {
        phase == .preparing || phase == .downloading
    }

    var isFinished: Bool {
        switch phase {
        case .completed, .failed, .cancelled: return true
        default: return false
        }
    }

    func start(files: [ModelDownloadFile],
               repository: String,
               source: ModelDownloadSource,
               install: @escaping @MainActor (URL) async throws -> Void) {
        if isActive { cancel() }
        cleanupTemp()

        self.source = source
        self.repository = repository
        self.installHandler = install
        self.files = files.map { ModelDownloadFileState(file: $0) }
        self.errorMessage = nil
        self.accessToken = nil
        self.currentIndex = 0
        self.currentTaskIdentifier = nil
        self.currentFileName = nil
        self.pendingHTTPError = nil
        invalidateSession()
        session = makeSession()

        guard !files.isEmpty else {
            fail("没有可下载的文件。")
            return
        }

        do {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("VLOCRModelDownloads", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            tempDir = root
        } catch {
            fail("无法创建下载目录：\(error.localizedDescription)")
            return
        }

        phase = .preparing

        // 受控/私有仓库需要 Bearer token；未登录时按匿名请求，401/403 时给出可行动提示。
        Task { @MainActor [weak self] in
            let token = try? await ExternalAccountStore.shared.validAccessToken()
            guard let self, self.phase == .preparing else { return }
            self.accessToken = token
            self.beginNext()
        }
    }

    func cancel() {
        guard isActive else { return }
        phase = .cancelled
        task?.cancel()
        currentTaskIdentifier = nil
        for index in files.indices where files[index].status == .downloading {
            files[index].status = .cancelled
            files[index].speed = 0
            files[index].eta = nil
        }
        invalidateSession()
        cleanupTemp()
    }

    func reset() {
        if isActive { cancel() }
        phase = .idle
        files = []
        errorMessage = nil
        installHandler = nil
        accessToken = nil
        currentTaskIdentifier = nil
        currentFileName = nil
        pendingHTTPError = nil
        invalidateSession()
        cleanupTemp()
    }

    // MARK: - 顺序下载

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
        Task { @MainActor [weak self] in
            do {
                guard let handler else { throw VLError("缺少安装步骤。") }
                try await handler(directory)
                guard let self else { return }
                self.cleanupTemp()
                self.phase = .completed
            } catch {
                self?.fail("安装模型失败：\(error.localizedDescription)")
            }
        }
    }

    private func fail(_ message: String) {
        for index in files.indices where files[index].status == .downloading {
            files[index].status = .failed
            files[index].speed = 0
            files[index].eta = nil
        }
        errorMessage = message
        phase = .failed
        currentTaskIdentifier = nil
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
        // 3xx 交给 URLSession 自动跟随重定向（HuggingFace resolve 会 302 到 CDN）。
        guard (200..<400).contains(http.statusCode) else {
            pendingHTTPError = httpErrorMessage(http.statusCode)
            completionHandler(.cancel)
            return
        }
        if response.expectedContentLength > 0, currentIndex < files.count {
            var state = files[currentIndex]
            state.total = response.expectedContentLength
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

        guard let directory = tempDir, let name = currentFileName else {
            fail("下载目录丢失，请重试。")
            return
        }
        let destination = directory.appendingPathComponent(name)
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            fail("保存下载文件失败：\(error.localizedDescription)")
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
                    phase = .cancelled
                    currentTaskIdentifier = nil
                    cleanupTemp()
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
