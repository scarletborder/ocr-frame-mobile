//
//  ScanFlowView.swift
//  扫描流程容器：
//    拍摄/选图 -> 四顶点矫正 -> 方向纠正 + 曲面展平（光波动画）-> 图像增强 -> 采纳
//  采纳后的图片交给 RecognizeView 走版面 + OCR。
//

import SwiftUI

struct ScanFlowView: View {

    /// 来自相册/文件的初始图；为 nil 时从相机开始。
    let initialImage: UIImage?
    let onFinish: (UIImage) -> Void

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: ModelStore
    @StateObject private var processor = ScanProcessor()

    private enum Phase { case camera, crop, processing, enhance }
    @State private var phase: Phase = .camera
    @State private var working: UIImage?
    @State private var quad: [CGPoint] = ScanProcessor.defaultQuad

    var body: some View {
        Group {
            switch phase {
            case .camera:
                CameraCaptureView(
                    frameMode: store.captureFrameMode,
                    onCapture: handleCapture,
                    onCancel: { dismiss() }
                )
            case .crop:
                if let image = working {
                    QuadCropView(
                        image: image,
                        initialQuad: quad,
                        onCancel: { dismiss() },
                        onFull: {
                            quad = ScanProcessor.defaultQuad
                            startGeometry()
                        },
                        onSelect: { adjusted in
                            quad = adjusted
                            startGeometry()
                        }
                    )
                }
            case .processing:
                processingView
            case .enhance:
                if let image = working {
                    EnhanceView(image: image, processor: processor) { result in
                        onFinish(result)
                        dismiss()
                    }
                }
            }
        }
        .task {
            await processor.configureAsync(docalignerPath: store.docalignerURL?.path,
                                           orientationPath: store.orientationURL?.path,
                                           uvdocPath: store.uvdocURL?.path,
                                           docresPath: store.docresURL?.path)
            bootstrap()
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
                Text("方向纠正 · 曲面展平").font(.subheadline).foregroundStyle(.white)
            }
        }
    }

    private func bootstrap() {
        guard let image = initialImage else { return }
        let normalized = processor.normalizedImage(image)
        working = normalized
        Task { @MainActor in
            quad = await processor.detectCorners(normalized)
            phase = .crop
        }
    }

    private func handleCapture(_ image: UIImage, _ detected: [CGPoint]?) {
        let normalized = processor.normalizedImage(image)
        working = normalized
        if detected != nil {
            // 框图模式：对归一化图重新检测，保证四角坐标与显示图一致
            Task { @MainActor in
                quad = await processor.detectCorners(normalized)
                phase = .crop
            }
        } else {
            quad = ScanProcessor.defaultQuad
            startGeometry()
        }
    }

    private func startGeometry() {
        guard let image = working else { return }
        phase = .processing
        Task { @MainActor in
            await Task.yield()
            // 四顶点透视矫正（CoreImage，同步但很快）
            let rectified = processor.rectify(image, quad: quad)
            working = rectified
            // 方向纠正（引擎可用时真正转正，否则透传）
            let oriented = await processor.orient(rectified)
            working = oriented
            // 曲面展平（引擎可用时真正展平，否则透传）
            let flat = await processor.unwarp(oriented)
            // 让光波动画至少可见一次，避免瞬间跳转
            try? await Task.sleep(nanoseconds: 700_000_000)
            working = flat
            phase = .enhance
        }
    }
}
