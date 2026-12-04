//
//  ScanFlowView.swift
//  扫描流程容器：
//    拍摄/选图 -> 框图四角（命中即无感采纳）-> 方向纠正 + 曲面展平（光波动画）-> 图像增强 -> 采纳
//  框图模型没给出可靠四角时，才退回手动四角编辑；相机「整张照片」不裁切。
//  采纳后的图片交给项目导入流程保存。
//
//  注意：这里**不依赖 @EnvironmentObject**，所有配置由调用方显式传入，
//  避免 fullScreenCover 环境下环境对象缺失导致 body 求值时 fatalError。
//

import SwiftUI

struct ScanFlowView: View {

    /// 来自相册/文件的初始图；为 nil 时从相机开始。
    let initialImage: UIImage?
    let captureFrameMode: CaptureFrameMode
    /// 阶段一常驻宿主（App 级）。这里只负责「在正确时机等它加载完」，装载/卸载由调用方决定。
    /// 用 `@ObservedObject` 是为了准备页文案能随「框图模型已就绪」实时更新。
    @ObservedObject var models: ScanModelHost
    /// 阶段一四个槽位的路径：既用于按单元加载，也用于判断某个能力是否配置过。
    let paths: ScanModelPaths
    let onCancel: () -> Void
    let onFinish: (UIImage) -> Void

    @StateObject private var processor: ScanProcessor

    private enum Phase { case camera, preparing, crop, processing, enhance }
    @State private var phase: Phase
    /// 归一化后的原图（未裁切）；增强页点「裁剪」时回到它重算几何。
    @State private var source: UIImage?
    /// 当前阶段正在展示/处理的图（crop、processing 用）。
    @State private var working: UIImage?
    /// 几何归一化（裁切 + 方向 + 展平）之后的图，增强页的输入。
    @State private var geometryImage: UIImage?
    @State private var detector: ScanFrameDetector?
    @State private var quad = ScanFrameGeometry.manualQuad
    /// 上一次实际采用的四角；nil 表示用的是全图。
    @State private var appliedQuad: [CGPoint]?
    @State private var cropMessage = ""
    /// 四角页是从增强页回退进来的：✕ 应回到增强页而不是退出整个扫描。
    @State private var cropReturnsToEnhance = false
    /// 增强页当前选中的预设。放在这里而不是 `EnhanceView` 内部：
    /// 增强页 ↔ 四角页来回切换会重建 `EnhanceView`，`@State` 会全部复位，
    /// 用户选好的预设会在回到增强页时悄悄变回「原图」。
    @State private var enhanceSelection: EnhancePreset = .original
    /// 正在跑的预处理 / 几何任务，取消按钮据此中断。
    @State private var pipeline: Task<Void, Never>?

    init(initialImage: UIImage?,
         captureFrameMode: CaptureFrameMode,
         models: ScanModelHost,
         paths: ScanModelPaths,
         onCancel: @escaping () -> Void,
         onFinish: @escaping (UIImage) -> Void) {
        self.initialImage = initialImage
        self.captureFrameMode = captureFrameMode
        self._models = ObservedObject(wrappedValue: models)
        self.paths = paths
        self.onCancel = onCancel
        self.onFinish = onFinish
        self._processor = StateObject(wrappedValue: ScanProcessor(cache: models.cache))
        // 有初始图时不要先创建相机页：相机初始化在无权限/无设备时是额外风险。
        self._phase = State(initialValue: initialImage == nil ? .camera : .preparing)
    }

    var body: some View {
        Group {
            switch phase {
            case .camera:
                CameraCaptureView(
                    frameMode: captureFrameMode,
                    detector: detector,
                    onCapture: handleCapture,
                    onCancel: onCancel
                )
            case .preparing:
                FullScreenStage {
                    VStack(spacing: 16) {
                        ProgressView(preparingText).tint(.white).foregroundStyle(.white)
                        cancelButton
                    }
                }
            case .crop:
                if let image = working {
                    QuadCropView(
                        image: image,
                        initialQuad: quad,
                        message: cropMessage,
                        onCancel: cancelCrop,
                        onFull: { startGeometry(image, quad: nil) },
                        onSelect: { startGeometry(image, quad: $0) }
                    )
                }
            case .processing:
                processingView
            case .enhance:
                if let image = geometryImage {
                    EnhanceView(image: image, processor: processor,
                                models: models, paths: paths,
                                initialSelection: enhanceSelection,
                                onSelectionChange: { enhanceSelection = $0 },
                                onCancel: onCancel,
                                onCrop: recrop, onApply: onFinish)
                }
            }
        }
        .task {
            // 阶段一在后台按「框图 → 方向展平 → 增强」串行装；这里只等框图，
            // 慢的增强模型不参与这次等待，用户看不到它的加载时间。
            models.warmUp(paths: paths)
            // 相册/文件选图一律先跑框图模型：相机页关掉实时框图时静图检测也照样执行，
            // 用户看不到额外的操作步骤，只有模型没找到四角时才退回手动裁剪。
            let mode: CaptureFrameMode = initialImage == nil
                ? captureFrameMode
                : (captureFrameMode.showsLiveFrame ? captureFrameMode : .vision)
            await models.load([.frame], paths: paths)
            guard !Task.isCancelled else { return }
            let detector = await processor.makeDetector(mode: mode)
            guard !Task.isCancelled else { return }
            self.detector = detector
            if let initialImage {
                // 相册 / 文件选图没有取景框，只能靠照片上的检测。
                await prepare(initialImage, useFrame: true, liveFrame: nil)
            }
        }
    }

