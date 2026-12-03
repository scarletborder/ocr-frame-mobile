import CoreImage
import ImageIO
import UIKit
import UniformTypeIdentifiers

enum EnhancePreset: Int, CaseIterable, Identifiable {
    case original, classical, modern, crispBW, deepRescue, archival, demoire

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .original: return "原图"
        case .classical: return "古典文献"
        case .modern: return "现代文档"
        case .crispBW: return "清晰黑白"
        case .demoire: return "去摩尔纹"
        case .deepRescue: return "重度模糊"
        case .archival: return "档案原貌"
        }
    }

    var subtitle: String {
        switch self {
        case .original: return "不处理"
        case .classical: return "轻微提亮和锐化，保留细小注音点"
        case .modern: return "增白 + 去阴影，保留红章与彩色图表"
        case .crispBW: return "高对比黑白，打印省墨"
        case .demoire: return "当前版本暂未启用（缺少去摩尔纹模型）"
        case .deepRescue: return "强锐化 + 对比度提升，用于模糊/残损"
        case .archival: return "只做几何矫正与轻微提亮，保留原色"
        }
    }

    var docResTask: String? {
        switch self {
        case .modern: return "appearance"
        case .deepRescue: return "deblurring"
        default: return nil
        }
    }

    var isEnabled: Bool { self != .demoire }

    var thumbnail: String {
        switch self {
        case .original, .demoire: return "enhance-original"
        case .classical: return "enhance-classical"
        case .modern: return "enhance-modern"
        case .crispBW: return "enhance-crisp-bw"
        case .deepRescue: return "enhance-deep-rescue"
        case .archival: return "enhance-archival"
        }
    }
}

extension VLOCRScanEngine: @unchecked Sendable {}

private final class ScanCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() { lock.withLock { cancelled = true } }
    var isCancelled: Bool { lock.withLock { cancelled } }
}

final class ScanProcessor: ObservableObject {
    private let workQueue = DispatchQueue(label: "VLOCR.scan", qos: .userInitiated)
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let enhancementDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("VLOCR-enhance-\(UUID().uuidString)", isDirectory: true)

    deinit {
        try? FileManager.default.removeItem(at: enhancementDirectory)
    }

    private func run<Output>(_ operation: @escaping () -> Output) async -> Output {
        await withCheckedContinuation { continuation in
            workQueue.async {
                continuation.resume(returning: autoreleasepool(invoking: operation))
            }
        }
    }

    func makeDetector(mode: CaptureFrameMode, path: String?) async -> ScanFrameDetector? {
        VLOCRLogging.note("扫描：开始检查前置引擎，框图设置 \(mode.title)")
        return await run {
            switch mode {
            case .none: return nil
            case .vision: return ScanFrameDetector()
            case .docaligner:
                if let path, let engine = Self.loadEngine(stage: "外置框图", docaligner: path) {
                    return ScanFrameDetector(engine: engine)
                }
                VLOCRLogging.note("扫描：外置框图不可用，退回 Vision", level: .warn)
                return ScanFrameDetector()
            }
        }
    }

    private static func loadEngine(stage: String, docaligner: String? = nil, orientation: String? = nil,
                                   uvdoc: String? = nil, docres: String? = nil) -> VLOCRScanEngine? {
        guard VLOCREngine.scanEngineAvailable() else {
            VLOCRLogging.note("扫描：\(stage)未运行，前置引擎未链接", level: .warn)
            return nil
        }
        let started = ProcessInfo.processInfo.systemUptime
        do {
            func prepare(_ path: String?) throws -> String? {
                try path.map { try ONNXModelFiles.prepareForLoading(URL(fileURLWithPath: $0)) }
            }
            VLOCRLogging.note("扫描：开始加载\(stage)模型")
            let engine = try VLOCRScanEngine(docalignerPath: prepare(docaligner), orientationPath: prepare(orientation),
                                            uvdocPath: prepare(uvdoc), docresPath: prepare(docres))
            let millis = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            VLOCRLogging.note("扫描：\(stage)会话初始化 \(millis) ms")
            return engine
        } catch {
            VLOCRLogging.note("扫描：\(stage)加载失败：\(error.localizedDescription)", level: .warn)
            return nil
        }
    }

