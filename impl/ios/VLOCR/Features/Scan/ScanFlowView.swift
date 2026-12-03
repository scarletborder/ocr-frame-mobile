//
//  ScanFlowView.swift
//  扫描流程容器：
//    拍摄/选图 -> 框图四角（命中即无感采纳）-> 方向纠正 + 曲面展平（光波动画）-> 图像增强 -> 采纳
//  框图模型没给出可靠四角时，才退回手动四角编辑；相机「整张照片」不裁切。
//  采纳后的图片交给 RecognizeView 走版面 + OCR。
//
//  注意：这里**不依赖 @EnvironmentObject**，所有配置由调用方显式传入，
//  避免 fullScreenCover 环境下环境对象缺失导致 body 求值时 fatalError。
//

import SwiftUI

struct ScanFlowView: View {

    /// 来自相册/文件的初始图；为 nil 时从相机开始。
    let initialImage: UIImage?
    let captureFrameMode: CaptureFrameMode
    let docalignerPath: String?
    let orientationPath: String?
    let uvdocPath: String?
    let docresPath: String?
    let onPrepareDocRes: () -> Void
    let onFinish: (UIImage) -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var processor = ScanProcessor()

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

    init(initialImage: UIImage?,
         captureFrameMode: CaptureFrameMode,
         docalignerPath: String?,
         orientationPath: String?,
         uvdocPath: String?,
         docresPath: String?,
         onPrepareDocRes: @escaping () -> Void,
         onFinish: @escaping (UIImage) -> Void) {
        self.initialImage = initialImage
        self.captureFrameMode = captureFrameMode
        self.docalignerPath = docalignerPath
        self.orientationPath = orientationPath
        self.uvdocPath = uvdocPath
        self.docresPath = docresPath
        self.onPrepareDocRes = onPrepareDocRes
        self.onFinish = onFinish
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
                    onCancel: { dismiss() }
                )
            case .preparing:
                ZStack {
                    Color.black.ignoresSafeArea()
                    ProgressView("正在准备图片…").tint(.white).foregroundStyle(.white)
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
                    EnhanceView(image: image, processor: processor, docresPath: docresPath,
                                onPrepareDocRes: onPrepareDocRes,
                                onCancel: { dismiss() },
                                onCrop: recrop) { result in
                        onFinish(result)
                        dismiss()
                    }
                }
            }
        }
        .task {
            // 相册/文件选图一律先跑框图模型：相机页关掉实时框图时静图检测也照样执行，
            // 用户看不到额外的操作步骤，只有模型没找到四角时才退回手动裁剪。
            let mode: CaptureFrameMode = initialImage == nil
                ? captureFrameMode
                : (captureFrameMode.showsLiveFrame ? captureFrameMode : .vision)
            let detector = await processor.makeDetector(mode: mode, path: docalignerPath)
            guard !Task.isCancelled else { return }
            self.detector = detector
            if let initialImage {
                await prepare(initialImage, useFrame: true)
            }
        }
    }

    private var processingView: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image = working {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .padding(.horizontal, 12)
            }
            ScanSweepOverlay()
            VStack(spacing: 10) {
                ProgressView().tint(.white)
                Text("正在处理页面…").font(.subheadline).foregroundStyle(.white)
            }
        }
    }

    private func prepare(_ image: UIImage, useFrame: Bool) async {
        guard let normalized = await processor.normalizedImage(image) else {
            VLOCRLogging.note("扫描：无法解码扫描图片", level: .warn)
            dismiss()
            return
        }
        source = normalized
        working = normalized
        guard useFrame, let detector else {
            startGeometry(normalized, quad: nil)
            return
        }
        let detected = await processor.detectCorners(normalized, detector: detector)
        guard !Task.isCancelled else { return }
        if let detected, ScanFrameGeometry.isValid(detected) {
            // 框图结果直接采纳：不再插入一步手动四角编辑。
            VLOCRLogging.note("扫描：直接采纳框图四角，跳过手动裁剪")
            startGeometry(normalized, quad: detected)
            return
        }
        quad = ScanFrameGeometry.manualQuad
        cropMessage = captureFrameMode == .docaligner && detector.source != .docaligner
            ? "外置框图不可用，已使用系统框图；未找到可靠边框，请拖动四角。"
            : "未找到可靠边框，请拖动四角，或送入全图。"
        cropReturnsToEnhance = false
        phase = .crop
    }

    private func handleCapture(_ image: UIImage, _ useFrame: Bool) {
        VLOCRLogging.note("扫描：已收到相机照片，\(useFrame ? "使用框图" : "整张照片")")
        phase = .preparing
        Task { await prepare(image, useFrame: useFrame) }
    }

    private func startGeometry(_ image: UIImage, quad selection: [CGPoint]?) {
        source = image
        working = image
        detector = nil
        phase = .processing
        Task { @MainActor in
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
            let oriented = await processor.orient(input, path: orientationPath)
            let flattened = await processor.unwarp(oriented, path: uvdocPath)
            working = flattened
            geometryImage = flattened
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
            dismiss()
        }
    }
}