    /// 准备页文案要如实说在等什么：等框图模型和等图片解码是两件事。
    @MainActor
    private var preparingText: String {
        if captureFrameMode == .docaligner, !models.loaded.contains(.frame) {
            return "正在加载框图模型…"
        }
        return "正在准备图片…"
    }

    private var processingView: some View {
        FullScreenStage {
            if let image = working {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .padding(.horizontal, 12)
            }
            ScanSweepOverlay()
            VStack(spacing: 14) {
                ProgressView().tint(.white)
                Text("正在处理页面…").font(.subheadline).foregroundStyle(.white)
                cancelButton
            }
        }
    }

    /// 预处理 / 几何阶段也要能退出：大图上这两步可能十几秒，不能只能强杀 App。
    private var cancelButton: some View {
        Button(action: cancelWork) {
            Text("取消")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .frame(minHeight: 44)
                .background(Color.white.opacity(0.12), in: Capsule())
        }
        .accessibilityLabel("取消当前处理")
    }

    private func cancelWork() {
        VLOCRLogging.note("扫描：用户取消当前处理")
        pipeline?.cancel()
        pipeline = nil
        onCancel()
    }

    private func prepare(_ image: UIImage, useFrame: Bool, liveFrame: ScanLiveFrame?) async {
        guard let normalized = await processor.normalizedImage(image) else {
            VLOCRLogging.note("扫描：无法解码扫描图片", level: .warn)
            onCancel()
            return
        }
        source = normalized
        working = normalized
        guard useFrame, let detector else {
            startGeometry(normalized, quad: nil)
            return
        }
        // 1) 在照片上重新检测：分辨率更高，正常情况最准。
        let detected = await processor.detectCorners(normalized, detector: detector)
        guard !Task.isCancelled else { return }
        let photoQuad = detected.flatMap { ScanFrameGeometry.isValid($0) ? $0 : nil }
        // 2) 用户按下快门时眼前看到的框：视频帧与照片画幅不同（常见 16:9 vs 4:3），
        //    按比例映射到照片坐标后作为兜底 —— 照片上检测失败时不再白丢一次好框。
        let liveQuad = liveFrame.flatMap {
            ScanFrameGeometry.mapLiveQuad($0.quad, liveSize: $0.size, photoSize: normalized.size)
        }
        if let chosen = chooseQuad(photoQuad: photoQuad, liveQuad: liveQuad) {
            // 框图结果直接采纳：不再插入一步手动四角编辑。
            startGeometry(normalized, quad: chosen)
            return
        }
        quad = ScanFrameGeometry.manualQuad
        cropMessage = captureFrameMode == .docaligner && detector.source != .docaligner
            ? "外置框图不可用，已使用系统框图；未找到可靠边框，请拖动四角。"
            : "未找到可靠边框，请拖动四角，或送入全图。"
        cropReturnsToEnhance = false
        phase = .crop
    }

