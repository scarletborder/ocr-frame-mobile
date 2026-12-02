//
//  ScanFlowView.swift
//  扫描流程容器：
//    拍摄/选图 -> 四顶点矫正 -> 方向纠正 + 曲面展平（光波动画）-> 图像增强 -> 采纳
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
    @State private var working: UIImage?
    @State private var detector: ScanFrameDetector?
    @State private var quad = ScanFrameGeometry.manualQuad
    @State private var cropMessage = ""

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
                        onCancel: { dismiss() },
                        onFull: { startGeometry(image, quad: nil) },
                        onSelect: { startGeometry(image, quad: $0) }
                    )
                }
            case .processing:
                processingView
            case .enhance:
                if let image = working {
                    EnhanceView(image: image, processor: processor, docresPath: docresPath,
                                onPrepareDocRes: onPrepareDocRes, onCancel: { dismiss() }) { result in
                        onFinish(result)
                        dismiss()
                    }
                }
            }
        }
        .task {
            let detector = await processor.makeDetector(mode: captureFrameMode, path: docalignerPath)
            guard !Task.isCancelled else { return }
            self.detector = detector
            if let initialImage {
                await prepare(initialImage, useFrame: captureFrameMode.showsLiveFrame)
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
        working = normalized
        guard useFrame, let detector else {
            startGeometry(normalized, quad: nil)
            return
        }
        let detected = await processor.detectCorners(normalized, detector: detector)
        guard !Task.isCancelled else { return }
        quad = detected ?? ScanFrameGeometry.manualQuad
        if detected == nil {
            cropMessage = "未找到可靠边框，请拖动四角，或送入全图。"
        } else if detector.source != captureFrameMode {
            cropMessage = "外置框图不可用，已使用系统框图。"
        } else {
            cropMessage = "已检测边框，可拖动四角微调。"
        }
        phase = .crop
    }

    private func handleCapture(_ image: UIImage, _ useFrame: Bool) {
        VLOCRLogging.note("扫描：已收到相机照片，\(useFrame ? "使用框图" : "整张照片")")
        phase = .preparing
        Task { await prepare(image, useFrame: useFrame) }
    }

    private func startGeometry(_ image: UIImage, quad selection: [CGPoint]?) {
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
                let points = selection.map { String(format: "%.3f,%.3f", $0.x, $0.y) }.joined(separator: " | ")
                VLOCRLogging.note("扫描：采用四角选区 \(points)，\(Int(image.size.width))×\(Int(image.size.height)) → \(Int(input.size.width))×\(Int(input.size.height))")
            } else {
                input = image
                VLOCRLogging.note("扫描：采用全图，跳过四角裁剪")
            }
            working = input
            let oriented = await processor.orient(input, path: orientationPath)
            working = await processor.unwarp(oriented, path: uvdocPath)
            phase = .enhance
        }
    }
}
