import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import UIKit
import UniformTypeIdentifiers

enum EnhancePreset: Int, CaseIterable, Identifiable {
    // 声明顺序即预设条顺序：传统算子在前，使用 DocRes 的 Plus 版本固定在最右侧。
    // 去摩尔纹不在增强里：它是阶段一的可选模型（`ModelSlot.demoire`），
    // 位置在文档边缘检测之后、方向分类之前，见 `ScanFlowView.prepare`。
    case original
    case classical
    case modern
    case crispBW
    case deepRescue
    case archival
    case modernPlus
    case deepRescuePlus

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .original: return "原图"
        case .classical: return "古典文献"
        case .modern, .modernPlus: return "现代文档"
        case .crispBW: return "清晰黑白"
        case .deepRescue, .deepRescuePlus: return "重度模糊"
        case .archival: return "档案原貌"
        }
    }

    var displayTitle: String {
        showsPlusBadge ? "\(title) Plus" : title
    }

    var subtitle: String {
        switch self {
        case .original: return "不处理"
        case .classical: return "轻微提亮和锐化，保留细小注音点"
        case .modern: return "基础增强：增白 + 去阴影，保留红章与彩色图表"
        case .modernPlus: return "AI 增强：增白 + 去阴影，保留红章与彩色图表"
        case .crispBW: return "高对比黑白，打印省墨"
        case .deepRescue: return "基础增强：强锐化 + 对比度提升，用于模糊/残损"
        case .deepRescuePlus: return "AI 增强：强锐化 + 对比度提升，用于模糊/残损"
        case .archival: return "只做几何矫正与轻微提亮，保留原色"
        }
    }

    var docResTask: String? {
        switch self {
        case .modernPlus: return "appearance"
        case .deepRescuePlus: return "deblurring"
        default: return nil
        }
    }

    /// 需要 DocRes 模型才能提供的预设。未配置模型时在增强页置灰。
    var requiresDocRes: Bool { docResTask != nil }

    /// 标题右侧的 Plus 徽标：只给 DocRes 版本。
    var showsPlusBadge: Bool { requiresDocRes }

    /// 传统 GPU 算子实现；DocRes 失败时同名 Plus 预设也回退到它。
    var metalPreset: DocumentMetalEnhancer.Preset? {
        switch self {
        case .modern, .modernPlus: return .modern
        case .deepRescue, .deepRescuePlus: return .rescue
        default: return nil
        }
    }

    var thumbnail: String {
        switch self {
        case .original: return "enhance-original"
        case .classical: return "enhance-classical"
        case .modern: return "enhance-modern-metal"
        case .modernPlus: return "enhance-modern"
        case .crispBW: return "enhance-crisp-bw"
        case .deepRescue: return "enhance-deep-rescue-metal"
        case .deepRescuePlus: return "enhance-deep-rescue"
        case .archival: return "enhance-archival"
        }
    }
}

/// 增强页「调整」面板的单图开关。默认值来自「设置 → 模型预设」的识别默认值，
/// 改动只作用于当前这张图片，不写回全局设置。
struct ScanProcessingAdjustment: Equatable {
    var removeMoire: Bool
    var textDirection: Bool
    var flattenCurve: Bool

    init(removeMoire: Bool, textDirection: Bool, flattenCurve: Bool) {
        self.removeMoire = removeMoire
        self.textDirection = textDirection
        self.flattenCurve = flattenCurve
    }

    init(paths: ScanModelPaths) {
        self.init(removeMoire: paths.demoireEnabled,
                  textDirection: paths.orientationEnabled,
                  flattenCurve: paths.uvdocEnabled)
    }

