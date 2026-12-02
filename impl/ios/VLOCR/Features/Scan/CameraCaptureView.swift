//
//  CameraCaptureView.swift
//  拍摄页：AVFoundation 预览 + Vision 低频实时框图 + 双按钮。
//
//  只有 captureFrameMode != .none 时才显示双按钮：
//    · 网格顶点（squareshape.split.3x3）：使用当前框图结果，进入四顶点微调；
//    · 相机（camera）：直接使用整张照片（四角=整图内缩）。
//

import AVFoundation
import SwiftUI
import UIKit
import Vision

struct CameraCaptureView: View {

    let frameMode: CaptureFrameMode
    @StateObject private var camera = CameraController()

    /// (照片, 初始四角或 nil 表示整图)
    let onCapture: (UIImage, [CGPoint]?) -> Void
    let onCancel: () -> Void

    var body: some View {
        ZStack {
            CameraPreview(session: camera.session)
                .ignoresSafeArea()

            if frameMode.showsLiveFrame, let quad = camera.detectedQuad {
                QuadOverlay(quad: quad)
                    .ignoresSafeArea()
            }

            VStack {
                HStack {
                    Button {
                        camera.stop()
                        onCancel()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.title3.weight(.semibold))
                            .padding(12)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)

                Spacer()

                if frameMode.showsLiveFrame {
                    HStack(spacing: 48) {
                        captureButton(icon: "squareshape.split.3x3", title: "使用框图") {
                            camera.capture { image in
                                camera.stop()
                                onCapture(image, camera.detectedQuad)
                            }
                        }
                        captureButton(icon: "camera", title: "整张照片") {
                            camera.capture { image in
                                camera.stop()
                                onCapture(image, nil)
                            }
                        }
                    }
                    .padding(.bottom, 36)
                } else {
                    captureButton(icon: "camera", title: "拍摄") {
                        camera.capture { image in
                            camera.stop()
                            onCapture(image, nil)
                        }
                    }
                    .padding(.bottom, 36)
                }
            }
        }
        .onAppear { camera.start() }
        .onDisappear { camera.stop() }
    }

    private func captureButton(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 26, weight: .semibold))
                    .frame(width: 72, height: 72)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.7), lineWidth: 2))
                Text(title).font(.caption).foregroundStyle(.white)
            }
        }
    }
}

/// 预览层。
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.videoPreviewLayer.session = session
        view.videoPreviewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var videoPreviewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
}

/// 四角连线覆盖层（归一化 UI 坐标）。
struct QuadOverlay: View {
    let quad: [CGPoint]

    var body: some View {
        GeometryReader { geo in
            let pts = quad.map { CGPoint(x: $0.x * geo.size.width, y: $0.y * geo.size.height) }
            Path { path in
                guard pts.count == 4 else { return }
                path.move(to: pts[0])
                path.addLine(to: pts[1])
                path.addLine(to: pts[2])
                path.addLine(to: pts[3])
                path.closeSubpath()
            }
            .stroke(.green, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 相机控制

@MainActor
final class CameraController: NSObject, ObservableObject {

    nonisolated(unsafe) let session = AVCaptureSession()
    @Published private(set) var detectedQuad: [CGPoint]?

    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "VLOCR.camera")
    private var configured = false
    nonisolated(unsafe) private var lastDetect = Date.distantPast
    private var pendingCapture: ((UIImage) -> Void)?

    func start() {
        if !configured { configure() }
        guard !session.isRunning else { return }
        queue.async { [weak self] in self?.session.startRunning() }
    }

    func stop() {
        guard session.isRunning else { return }
        queue.async { [weak self] in self?.session.stopRunning() }
    }

    private func configure() {
        configured = true
        session.beginConfiguration()
        session.sessionPreset = .photo

        if let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
           let input = try? AVCaptureDeviceInput(device: device),
           session.canAddInput(input) {
            session.addInput(input)
        }
        if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }

        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }

        session.commitConfiguration()
    }

    func capture(_ completion: @escaping (UIImage) -> Void) {
        pendingCapture = completion
        let settings = AVCapturePhotoSettings()
        photoOutput.capturePhoto(with: settings, delegate: self)
    }
}

extension CameraController: AVCapturePhotoCaptureDelegate {
    nonisolated func photoOutput(_ output: AVCapturePhotoOutput,
                                 didFinishProcessingPhoto photo: AVCapturePhoto,
                                 error: Error?) {
        guard let data = photo.fileDataRepresentation(), let image = UIImage(data: data) else { return }
        Task { @MainActor in
            let handler = self.pendingCapture
            self.pendingCapture = nil
            handler?(image)
        }
    }
}

extension CameraController: AVCaptureVideoDataOutputSampleBufferDelegate {
    nonisolated func captureOutput(_ output: AVCaptureOutput,
                                   didOutput sampleBuffer: CMSampleBuffer,
                                   from connection: AVCaptureConnection) {
        let now = Date()
        guard now.timeIntervalSince(lastDetect) > 0.5 else { return }
        lastDetect = now
        guard let pixel = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let request = VNDetectDocumentSegmentationRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixel, options: [:])
        guard (try? handler.perform([request])) != nil,
              let obs = request.results?.first as? VNRectangleObservation else { return }
        func conv(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x, y: 1 - p.y) }
        let quad = [conv(obs.topLeft), conv(obs.topRight), conv(obs.bottomRight), conv(obs.bottomLeft)]
        Task { @MainActor in self.detectedQuad = quad }
    }
}