    func normalizedImage(_ image: UIImage) async -> UIImage? {
        await run {
            guard let cgImage = ImageTools.normalizedCGImage(from: image) else { return nil }
            return UIImage(cgImage: cgImage)
        }
    }

    func detectCorners(_ image: UIImage, detector: ScanFrameDetector) async -> [CGPoint]? {
        await run {
            guard let cg = image.cgImage else { return nil }
            let started = ProcessInfo.processInfo.systemUptime
            do {
                let points = try detector.detect(CIImage(cgImage: cg), stillPhoto: true)
                let millis = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                VLOCRLogging.note("扫描：照片框图 \(detector.source.title)，\(millis) ms，\(points == nil ? "无有效四角" : "已找到四角")")
                return points
            } catch {
                VLOCRLogging.note("扫描：照片框图 \(detector.source.title) 未采用：\(error.localizedDescription)", level: .warn)
                return nil
            }
        }
    }

    func rectify(_ image: UIImage, quad: [CGPoint]) async -> UIImage? {
        guard ScanFrameGeometry.isValid(quad), let cg = image.cgImage else { return nil }
        return await run { [self] in
            let input = CIImage(cgImage: cg)
            let points = quad.map { CGPoint(x: $0.x * input.extent.width, y: (1 - $0.y) * input.extent.height) }
            guard let filter = CIFilter(name: "CIPerspectiveCorrection") else { return nil }
            filter.setValue(input, forKey: kCIInputImageKey)
            for (name, point) in zip(["inputTopLeft", "inputTopRight", "inputBottomRight", "inputBottomLeft"], points) {
                filter.setValue(CIVector(cgPoint: point), forKey: name)
            }
            guard let result = filter.outputImage, !result.extent.isEmpty, !result.extent.isInfinite else { return nil }
            return ciContext.createCGImage(result, from: result.extent).map { UIImage(cgImage: $0) }
        }
    }

    func orient(_ image: UIImage, path: String?) async -> UIImage {
        guard let path else {
            VLOCRLogging.note("扫描：未配置方向模型，跳过方向分类")
            return image
        }
        return await run { [self] in
            guard let cg = image.cgImage, let engine = Self.loadEngine(stage: "方向分类", orientation: path) else { return image }
            let angle = engine.orientAngle(on: cg)
            let orientation: CGImagePropertyOrientation
            switch angle {
            case 90: orientation = .left
            case 180: orientation = .down
            case 270: orientation = .right
            default: return image
            }
            let rotated = CIImage(cgImage: cg).oriented(orientation)
            guard let output = ciContext.createCGImage(rotated, from: rotated.extent) else {
                VLOCRLogging.note("扫描：方向旋转未能生成图片", level: .warn)
                return image
            }
            VLOCRLogging.note("扫描：采用方向模型，逆时针旋转 \(angle)°")
            return UIImage(cgImage: output)
        }
    }

    func unwarp(_ image: UIImage, path: String?) async -> UIImage {
        guard let path else {
            VLOCRLogging.note("扫描：未配置展平模型，跳过曲面展平")
            return image
        }
        return await run {
            guard let cg = image.cgImage, let engine = Self.loadEngine(stage: "曲面展平", uvdoc: path) else { return image }
            do {
                let result: UIImage? = try engine.unwarp(cg)
                guard let result else { return image }
                VLOCRLogging.note("扫描：采用 UVDoc 展平结果")
                return result
            } catch {
                VLOCRLogging.note("扫描：曲面展平未采用：\(error.localizedDescription)", level: .warn)
                return image
            }
        }
    }

    func cachedEnhancement(for preset: EnhancePreset) -> UIImage? {
        UIImage(contentsOfFile: enhancementURL(for: preset).path)
    }

    private func enhancementURL(for preset: EnhancePreset) -> URL {
        enhancementDirectory.appendingPathComponent("\(preset.rawValue).png")
    }