    /// 项目级覆盖：关闭时沿用全局预设；开启后只把「明确要求跳过」的项关掉。
    init(paths: ScanModelPaths, projectSettings: ProjectScanSettings?) {
        let global = ScanProcessingAdjustment(paths: paths)
        guard let projectSettings, projectSettings.enabled else {
            self = global
            return
        }
        self.init(removeMoire: projectSettings.skipMoire ? false : global.removeMoire,
                  textDirection: projectSettings.skipOrientation ? false : global.textDirection,
                  flattenCurve: projectSettings.skipUnwarp ? false : global.flattenCurve)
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
    /// 阶段一常驻引擎（由 `ScanModelHost` 显式加载 / 卸载，这里只取用，不负责装载）。
    private let cache: ScanEngineCache
    /// 去摩尔纹是 Core ML 模型，走自己的缓存（同样由 `ScanModelHost` 装载 / 卸载）。
    private let moire: MoireModelCache
    /// 传统图像增强：Metal 计算着色器 + MPS 背景估计，不依赖 DocRes。
    private lazy var metalEnhancer = DocumentMetalEnhancer()

    init(cache: ScanEngineCache, moire: MoireModelCache) {
        self.cache = cache
        self.moire = moire
    }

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

    func makeDetector(mode: CaptureFrameMode) async -> ScanFrameDetector? {
        VLOCRLogging.note("扫描：开始检查前置引擎，文档边缘检测方案 \(mode.title)")
        return await run { [self] in
            switch mode {
            case .none: return nil
            case .vision: return ScanFrameDetector(mode: .vision)
            case .docaligner, .mlsd:
                if let engine = cache.engine(.frame) {
                    return ScanFrameDetector(mode: mode, engine: engine)
                }
                VLOCRLogging.note("扫描：文档边缘检测模型未就绪，退回 Vision", level: .warn)
                return ScanFrameDetector(mode: .vision)
            }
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

    /// 方向分类。引擎由阶段一常驻（`ScanModelHost`），这里只取用；未就绪就跳过，不在工作队列里现装。
    ///
    /// 只返回角度（逆时针 0/90/180/270），不碰像素：调用方据此旋转**原图**与**四角**，
    /// 之后的裁剪、重裁与手动旋转都发生在旋转后的图上。
    func orientationDegrees(_ image: UIImage) async -> Int {
        await run { [self] in
            guard let cg = image.cgImage else { return 0 }
            guard let engine = cache.engine(.geometry) else {
                VLOCRLogging.note("扫描：方向模型未就绪（未配置或加载失败），跳过方向分类", level: .warn)
                return 0
            }
            let angle = engine.orientAngle(on: cg)
            // 0 = 已正立；-1 = 推理失败（保留当前方向）。两者都不旋转原图。
            guard angle > 0 else { return 0 }
            VLOCRLogging.note("扫描：采用方向模型，原图逆时针旋转 \(angle)°")
            return angle
        }
    }

    /// 按逆时针角度旋转图片：画布放大到容纳整张图（`ScanFrameGeometry.rotatedCanvasSize`），
    /// 界外填白，与共享核心 `WarpPage` 的界外处理一致。0 度原样返回，不做无谓重采样。
    func rotated(_ image: UIImage, degrees: CGFloat) async -> UIImage {
        guard degrees != 0 else { return image }
        return await run { [self] in
            guard let cg = image.cgImage else { return image }
            guard let output = rotate(cg, degrees: degrees) else {
                VLOCRLogging.note("扫描：旋转 \(Int(degrees))° 未能生成图片", level: .warn)
                return image
            }
            return UIImage(cgImage: output)
        }
    }

    /// 裁剪页预览用：先把整页降采样，拖动旋转条时只在缩略图上做重采样。
    /// 归一化坐标与分辨率无关，四角映射不受影响。
    func downsampled(_ image: UIImage, maxDimension: CGFloat = 1400) async -> UIImage {
        await run { ImageTools.thumbnail(image, maxDimension: maxDimension) }
    }

    /// 绕图像中心旋转并平移到放大后的画布。矩阵与 `ScanFrameGeometry.rotatedQuad` 逐项对应：
    /// x' = cos·x + sin·y + tx，y' = −sin·x + cos·y + ty（y 轴向下，逆时针）。
    private func rotate(_ cg: CGImage, degrees: CGFloat) -> CGImage? {
        let width = CGFloat(cg.width), height = CGFloat(cg.height)
        let canvas = ScanFrameGeometry.rotatedCanvasSize(CGSize(width: width, height: height), degrees: degrees)
        guard canvas.width > 0, canvas.height > 0 else { return nil }
        let (cosv, sinv) = ScanFrameGeometry.cosSin(degrees: degrees)
        let transform = CGAffineTransform(
            a: cosv, b: -sinv, c: sinv, d: cosv,
            tx: canvas.width / 2 - (cosv * width / 2 + sinv * height / 2),
            ty: canvas.height / 2 + (sinv * width / 2 - cosv * height / 2)
        )
        let rotated = CIImage(cgImage: cg).transformed(by: transform)
        guard !rotated.extent.isEmpty, !rotated.extent.isInfinite else { return nil }
        let background = CIImage(color: CIColor.white).cropped(to: rotated.extent)
        let result = rotated.composited(over: background)
        return ciContext.createCGImage(result, from: result.extent.integral)
    }

    /// 曲面展平。与方向分类共用同一个常驻引擎（`geometry` 单元）。
    ///
    /// 共享核心会先把 UVDoc 的采样网格按「整页覆盖」归一化（`NormalizeGridCoverage`）：
    /// 模型本身会把输出四边映射到输入内部 6-9%，不归一化就会把纸张留白和贴边文字裁掉。
    /// 网格异常时引擎返回错误，这里原样返回输入图（宁可不展平，也不输出被裁过的图）。
    func unwarp(_ image: UIImage) async -> UIImage {
        await run { [self] in
            guard let cg = image.cgImage else { return image }
            guard let engine = cache.engine(.geometry) else {
                VLOCRLogging.note("扫描：展平模型未就绪（未配置或加载失败），跳过曲面展平", level: .warn)
                return image
            }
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

    /// 去摩尔纹（可选，Core ML / ONNX）。模型未就绪（未配置 / 开关关闭 / 加载失败）就返回 nil，
    /// 调用方原样使用输入图，不阻断流程。
    ///
    /// 位置在「文档边缘检测之后、方向分类之前」：翻拍屏幕的高频条纹会同时干扰
    /// 方向分类与后续 OCR，所以在几何处理前先清掉。
    func removeMoire(_ image: UIImage) async -> UIImage? {
        guard let cg = image.cgImage else { return nil }
        let cancellation = ScanCancellation()
        return await withTaskCancellationHandler {
            await run { [self] () -> UIImage? in
                guard let model = moire.model else {
                    VLOCRLogging.note("扫描：去摩尔纹模型未就绪（未配置、开关关闭或加载失败），跳过", level: .warn)
                    return nil
                }
                do {
                    let started = ProcessInfo.processInfo.systemUptime
                    guard let result = try model.remove(cg, cancelled: { cancellation.isCancelled }) else {
                        return nil
                    }
                    let millis = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                    let tile = Int(model.inputSize.width)
                    VLOCRLogging.note("扫描：采用去摩尔纹结果（\(tile) 像素分块，\(millis) ms）")
                    return UIImage(cgImage: result)
                } catch {
                    VLOCRLogging.note("扫描：去摩尔纹未采用：\(error.localizedDescription)", level: .warn)
                    return nil
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    func cachedEnhancement(for preset: EnhancePreset) -> UIImage? {
        UIImage(contentsOfFile: enhancementURL(for: preset).path)
    }

    /// 几何结果变了（重新裁剪 / 换了一张图）：旧增强缓存对应的是另一张图，必须作废，
    /// 否则选中预设会直接显示上一张图的增强结果。
    func resetEnhancementCache() {
        try? FileManager.default.removeItem(at: enhancementDirectory)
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
                VLOCRLogging.note("扫描：无法写入增强缓存（\(preset.displayTitle)）", level: .warn)
                return
            }
            CGImageDestinationAddImage(writer, pixels, nil)
            if !CGImageDestinationFinalize(writer) {
                try? manager.removeItem(at: url)
                VLOCRLogging.note("扫描：无法保存增强缓存（\(preset.displayTitle)）", level: .warn)
            }
        } catch {
            VLOCRLogging.note("扫描：增强缓存目录不可用：\(error.localizedDescription)", level: .warn)
        }
    }

    func enhance(_ image: UIImage, preset: EnhancePreset) async -> (image: UIImage, notice: String?) {
        guard preset != .original, let cg = image.cgImage else { return (image, nil) }
        let cancellation = ScanCancellation()
        return await withTaskCancellationHandler {
            await run { [self] in
                guard !cancellation.isCancelled else { return (image, nil) }
                let result = enhance(cg, original: image, preset: preset, cancellation: cancellation)
                if result.notice == nil, result.image !== image, !cancellation.isCancelled {
                    cacheEnhancement(result.image, for: preset)
                }
                return result
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func enhance(_ cg: CGImage, original: UIImage, preset: EnhancePreset,
                         cancellation: ScanCancellation) -> (image: UIImage, notice: String?) {
        var notice: String?
        if let task = preset.docResTask {
            if let engine = cache.engine(.enhance) {
                guard !cancellation.isCancelled else { return (original, nil) }
                do {
                    VLOCRLogging.note("扫描：即将执行 DocRes（\(task)），输入 \(cg.width)×\(cg.height)")
                    let started = ProcessInfo.processInfo.systemUptime
                    func run() throws -> UIImage? {
                        try engine.enhance(cg, task: task, cancelled: { cancellation.isCancelled })
                    }
                    let result: UIImage?
                    if engine.docresUsesCoreML {
                        result = try CoreMLAttempt.run("执行图像增强（\(task)）") { recorded in
                            guard recorded else { throw VLError("无法保存 Core ML 诊断记录。") }
                            return try run()
                        }
                    } else {
                        result = try run()
                    }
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
            let fallback = "智能增强不可用（未配置或加载失败），当前使用基础增强。"
            notice = fallback
            VLOCRLogging.note("扫描：\(fallback)", level: .warn)
        }
        guard !cancellation.isCancelled else { return (original, nil) }
        if let metalPreset = preset.metalPreset {
            do {
                let started = ProcessInfo.processInfo.systemUptime
                let output = try metalEnhancer.enhance(cg, preset: metalPreset)
                let millis = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                VLOCRLogging.note("扫描：增强使用端上 GPU 算子（\(preset.displayTitle)，\(millis) ms）")
                return (UIImage(cgImage: output), notice)
            } catch {
                guard !cancellation.isCancelled else { return (original, nil) }
                VLOCRLogging.note("扫描：Metal 增强未采用：\(error.localizedDescription)", level: .warn)
                if notice == nil {
                    notice = "该增强方式暂时不可用，已改用基础滤镜。"
                }
            }
        }
        guard !cancellation.isCancelled else { return (original, nil) }
        var working = CIImage(cgImage: cg)
        switch preset {
        case .original: return (original, nil)
        case .classical:
            working = working.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 0.25])
                .applyingFilter("CISharpenLuminance", parameters: ["inputSharpness": 0.5])
        case .modern, .modernPlus:
            working = working.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.05,
                kCIInputContrastKey: 1.15, kCIInputBrightnessKey: 0.04])
                .applyingFilter("CIExposureAdjust", parameters: ["inputEV": 0.35])
        case .crispBW:
            // 先去阴影再转灰度，避免把纸张阴影固化成大片灰色。
            working = documentEnhanced(working, amount: 0.9)
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.0,
                    kCIInputContrastKey: 1.45, kCIInputBrightnessKey: 0.04])
        case .deepRescue, .deepRescuePlus:
            working = working.applyingFilter("CISharpenLuminance", parameters: ["inputSharpness": 1.2])
                .applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1.25, kCIInputBrightnessKey: 0.03])
        case .archival:
            working = working.applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: 0.02])
        }
        guard let output = ciContext.createCGImage(working, from: working.extent) else {
            VLOCRLogging.note("扫描：基础滤镜未能生成图片", level: .warn)
            return (original, "未能增强图片，当前保留原图。")
        }
        VLOCRLogging.note("扫描：增强使用系统滤镜（\(preset.displayTitle)）")
        return (UIImage(cgImage: output), notice)
    }

    private func documentEnhanced(_ image: CIImage, amount: Float) -> CIImage {
        let filter = CIFilter.documentEnhancer()
        filter.inputImage = image
        filter.amount = amount
        return filter.outputImage ?? image
    }
}
