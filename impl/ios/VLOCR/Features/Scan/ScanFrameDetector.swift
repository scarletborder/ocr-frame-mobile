import CoreImage
import ImageIO
import UIKit
import Vision

/// 一次框图结果的来源。UI 据此区分「系统框图」「外置模型」与「传统兜底」。
enum ScanFrameSource: Equatable {
    case vision
    case docaligner
    case mlsd
    /// 传统 OpenCV LSD 兜底（原方案 2 秒没结果时才出现）。
    case lsd

    var title: String {
        switch self {
        case .vision: return "系统框图"
        case .docaligner: return "docaligner"
        case .mlsd: return "M-LSD"
        case .lsd: return "传统 LSD 兜底"
        }
    }

    /// 外置模型（docaligner / M-LSD）—— 与「系统框图」相对。
    var isExternalModel: Bool { self == .docaligner || self == .mlsd }

    var isFallback: Bool { self == .lsd }
}

/// 文档边缘检测器：原方案优先，2 秒拿不到有效边框后用传统 OpenCV LSD 兜底。
///
/// 优先级规则（需求原文）：
///   · 任何方案都要有 OpenCV LSD 兜底；
///   · 原方案连续 2 秒给不出有效框图 → 同时启用 LSD，每帧都试，谁先给出有效四角就用谁；
///   · 原方案一旦重新给出有效框图，立即恢复「原方案优先」，LSD 退场。
/// 静图（拍照 / 选图）没有「2 秒」可等，直接「原方案失败就立刻试 LSD」。
final class ScanFrameDetector: @unchecked Sendable {
    /// 实例身份：相机页据此判断「检测器换了一个」。
    /// 不能用 `source`（它会随原方案 / 兜底切换而变），否则每次来源变化都会重置检测节流。
    let identity = UUID()
    private let mode: CaptureFrameMode
    private let engine: VLOCRScanEngine?
    private let context = CIContext(options: [.cacheIntermediates: false])

    /// 原方案连续失败多久之后启用兜底。
    private let fallbackDelay: TimeInterval = 2.0
    /// 最近一次原方案成功的时刻；兜底是否启用由它决定。
    private var lastPrimarySuccess = -Double.infinity
    /// 检测器创建时刻：一开始就没有原方案结果时，2 秒从这一刻起算。
    private let startedAt = ProcessInfo.processInfo.systemUptime
    /// 最近一次结果的来源（UI 读取）。
    private var currentSource: ScanFrameSource
    /// 上一次的「兜底是否启用」状态，只用于切换时打一行日志，避免每帧刷屏。
    private var fallbackEngaged = false
    private let lock = NSLock()

    /// 原方案本身（不含兜底）是什么。
    private var primarySource: ScanFrameSource {
        if engine != nil { return mode == .mlsd ? .mlsd : .docaligner }
        return .vision
    }

    /// 最近一次检测结果的来源。
    var source: ScanFrameSource {
        lock.withLock { currentSource }
    }

    /// 传统兜底是否已经接管（UI 用它提示「正在使用传统检测」）。
    var isUsingFallback: Bool { source.isFallback }

    init(mode: CaptureFrameMode, engine: VLOCRScanEngine? = nil) {
        self.mode = mode
        self.engine = engine
        self.currentSource = engine == nil ? .vision : (mode == .mlsd ? .mlsd : .docaligner)
    }

    func detect(_ image: CIImage, stillPhoto: Bool = false) throws -> [CGPoint]? {
        let extent = image.extent
        let longest = max(extent.width, extent.height)
        guard longest.isFinite, longest > 0 else { return nil }
        // 模型自己会缩到 256 / 320 / 512；这里只负责把 4K 帧先压下来，省掉无谓的解码开销。
        let limit: CGFloat = stillPhoto ? 960 : 640
        let scale = min(1, limit / longest)
        let resized = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let thumbnail = context.createCGImage(resized, from: resized.extent.integral) else { return nil }

        if let points = try primaryDetect(thumbnail), ScanFrameGeometry.isValid(points) {
            record(.primary)
            return points
        }

        // 原方案这一帧没给结果：够不够「连续 2 秒」由上次成功时刻决定。
        guard shouldRunFallback(stillPhoto: stillPhoto) else { return nil }
        let raw: [NSValue]? = (try? VLOCRScanEngine.detectCornersWithLSD(thumbnail)) ?? nil
        guard let raw else { return nil }
        let points = raw.map(\.cgPointValue)
        guard ScanFrameGeometry.isValid(points) else { return nil }
        record(.fallback)
        return points
    }

    // MARK: - 原方案

    private func primaryDetect(_ thumbnail: CGImage) throws -> [CGPoint]? {
        if let engine {
            let result: [NSValue]? = try engine.detectCorners(thumbnail)
            guard let result else { return nil }
            return result.map(\.cgPointValue)
        }
        let request = VNDetectDocumentSegmentationRequest()
        try VNImageRequestHandler(cgImage: thumbnail, options: [:]).perform([request])
        guard let observation = request.results?.first as? VNRectangleObservation else { return nil }
        return [observation.topLeft, observation.topRight, observation.bottomRight, observation.bottomLeft]
            .map { CGPoint(x: $0.x, y: 1 - $0.y) }
    }

    // MARK: - 兜底

    /// 原方案超过 2 秒没有有效结果时启用；静图不等这 2 秒（没有「预览」可等）。
    private func shouldRunFallback(stillPhoto: Bool) -> Bool {
        guard VLOCRScanEngine.lsdAvailable() else { return false }
        if stillPhoto { return true }
        let now = ProcessInfo.processInfo.systemUptime
        let since = lock.withLock { max(lastPrimarySuccess, startedAt) }
        return now - since >= fallbackDelay
    }

    private enum Outcome {
        case primary
        case fallback
    }

    private func record(_ outcome: Outcome) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.withLock {
            let previous = currentSource
            switch outcome {
            case .primary:
                lastPrimarySuccess = now
                currentSource = primarySource
                if fallbackEngaged {
                    fallbackEngaged = false
                    VLOCRLogging.note("扫描：\(primarySource.title) 恢复有效框图，停用传统 LSD 兜底")
                }
            case .fallback:
                currentSource = .lsd
                if !fallbackEngaged {
                    fallbackEngaged = true
                    VLOCRLogging.note("扫描：\(primarySource.title) 连续 \(Int(fallbackDelay)) 秒无有效框图，启用传统 LSD 兜底",
                                      level: .warn)
                }
            }
            if previous != currentSource {
                VLOCRLogging.note("扫描：框图来源切换为 \(currentSource.title)")
            }
        }
    }

    static func decodePhoto(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 4000,
                kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}