    /// 决定用哪一个四角：照片重检测 vs 用户按下快门时看到的实时框。
    ///
    /// 规则按「用户意图 + 结果质量」排序：两边都可用时，先排除照片检测的两种坏结果
    /// （退化成整图、与实时框完全不一致），其余情况优先照片框（像素更准）。
    private func chooseQuad(photoQuad: [CGPoint]?, liveQuad: [CGPoint]?) -> [CGPoint]? {
        switch (photoQuad, liveQuad) {
        case let (photo?, live?):
            let photoArea = ScanFrameGeometry.areaRatio(photo)
            let liveArea = ScanFrameGeometry.areaRatio(live)
            let iou = ScanFrameGeometry.intersectionOverUnion(photo, live)
            let liveUsable = liveArea > 0.1
            // 照片检测退化成「整张图」：页面边界落在画外或模型没找到，用户看到的小框才是有用的。
            if liveUsable, photoArea > 0.9, liveArea < photoArea - 0.08 {
                VLOCRLogging.note(String(format: "扫描：照片框图退化为整图（占页 %.2f），沿用实时框（占页 %.2f）",
                                         photoArea, liveArea), level: .warn)
                return live
            }
            // 两者完全不一致：用户在取景框里确认过的那个框，比照片上的黑盒结果更可信。
            if liveUsable, iou < 0.35 {
                VLOCRLogging.note(String(format: "扫描：照片框图与实时框不一致（IoU %.2f，占页 %.2f / %.2f），以实时框为准",
                                         iou, photoArea, liveArea), level: .warn)
                return live
            }
            VLOCRLogging.note(String(format: "扫描：采用照片框图四角（IoU %.2f，占页 %.2f）", iou, photoArea))
            return photo
        case let (photo?, nil):
            VLOCRLogging.note(String(format: "扫描：采用照片框图四角（占页 %.2f）",
                                     ScanFrameGeometry.areaRatio(photo)))
            return photo
        case let (nil, live?):
            VLOCRLogging.note(String(format: "扫描：照片未检出边框，沿用实时框图四角（占页 %.2f）",
                                     ScanFrameGeometry.areaRatio(live)), level: .warn)
            return live
        case (nil, nil):
            VLOCRLogging.note("扫描：照片与实时预览都没有可靠边框，进入手动四角", level: .warn)
            return nil
        }
    }

    private func handleCapture(_ image: UIImage, _ useFrame: Bool, _ liveFrame: ScanLiveFrame?) {
        var note = useFrame ? "使用框图" : "整张照片"
        if let liveFrame {
            note += "，带实时框 \(Int(liveFrame.size.width))×\(Int(liveFrame.size.height))"
        }
        VLOCRLogging.note("扫描：已收到相机照片，\(note)")
        phase = .preparing
        pipeline?.cancel()
        pipeline = Task { await prepare(image, useFrame: useFrame, liveFrame: liveFrame) }
    }

    private func startGeometry(_ image: UIImage, quad selection: [CGPoint]?) {
        source = image
        working = image
        detector = nil
        phase = .processing
        // 不取消上一个任务：`prepare` 会直接调这里，取消会把自己也取消掉。
        pipeline = Task { @MainActor in
            let input: UIImage
            if let selection {
                guard let cropped = await processor.rectify(image, quad: selection) else {
                    VLOCRLogging.note("扫描：四角裁剪失败，未提交 OCR", level: .warn)
                    quad = selection
                    cropMessage = "无法应用选区，请调整四角，或送入全图。"
                    phase = .crop
                    return
                }
                input = cropped
                appliedQuad = selection
                let points = selection.map { String(format: "%.3f,%.3f", $0.x, $0.y) }.joined(separator: " | ")
                VLOCRLogging.note("扫描：采用四角选区 \(points)，\(Int(image.size.width))×\(Int(image.size.height)) → \(Int(input.size.width))×\(Int(input.size.height))")
            } else {
                input = image
                appliedQuad = nil
                VLOCRLogging.note("扫描：采用全图，跳过四角裁剪")
            }
            working = input
            // 方向 + 展平是同一个常驻引擎（geometry 单元）：已装好则零等待，否则在这里等它装完。
            // 没配对应槽位就整步跳过，与「未配置」的语义一致，不去撞未加载的会话。
            await models.load([.geometry], paths: paths)
            guard !Task.isCancelled else { return }
            var oriented = input
            if paths.orientation != nil {
                oriented = await processor.orient(input)
            }
            guard !Task.isCancelled else { return }
            var flattened = oriented
            if paths.uvdoc != nil {
                flattened = await processor.unwarp(oriented)
            }
            guard !Task.isCancelled else { return }
            working = flattened
            geometryImage = flattened
            // 几何结果换了：旧增强缓存对应的是另一张图，预设也回到「原图」重新选。
            processor.resetEnhancementCache()
            enhanceSelection = .original
            cropReturnsToEnhance = false
            phase = .enhance
        }
    }

    /// 增强页点「裁剪」：带着原图与上次的四角回到四角编辑，确认后重新走几何流程。
    private func recrop() {
        guard let source else { return }
        working = source
        quad = appliedQuad ?? ScanFrameGeometry.manualQuad
        cropMessage = "可重新拖动四角，或送入全图。"
        cropReturnsToEnhance = true
        phase = .crop
    }

    /// 四角页的 ✕：从增强页回退进来的就回增强页，否则退出整个扫描。
    private func cancelCrop() {
        if cropReturnsToEnhance, geometryImage != nil {
            cropReturnsToEnhance = false
            phase = .enhance
        } else {
            onCancel()
        }
    }
}
