import AVFoundation
import CoreImage
import SwiftUI
import UIKit

struct CameraCaptureView: View {
    let frameMode: CaptureFrameMode
    let detector: ScanFrameDetector?
    let onCapture: (UIImage, Bool) -> Void
    let onCancel: () -> Void

    @StateObject private var camera = CameraController()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(session: camera.session)
                .ignoresSafeArea()
            if let frame = camera.detectedFrame {
                GeometryReader { geometry in
                    let rect = ScanFrameGeometry.aspectFillRect(image: frame.size, viewport: geometry.size)
                    Path { path in
                        path.addLines(frame.quad.map {
                            CGPoint(x: rect.minX + $0.x * rect.width, y: rect.minY + $0.y * rect.height)
                        })
                        path.closeSubpath()
                    }
                    .stroke(.green, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }

            VStack {
                HStack {
                    Button(action: onCancel) {
                        Image(systemName: "xmark")
                            .font(.title3.weight(.semibold))
                            .padding(12)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .accessibilityLabel("取消")
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)

                Spacer()

                if let error = camera.errorMessage {
                    Text(error)
                        .padding(12)
                        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 12))
                } else if frameMode.showsLiveFrame, detector == nil {
                    Text("正在准备框图…").font(.caption)
                } else if detector?.source == .vision, frameMode == .docaligner {
                    Text("外置框图不可用，正在使用系统框图").font(.caption)
                }

                HStack(spacing: 48) {
                    if frameMode.showsLiveFrame {
                        captureButton(icon: "squareshape.split.3x3", title: "使用框图", useFrame: true)
                            .disabled(detector == nil)
                    }
                    captureButton(icon: "camera", title: "整张照片", useFrame: false)
                }
                .disabled(!camera.isReady || camera.isCapturing)
                .padding(.bottom, 36)
            }
            .foregroundStyle(.white)
        }
        .onAppear {
            camera.setDetector(detector)
            camera.start(liveFrames: frameMode.showsLiveFrame)
        }
        .onChange(of: detector?.source) { _, _ in camera.setDetector(detector) }
        .onDisappear { camera.stop() }
    }

    private func captureButton(icon: String, title: String, useFrame: Bool) -> some View {
        Button {
            camera.capture { image in onCapture(image, useFrame) }
        } label: {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 26, weight: .semibold))
                    .frame(width: 72, height: 72)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.7), lineWidth: 2))
                Text(title).font(.caption)
            }
        }
    }
}

private struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.videoPreviewLayer.session = session
        view.videoPreviewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        view.updateRotation()
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var videoPreviewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

        override func layoutSubviews() {
            super.layoutSubviews()
            updateRotation()
        }

        func updateRotation() {
            if let connection = videoPreviewLayer.connection, connection.isVideoRotationAngleSupported(90),
               connection.videoRotationAngle != 90 {
                connection.videoRotationAngle = 90
            }
        }
    }
}

private final class CameraController: NSObject, ObservableObject {
    struct Frame {
        let quad: [CGPoint]
        let size: CGSize
    }

    let session = AVCaptureSession()
    @Published private(set) var detectedFrame: Frame?
    @Published private(set) var isReady = false
    @Published private(set) var isCapturing = false
    @Published private(set) var errorMessage: String?

    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "VLOCR.camera.session", qos: .userInitiated)
    private let detectorQueue = DispatchQueue(label: "VLOCR.camera.detector", qos: .userInitiated)
    private var detector: ScanFrameDetector?
    private var lastDetection = -Double.infinity
    private var loggedPreview = false
    private var configured = false
    private var active = false
    private var pendingCapture: ((UIImage) -> Void)?

    func setDetector(_ detector: ScanFrameDetector?) {
        detectorQueue.async {
            self.detector = detector
            self.lastDetection = -Double.infinity
            self.loggedPreview = false
        }
    }

    func start(liveFrames: Bool) {
        active = true
        Task { @MainActor in
            let allowed = await AVCaptureDevice.requestAccess(for: .video)
            guard active else { return }
            guard allowed else {
                errorMessage = "没有相机权限，请在 iOS 设置中允许访问相机。"
                VLOCRLogging.note("扫描：相机权限未授予", level: .warn)
                return
            }
            sessionQueue.async {
                let ready = self.configured || self.configure(liveFrames: liveFrames)
                if ready { self.session.startRunning() }
                let running = self.session.isRunning
                DispatchQueue.main.async {
                    guard self.active else { return }
                    self.isReady = running
                    if !running { self.errorMessage = "相机无法启动，请返回后重试。" }
                }
            }
        }
    }

    func stop() {
        active = false
        isReady = false
        pendingCapture = nil
        setDetector(nil)
        sessionQueue.async { self.session.stopRunning() }
    }

    private func configure(liveFrames: Bool) -> Bool {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return false }
        session.sessionPreset = .photo
        session.addInput(input)
        guard session.canAddOutput(photoOutput) else {
            session.removeInput(input)
            return false
        }
        session.addOutput(photoOutput)
        if liveFrames, session.canAddOutput(videoOutput) {
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: detectorQueue)
            session.addOutput(videoOutput)
        }

        for connection in [photoOutput.connection(with: .video), videoOutput.connection(with: .video)].compactMap({ $0 }) {
            if connection.isVideoRotationAngleSupported(90) { connection.videoRotationAngle = 90 }
        }
        configured = true
        return true
    }

    func capture(_ completion: @escaping (UIImage) -> Void) {
        guard isReady, !isCapturing else { return }
        isCapturing = true
        errorMessage = nil
        pendingCapture = completion
        sessionQueue.async {
            guard self.session.isRunning, self.photoOutput.connection(with: .video)?.isActive == true else {
                self.finishCapture(nil)
                return
            }
            self.photoOutput.capturePhoto(with: AVCapturePhotoSettings(), delegate: self)
        }
    }

    private func finishCapture(_ image: UIImage?) {
        DispatchQueue.main.async {
            guard let completion = self.pendingCapture else { return }
            self.pendingCapture = nil
            self.isCapturing = false
            if let image {
                completion(image)
            } else {
                self.errorMessage = "无法处理这张照片，请重新拍摄。"
            }
        }
    }
}

extension CameraController: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard error == nil, let data = photo.fileDataRepresentation() else {
            finishCapture(nil)
            return
        }
        let image = autoreleasepool { ScanFrameDetector.decodePhoto(data) }
        finishCapture(image)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor settings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        if let error {
            VLOCRLogging.note("扫描：拍摄失败：\(error.localizedDescription)", level: .warn)
            finishCapture(nil)
        }
    }
}

extension CameraController: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let started = ProcessInfo.processInfo.systemUptime
        guard let detector, started - lastDetection >= 0.25,
              let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastDetection = started
        let frame: Frame? = autoreleasepool {
            let image = CIImage(cvPixelBuffer: buffer)
            guard let points = try? detector.detect(image) else { return nil }
            if !loggedPreview {
                loggedPreview = true
                let millis = (ProcessInfo.processInfo.systemUptime - started) * 1000
                VLOCRLogging.note("扫描：实时框图 \(detector.source.title)，首次有效框 \(Int(millis)) ms")
            }
            return Frame(quad: points, size: image.extent.size)
        }
        DispatchQueue.main.async {
            guard self.active else { return }
            self.detectedFrame = frame
        }
    }
}
