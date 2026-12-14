//
//  ScanFlowView.swift
//  扫描流程容器：
//    拍摄/选图 -> 框图四角（命中即无感采纳）-> 去摩尔纹（可选）-> 方向纠正 + 曲面展平（光波动画）
//    -> 图像增强 -> 采纳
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
    /// 项目级初始调整（覆盖全局预设的三个开关）；nil 表示沿用 paths。
    let initialAdjustment: ScanProcessingAdjustment?
    let onCancel: () -> Void
    let onFinish: (UIImage) -> Void

    @StateObject private var processor: ScanProcessor

    private enum Phase { case camera, preparing, crop, processing, enhance }
    @State private var phase: Phase
    /// EXIF 归一化后的相机原图（未旋转）。只作为方向分类与旋转的输入，裁剪不再直接作用在它上面。
    @State private var source: UIImage?
    /// 方向分类旋转后的原图：**四角裁剪与重裁的唯一基准**，裁剪页展示的就是它。
    @State private var base: UIImage?
    /// `base` 坐标系下的四角；nil 表示用全图（不裁）。
    @State private var baseQuad: [CGPoint]?
    /// 裁剪页手动旋转（逆时针角度）。叠加在方向模型的角度之上。
    @State private var userDegrees: CGFloat = 0
    /// 当前阶段正在展示/处理的图（processing 用）。
    @State private var working: UIImage?
    /// 几何归一化（裁切 + 方向 + 展平）之后的图，增强页的输入。
    @State private var geometryImage: UIImage?
    @State private var detector: ScanFrameDetector?
    @State private var cropMessage = ""
    /// 准备页正在做的事（例如「正在去除摩尔纹…」）；nil 时按默认文案。
    @State private var stageNote: String?
    /// 正在跑去摩尔纹：准备页的按钮此时改为「跳过」（只跳这一步，不退出扫描）。
    @State private var moireInProgress = false
    /// 用户在模型装载阶段点了「跳过」：装载结束后直接返回原图。
    @State private var skipMoireRequested = false
    /// 去摩尔纹跑在子任务里，才能在不取消整条 prepare 流水线的前提下单独中断。
    @State private var moireTask: Task<UIImage?, Never>?
    /// 四角页是从增强页回退进来的：✕ 应回到增强页而不是退出整个扫描。
    @State private var cropReturnsToEnhance = false
    /// 增强页当前选中的预设。放在这里而不是 `EnhanceView` 内部：
    /// 增强页 ↔ 四角页来回切换会重建 `EnhanceView`，`@State` 会全部复位，
    /// 用户选好的预设会在回到增强页时悄悄变回「原图」。
    @State private var enhanceSelection: EnhancePreset = .original
    /// 增强页「调整」面板的单图开关，同样放在这里以跨「增强 ↔ 裁剪」往返保留。
    @State private var processingAdjustment: ScanProcessingAdjustment
    /// 去摩尔纹之前的 EXIF 归一化原图：「调整」重跑三种处理时从这里重新开始。
    @State private var original: UIImage?
    /// 方向模型实际采用的角度：把裁剪页确认的四角反推回原图坐标时需要。
    @State private var modelDegrees: CGFloat = 0
    /// 正在跑的预处理 / 几何任务，取消按钮据此中断。
    @State private var pipeline: Task<Void, Never>?

    init(initialImage: UIImage?,
         captureFrameMode: CaptureFrameMode,
         models: ScanModelHost,
         paths: ScanModelPaths,
         initialAdjustment: ScanProcessingAdjustment? = nil,
         onCancel: @escaping () -> Void,
         onFinish: @escaping (UIImage) -> Void) {
        self.initialImage = initialImage
        self.captureFrameMode = captureFrameMode
        self._models = ObservedObject(wrappedValue: models)
        self.paths = paths
        self.initialAdjustment = initialAdjustment
        self.onCancel = onCancel
        self.onFinish = onFinish
        self._processingAdjustment = State(initialValue: initialAdjustment ?? ScanProcessingAdjustment(paths: paths))
        self._processor = StateObject(wrappedValue: ScanProcessor(cache: models.cache,
                                                                 moire: models.moireCache))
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
                        stageButton
                    }
                }
            case .crop:
                if let base {
                    QuadCropView(
                        image: base,
                        processor: processor,
                        initialQuad: baseQuad ?? ScanFrameGeometry.manualQuad,
                        initialDegrees: userDegrees,
                        message: cropMessage,
                        onCancel: cancelCrop,
                        onFull: { commitCrop(quad: nil, degrees: $0) },
                        onApply: { commitCrop(quad: $0, degrees: $1) }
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
                                initialAdjustment: processingAdjustment,
                                onAdjustmentChange: { processingAdjustment = $0 },
                                onAdjust: reprocess,
                                onCancel: onCancel,
                                onCrop: recrop, onApply: onFinish)
                }
            }
        }
        .task {
            // 阶段一在后台按「文档边缘检测 → 去摩尔纹 → 方向展平 → 增强」串行装；这里只等检测模型，
            // 慢的增强模型不参与这次等待，用户看不到它的加载时间。
            models.warmUp(paths: paths)
            // 相册/文件选图一律先跑文档边缘检测：相机页关掉实时框图时静图检测也照样执行，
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

    /// 准备页文案要如实说在等什么：等框图模型、等去摩尔纹、等图片解码是三件事。
    @MainActor
    private var preparingText: String {
        if let stageNote { return stageNote }
        if captureFrameMode.requiresModelFile, !models.loaded.contains(.frame) {
            return "正在加载文档边缘检测模型…"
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
                stageButton
            }
        }
    }

    /// 准备 / 几何阶段的底部按钮：去摩尔纹时是「跳过」（只跳这一步），其余阶段仍是「取消」。
    private var stageButton: some View {
        Button(action: moireInProgress ? skipMoire : cancelWork) {
            Text(moireInProgress ? "跳过" : "取消")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .frame(minHeight: 44)
                .background(Color.white.opacity(0.12), in: Capsule())
        }
        .accessibilityLabel(moireInProgress ? "跳过去摩尔纹，继续后续处理" : "取消当前处理")
    }

    /// 只跳过去摩尔纹：不取消 prepare 流水线，方向分类 / 展平 / 增强照常继续。
    private func skipMoire() {
        VLOCRLogging.note("扫描：用户跳过去摩尔纹，继续后续处理")
        skipMoireRequested = true
        moireTask?.cancel()
        moireTask = nil
    }

    /// 预处理 / 几何阶段也要能退出：大图上这两步可能十几秒，不能只能强杀 App。
    private func cancelWork() {
        VLOCRLogging.note("扫描：用户取消当前处理")
        moireTask?.cancel()
        moireTask = nil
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
        // 留一份去摩尔纹之前的原图：「调整」重跑三种处理要从这里开始，
        // 否则关掉已跑过的步骤时无法还原。
        original = normalized

        // 1) 文档边缘检测：在原始像素上做（框图只看纸张边线，摩尔纹不影响）。
        var quad: [CGPoint]?
        var needsManualCrop = false
        if useFrame, let detector {
            // 在照片上重新检测：分辨率更高，正常情况最准。
            let detected = await processor.detectCorners(normalized, detector: detector)
            guard !Task.isCancelled else { return }
            let photoQuad = detected.flatMap { ScanFrameGeometry.isValid($0) ? $0 : nil }
            // 用户按下快门时眼前看到的框：视频帧与照片画幅不同（常见 16:9 vs 4:3），
            // 按比例映射到照片坐标后作为兜底 —— 照片上检测失败时不再白丢一次好框。
            let liveQuad = liveFrame.flatMap {
                ScanFrameGeometry.mapLiveQuad($0.quad, liveSize: $0.size, photoSize: normalized.size)
            }
            if let chosen = chooseQuad(photoQuad: photoQuad, liveQuad: liveQuad) {
                // 框图结果直接采纳：不再插入一步手动四角编辑。
                quad = chosen
            } else {
                needsManualCrop = true
                if captureFrameMode.requiresModelFile, detector.source == .vision {
                    cropMessage = "文档边缘检测模型不可用，已使用系统框图；未找到可靠边框，请拖动四角。"
                } else {
                    cropMessage = "未找到可靠边框，请拖动四角，或送入全图。"
                }
            }
        }

        // 2) 去摩尔纹（可选）：文档边缘检测之后、方向分类之前。
        //    只改像素不改尺寸，四角是归一化坐标，继续有效。
        let page = await removeMoire(normalized)
        guard !Task.isCancelled else { return }
        source = page
        working = page

        if needsManualCrop {
            // 手动四角页也要拿「已旋转的原图」：先按整图判一次方向，裁剪页里看到的才是正立的页面。
            prepareManualCrop(page, quad: nil)
        } else {
            startGeometry(page, quad: quad)
        }
    }

    /// 去摩尔纹（可选）。开关关闭 / 未配置模型 / 模型没装起来都原样返回，不阻断流程。
    private func removeMoire(_ image: UIImage) async -> UIImage {
        guard paths.moireSpec != nil else { return image }
        moireInProgress = true
        skipMoireRequested = false
        stageNote = "正在去除摩尔纹…"
        defer {
            moireTask = nil
            moireInProgress = false
            skipMoireRequested = false
            stageNote = nil
        }
        // 先等模型：装载阶段点「跳过」时，装载结束后由 skipMoireRequested 兜底。
        await models.load([.moire], paths: paths)
        guard !Task.isCancelled, !skipMoireRequested else { return image }
        // 推理放在子任务里：「跳过」只取消它，prepare 流水线本身不中断。
        let task = Task { @MainActor in await processor.removeMoire(image) }
        moireTask = task
        let cleaned = await task.value
        moireTask = nil
        guard !Task.isCancelled, !skipMoireRequested else { return image }
        return cleaned ?? image
    }

    /// 没有可用四角（或选区裁剪失败）时的手动裁剪入口：先做方向分类，把旋转后的原图交给裁剪页。
    private func prepareManualCrop(_ image: UIImage, quad: [CGPoint]?) {
        base = nil
        baseQuad = nil
        userDegrees = 0
        cropReturnsToEnhance = false
        phase = .processing
        pipeline = Task { @MainActor in
            let result = await rotatedBase(image, quad: quad, forClassify: image)
            guard !Task.isCancelled else { return }
            base = result.image
            baseQuad = result.quad
            phase = .crop
        }
    }

    /// 方向分类 → 把**原图与四角一起**按分类角度旋转。
    /// `forClassify` 是只喂分类器的图（裁掉背景的纸张图），不影响输出像素。
    private func rotatedBase(_ image: UIImage, quad: [CGPoint]?, forClassify: UIImage) async -> (image: UIImage, quad: [CGPoint]?) {
        // 方向 + 展平是同一个常驻引擎（geometry 单元）：已装好则零等待，否则在这里等它装完。
        // 没配对应槽位就整步跳过，与「未配置」的语义一致，不去撞未加载的会话。
        await models.load([.geometry], paths: paths)
        modelDegrees = 0
        guard paths.orientationEnabled, paths.orientation != nil else { return (image, quad) }
        let degrees = CGFloat(await processor.orientationDegrees(forClassify))
        guard degrees != 0 else { return (image, quad) }
        modelDegrees = degrees
        let rotated = await processor.rotated(image, degrees: degrees)
        let mapped = quad.map { ScanFrameGeometry.rotatedQuad($0, degrees: degrees, size: image.size) }
        VLOCRLogging.note("扫描：原图与四角已按方向模型同步旋转 \(Int(degrees))°")
        return (rotated, mapped)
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

    /// 首次进入几何流程：先按原图上的四角裁一份**只用于方向分类**的纸张图（不含背景，
    /// 保住分类准确率），再把**原图与四角一起**按分类角度旋转，之后的裁剪全部发生在旋转后的图上。
    private func startGeometry(_ image: UIImage, quad selection: [CGPoint]?) {
        source = image
        working = image
        detector = nil
        phase = .processing
        // 不取消上一个任务：`prepare` 会直接调这里，取消会把自己也取消掉。
        pipeline = Task { @MainActor in
            var forClassify = image
            if let selection {
                guard let cropped = await processor.rectify(image, quad: selection) else {
                    VLOCRLogging.note("扫描：四角裁剪失败，未提交 OCR", level: .warn)
                    cropMessage = "无法应用选区，请调整四角，或送入全图。"
                    let result = await rotatedBase(image, quad: selection, forClassify: image)
                    guard !Task.isCancelled else { return }
                    base = result.image
                    baseQuad = result.quad
                    userDegrees = 0
                    cropReturnsToEnhance = false
                    phase = .crop
                    return
                }
                forClassify = cropped
                let points = selection.map { String(format: "%.3f,%.3f", $0.x, $0.y) }.joined(separator: " | ")
                VLOCRLogging.note("扫描：采用四角选区 \(points)，\(Int(image.size.width))×\(Int(image.size.height)) → \(Int(cropped.size.width))×\(Int(cropped.size.height))")
            } else {
                VLOCRLogging.note("扫描：采用全图，跳过四角裁剪")
            }
            let result = await rotatedBase(image, quad: selection, forClassify: forClassify)
            guard !Task.isCancelled else { return }
            base = result.image
            baseQuad = result.quad
            userDegrees = 0
            await applyGeometry()
        }
    }

    /// 裁剪页确认（含手动旋转角度）：不再重新判方向，直接在旋转后的图上裁剪 + 展平。
    private func commitCrop(quad: [CGPoint]?, degrees: CGFloat) {
        guard base != nil else { return }
        baseQuad = quad
        userDegrees = degrees
        pipeline?.cancel()
        phase = .processing
        pipeline = Task { @MainActor in await applyGeometry() }
    }

    /// 在「方向模型旋转后的原图」上叠加手动旋转，再做四角裁剪与展平。
    private func applyGeometry() async {
        guard let base else { return }
        let degrees = userDegrees
        var input = degrees == 0 ? base : await processor.rotated(base, degrees: degrees)
        guard !Task.isCancelled else { return }
        if let baseQuad {
            let quad = degrees == 0
                ? baseQuad
                : ScanFrameGeometry.rotatedQuad(baseQuad, degrees: degrees, size: base.size)
            guard let cropped = await processor.rectify(input, quad: quad) else {
                VLOCRLogging.note("扫描：四角裁剪失败，未提交 OCR", level: .warn)
                cropMessage = "无法应用选区，请调整四角，或送入全图。"
                cropReturnsToEnhance = geometryImage != nil
                phase = .crop
                return
            }
            if degrees != 0 {
                VLOCRLogging.note("扫描：手动旋转 \(Int(degrees))° 后裁剪，\(Int(input.size.width))×\(Int(input.size.height)) → \(Int(cropped.size.width))×\(Int(cropped.size.height))")
            }
            input = cropped
        } else if degrees != 0 {
            VLOCRLogging.note("扫描：手动旋转 \(Int(degrees))°，采用全图")
        }
        working = input
        await models.load([.geometry], paths: paths)
        guard !Task.isCancelled else { return }
        var flattened = input
        if paths.uvdocEnabled, paths.uvdoc != nil {
            flattened = await processor.unwarp(input)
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

    /// 增强页「调整」：从去摩尔纹之前的原图重跑「去摩尔纹 → 文本方向分类 → 曲面展平」。
    /// 沿用已确认的四角与手动角度，不重新做边缘检测，也不写回全局设置；
    /// 这样关掉已跑过的步骤时才能还原，而不是在已处理图上再叠一次。
    private func reprocess(adjustment: ScanProcessingAdjustment) async -> UIImage? {
        guard let original else { return nil }
        let adjusted = paths.withProcessingAdjustment(adjustment)
        VLOCRLogging.note("扫描：单图调整重跑 —— 去摩尔纹 \(adjustment.removeMoire)，方向分类 \(adjustment.textDirection)，曲面展平 \(adjustment.flattenCurve)")

        var input = original

        // 1) 去摩尔纹：边缘检测之后、方向分类之前，只改像素不改尺寸。
        if adjusted.moireSpec != nil {
            await models.load([.moire], paths: adjusted)
            guard !Task.isCancelled else { return nil }
            if let cleaned = await processor.removeMoire(input) { input = cleaned }
        }

        // 2) 沿用裁剪页确认的四角：base 坐标先按原方向角度反推回原图坐标。
        var quad: [CGPoint]?
        if let baseQuad {
            quad = modelDegrees == 0
                ? baseQuad
                : ScanFrameGeometry.inverseRotatedQuad(baseQuad, degrees: modelDegrees, size: original.size)
        }

        // 3) 文本方向分类：原图与四角一起旋转。
        if adjusted.orientationEnabled, adjusted.orientation != nil {
            await models.load([.geometry], paths: adjusted)
            guard !Task.isCancelled else { return nil }
            let degrees = CGFloat(await processor.orientationDegrees(input))
            if degrees != 0 {
                let size = input.size
                input = await processor.rotated(input, degrees: degrees)
                if let confirmed = quad {
                    quad = ScanFrameGeometry.rotatedQuad(confirmed, degrees: degrees, size: size)
                }
            }
        }

        // 4) 手动旋转角度沿用裁剪页的设置。
        if userDegrees != 0 {
            let size = input.size
            input = await processor.rotated(input, degrees: userDegrees)
            if let confirmed = quad {
                quad = ScanFrameGeometry.rotatedQuad(confirmed, degrees: userDegrees, size: size)
            }
        }

        // 5) 沿用已确认的四角选区，不回到裁剪页。
        if let confirmed = quad, ScanFrameGeometry.isValid(confirmed) {
            guard let cropped = await processor.rectify(input, quad: confirmed) else {
                VLOCRLogging.note("扫描：单图调整后四角裁剪失败，保留调整前结果", level: .warn)
                return nil
            }
            input = cropped
        }

        // 6) 曲面展平：与方向分类共用同一个常驻引擎。
        if adjusted.uvdocEnabled, adjusted.uvdoc != nil {
            await models.load([.geometry], paths: adjusted)
            guard !Task.isCancelled else { return nil }
            input = await processor.unwarp(input)
        }

        geometryImage = input
        processor.resetEnhancementCache()
        return input
    }

    /// 增强页点「裁剪」：回到**旋转后的原图**与上次的四角 / 手动角度，不再重判方向。
    private func recrop() {
        guard base != nil else { return }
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