    private func cacheEnhancement(_ image: UIImage, for preset: EnhancePreset) {
        guard let pixels = image.cgImage else { return }
        let manager = FileManager.default
        let url = enhancementURL(for: preset)
        do {
            try manager.createDirectory(at: enhancementDirectory, withIntermediateDirectories: true)
            guard let writer = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                VLOCRLogging.note("扫描：无法写入增强缓存（\(preset.title)）", level: .warn)
                return
            }
            CGImageDestinationAddImage(writer, pixels, nil)
            if !CGImageDestinationFinalize(writer) {
                try? manager.removeItem(at: url)
                VLOCRLogging.note("扫描：无法保存增强缓存（\(preset.title)）", level: .warn)
            }
        } catch {
            VLOCRLogging.note("扫描：增强缓存目录不可用：\(error.localizedDescription)", level: .warn)
        }
    }

    func enhance(_ image: UIImage, preset: EnhancePreset, path: String?) async -> (image: UIImage, notice: String?) {
        guard preset != .original, let cg = image.cgImage else { return (image, nil) }
        let cancellation = ScanCancellation()
        return await withTaskCancellationHandler {
            await run { [self] in
                guard !cancellation.isCancelled else { return (image, nil) }
                let result = enhance(cg, original: image, preset: preset, path: path, cancellation: cancellation)
                if result.notice == nil, result.image !== image, !cancellation.isCancelled {
                    cacheEnhancement(result.image, for: preset)
                }
                return result
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func enhance(_ cg: CGImage, original: UIImage, preset: EnhancePreset, path: String?,
                         cancellation: ScanCancellation) -> (image: UIImage, notice: String?) {
        var notice: String?
        if let task = preset.docResTask {
            if let path, let engine = Self.loadEngine(stage: "图像增强", docres: path) {
                guard !cancellation.isCancelled else { return (original, nil) }
                do {
                    VLOCRLogging.note("扫描：即将执行 DocRes（\(task)），输入 \(cg.width)×\(cg.height)")
                    let started = ProcessInfo.processInfo.systemUptime
                    let result: UIImage? = try engine.enhance(cg, task: task, cancelled: { cancellation.isCancelled })
                    guard !cancellation.isCancelled else { return (original, nil) }
                    if let result {
                        let millis = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                        VLOCRLogging.note("扫描：采用 DocRes 增强结果（\(task)，\(millis) ms）")
                        return (result, nil)
                    }
                } catch {
                    guard !cancellation.isCancelled else { return (original, nil) }
                    VLOCRLogging.note("扫描：DocRes 增强未采用：\(error.localizedDescription)", level: .warn)
                }
            }
            let fallback = path == nil ? "未配置增强模型，当前使用基础滤镜。" : "智能增强未完成，当前使用基础滤镜。"
            notice = fallback
            VLOCRLogging.note("扫描：\(fallback)", level: .warn)
        }
        guard !cancellation.isCancelled else { return (original, nil) }
        var working = CIImage(cgImage: cg)
        switch preset {
        case .original, .demoire: return (original, nil)
        case .classical:
            working = working.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 0.25])
                .applyingFilter("CISharpenLuminance", parameters: ["inputSharpness": 0.5])
        case .modern:
            working = working.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.05,
                kCIInputContrastKey: 1.15, kCIInputBrightnessKey: 0.04])
                .applyingFilter("CIExposureAdjust", parameters: ["inputEV": 0.35])
        case .crispBW:
            working = working.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.0,
                kCIInputContrastKey: 1.6, kCIInputBrightnessKey: 0.06])
        case .deepRescue:
            working = working.applyingFilter("CISharpenLuminance", parameters: ["inputSharpness": 1.2])
                .applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1.25, kCIInputBrightnessKey: 0.03])
        case .archival:
            working = working.applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: 0.02])
        }
        guard let output = ciContext.createCGImage(working, from: working.extent) else {
            VLOCRLogging.note("扫描：基础滤镜未能生成图片", level: .warn)
            return (original, "未能增强图片，当前保留原图。")
        }
        VLOCRLogging.note("扫描：增强使用系统滤镜（\(preset.title)）")
        return (UIImage(cgImage: output), notice)
    }
}
