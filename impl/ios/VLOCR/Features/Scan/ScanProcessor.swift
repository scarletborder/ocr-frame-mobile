//
//  ScanProcessor.swift
//  扫描流程的图像处理层。
//
//  优先使用 impl/shard 的 ONNX 引擎（docaligner / UVDoc / DocRes），
//  引擎未链接或模型缺失时自动降级：
//    · 框图：Vision VNDetectDocumentSegmentationRequest（系统原生）；
//    · 透视矫正：CoreImage CIPerspectiveCorrection；
//    · 曲面展平：透传；
//    · 图像增强：无模型预设用 CoreImage，AI 预设（DocRes）未加载时退回 CI 近似。
//
//  四顶点 quad 统一为归一化 UI 坐标（左上原点，顺序 tl/tr/br/bl）。
//

import CoreImage
import UIKit
import Vision

enum EnhancePreset: Int, CaseIterable, Identifiable {
    case original = 0
    case classical = 1
    case modern = 2
    case crispBW = 3
    case demoire = 4
    case deepRescue = 5
    case archival = 6

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .original: return "原图"
        case .classical: return "古典文献 / 精细注音保护"
        case .modern: return "现代文档 / AI 电子原件级"
        case .crispBW: return "极致清晰黑白 / 省墨打印"
        case .demoire: return "拍屏幕 / 去摩尔纹"
        case .deepRescue: return "重度模糊 / 残损抢救"
        case .archival: return "档案级原貌留存"
        }
    }

    var subtitle: String {
        switch self {
        case .original: return "不处理"
        case .classical: return "低频光照拉平 + 高频微锐化，保留细小注音点"
        case .modern: return "增白 + 去阴影，保留红章与彩色图表"
        case .crispBW: return "高对比黑白，打印省墨"
        case .demoire: return "当前版本暂未启用（缺少去摩尔纹模型）"
        case .deepRescue: return "强锐化 + 对比度提升，用于模糊/残损"
        case .archival: return "只做几何矫正与轻微提亮，保留原色"
        }
    }

    /// DocRes 的提示词任务；nil 表示该预设不使用 DocRes。
    var docResTask: String? {
        switch self {
        case .modern: return "appearance"
        case .deepRescue: return "deblurring"
        default: return nil
        }
    }

    var isEnabled: Bool { self != .demoire }
}

/// 引擎内部通过串行队列访问，实际线程安全；标成 Sendable 以便在后台闭包里使用。
extension VLOCRScanEngine: @unchecked Sendable {}

final class ScanProcessor: ObservableObject {

    private static let workQueue = DispatchQueue(label: "VLOCR.scan", qos: .userInitiated)
    private let ciContext = CIContext()
    private var scan: VLOCRScanEngine?

    static let defaultQuad: [CGPoint] = [
        CGPoint(x: 0.06, y: 0.06), CGPoint(x: 0.94, y: 0.06),
        CGPoint(x: 0.94, y: 0.94), CGPoint(x: 0.06, y: 0.94),
    ]

    /// 按设置创建扫描引擎；模型缺失的能力自动跳过（对应接口返回 nil 后降级）。
    ///
    /// 必须在后台队列加载：多个 ONNX 模型串行加载可能耗时数秒，
    /// 在主线程同步加载会触发 iOS watchdog 直接杀掉 App（表现为「点击后闪退、无日志」）。
    func configureAsync(docalignerPath: String?, orientationPath: String?,
                        uvdocPath: String?, docresPath: String?) async {
        scan = nil
        VLOCRLogging.note("扫描：开始检查前置引擎")
        guard VLOCREngine.scanEngineAvailable() else {
            VLOCRLogging.note("扫描：前置引擎未链接，使用系统图像处理")
            return
        }
        guard docalignerPath != nil || orientationPath != nil || uvdocPath != nil || docresPath != nil else {
            VLOCRLogging.note("扫描：未配置前置模型，使用系统图像处理")
            return
        }
        VLOCRLogging.note("扫描：开始加载前置模型")
        let engine: VLOCRScanEngine? = await withCheckedContinuation { continuation in
            Self.workQueue.async {
                do {
                    continuation.resume(returning: try VLOCRScanEngine(docalignerPath: docalignerPath,
                                                                       orientationPath: orientationPath,
                                                                       uvdocPath: uvdocPath,
                                                                       docresPath: docresPath))
                } catch {
                    VLOCRLogging.note("扫描引擎创建失败：\(error.localizedDescription)", level: .warn)
                    continuation.resume(returning: nil)
                }
            }
        }
        scan = engine
        if engine != nil {
            VLOCRLogging.note("扫描：前置引擎已就绪")
        }
    }

    // MARK: - 方向归一化

    /// 把 EXIF 方向烘进像素，保证后续 Vision / CoreImage / 显示使用同一坐标系。
    func normalizedImage(_ image: UIImage) -> UIImage {
        guard let cg = ImageTools.normalizedCGImage(from: image) else { return image }
        return UIImage(cgImage: cg, scale: image.scale, orientation: .up)
    }

    // MARK: - 框图检测

    /// 返回归一化 UI 坐标（左上原点）四角；docaligner 不可用时退回 Vision。
    func detectCorners(_ image: UIImage) async -> [CGPoint] {
        guard let cg = ImageTools.normalizedCGImage(from: image) else { return Self.defaultQuad }
        if let scan {
            let points: [CGPoint]? = await withCheckedContinuation { continuation in
                Self.workQueue.async {
                    do {
                        let result = try scan.detectCorners(cg)
                        continuation.resume(returning: result.count == 4 ? result.map(\.cgPointValue) : nil)
                    } catch {
                        VLOCRLogging.note("docaligner 检测失败，退回 Vision：\(error.localizedDescription)",
                                          level: .warn)
                        continuation.resume(returning: nil)
                    }
                }
            }
            if let points { return points }
        }
        return await visionDetect(cg)
    }

    private func visionDetect(_ cg: CGImage) async -> [CGPoint] {
        await withCheckedContinuation { continuation in
            Self.workQueue.async {
                let request = VNDetectDocumentSegmentationRequest()
                let handler = VNImageRequestHandler(cgImage: cg, options: [:])
                do {
                    try handler.perform([request])
                    if let obs = request.results?.first as? VNRectangleObservation {
                        // Vision 归一化坐标原点在左下，转 UI 左上
                        func conv(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x, y: 1 - p.y) }
                        continuation.resume(returning: [conv(obs.topLeft), conv(obs.topRight),
                                                        conv(obs.bottomRight), conv(obs.bottomLeft)])
                        return
                    }
                } catch {
                    // 落到默认四角
                }
                continuation.resume(returning: Self.defaultQuad)
            }
        }
    }

    // MARK: - 透视矫正

    func rectify(_ image: UIImage, quad: [CGPoint]) -> UIImage {
        guard quad.count == 4, let cg = ImageTools.normalizedCGImage(from: image) else { return image }
        let ci = CIImage(cgImage: cg)
        let w = ci.extent.width, h = ci.extent.height
        // UI 左上原点 -> CI 左下原点
        let pts = quad.map { CGPoint(x: $0.x * w, y: (1 - $0.y) * h) }
        guard let filter = CIFilter(name: "CIPerspectiveCorrection") else { return image }
        filter.setValue(ci, forKey: kCIInputImageKey)
        filter.setValue(CIVector(cgPoint: pts[0]), forKey: "inputTopLeft")
        filter.setValue(CIVector(cgPoint: pts[1]), forKey: "inputTopRight")
        filter.setValue(CIVector(cgPoint: pts[2]), forKey: "inputBottomRight")
        filter.setValue(CIVector(cgPoint: pts[3]), forKey: "inputBottomLeft")
        guard let out = filter.outputImage,
              let cgOut = ciContext.createCGImage(out, from: out.extent) else { return image }
        return UIImage(cgImage: cgOut, scale: image.scale, orientation: .up)
    }

    // MARK: - 方向纠正

    /// 逆时针转正；无模型 / 失败 / 已正立时原图返回。
    func orient(_ image: UIImage) async -> UIImage {
        guard let scan, let cg = ImageTools.normalizedCGImage(from: image) else { return image }
        let angle: Int = await withCheckedContinuation { continuation in
            Self.workQueue.async {
                continuation.resume(returning: Int(scan.orientAngle(on: cg)))
            }
        }
        guard angle > 0 else { return image }
        return rotate(image, ccwDegrees: angle)
    }

    private func rotate(_ image: UIImage, ccwDegrees: Int) -> UIImage {
        guard let cg = ImageTools.normalizedCGImage(from: image) else { return image }
        var ci = CIImage(cgImage: cg)
        switch ccwDegrees % 360 {
        case 90: ci = ci.oriented(.left)     // 逆时针 90°
        case 180: ci = ci.oriented(.down)
        case 270: ci = ci.oriented(.right)   // 逆时针 270° = 顺时针 90°
        default: return image
        }
        guard let out = ciContext.createCGImage(ci, from: ci.extent) else { return image }
        return UIImage(cgImage: out, scale: image.scale, orientation: .up)
    }

    // MARK: - 曲面展平

    func unwarp(_ image: UIImage) async -> UIImage {
        guard let scan, let cg = ImageTools.normalizedCGImage(from: image) else { return image }
        let result: UIImage? = await withCheckedContinuation { continuation in
            Self.workQueue.async {
                do {
                    continuation.resume(returning: try scan.unwarp(cg))
                } catch {
                    VLOCRLogging.note("曲面展平失败：\(error.localizedDescription)", level: .warn)
                    continuation.resume(returning: nil)
                }
            }
        }
        return result ?? image
    }

    // MARK: - 图像增强

    func enhance(_ image: UIImage, preset: EnhancePreset) async -> UIImage {
        guard preset != .original else { return image }
        if let task = preset.docResTask, let scan,
           let cg = ImageTools.normalizedCGImage(from: image) {
            let result: UIImage? = await withCheckedContinuation { continuation in
                Self.workQueue.async {
                    do {
                        continuation.resume(returning: try scan.enhance(cg, task: task))
                    } catch {
                        VLOCRLogging.note("DocRes 增强失败，退回 CoreImage：\(error.localizedDescription)",
                                          level: .warn)
                        continuation.resume(returning: nil)
                    }
                }
            }
            if let result { return result }
        }
        return coreImageEnhance(image, preset: preset)
    }

    private func coreImageEnhance(_ image: UIImage, preset: EnhancePreset) -> UIImage {
        guard let cg = ImageTools.normalizedCGImage(from: image) else { return image }
        var ci = CIImage(cgImage: cg)
        switch preset {
        case .original:
            return image
        case .classical:
            ci = apply(ci, "CIExposureAdjust", ["inputEV": 0.25]) ?? ci
            ci = apply(ci, "CISharpenLuminance", ["inputSharpness": 0.5]) ?? ci
        case .modern:
            ci = apply(ci, "CIColorControls", [
                kCIInputSaturationKey: 1.05,
                kCIInputContrastKey: 1.15,
                kCIInputBrightnessKey: 0.04,
            ]) ?? ci
            ci = apply(ci, "CIExposureAdjust", ["inputEV": 0.35]) ?? ci
        case .crispBW:
            ci = apply(ci, "CIColorControls", [
                kCIInputSaturationKey: 0.0,
                kCIInputContrastKey: 1.6,
                kCIInputBrightnessKey: 0.06,
            ]) ?? ci
        case .demoire:
            return image
        case .deepRescue:
            ci = apply(ci, "CISharpenLuminance", ["inputSharpness": 1.2]) ?? ci
            ci = apply(ci, "CIColorControls", [
                kCIInputContrastKey: 1.25,
                kCIInputBrightnessKey: 0.03,
            ]) ?? ci
        case .archival:
            ci = apply(ci, "CIColorControls", [kCIInputBrightnessKey: 0.02]) ?? ci
        }
        guard let out = ciContext.createCGImage(ci, from: ci.extent) else { return image }
        return UIImage(cgImage: out, scale: image.scale, orientation: .up)
    }

    private func apply(_ image: CIImage, _ name: String, _ params: [String: Any]) -> CIImage? {
        guard let filter = CIFilter(name: name) else { return nil }
        filter.setValue(image, forKey: kCIInputImageKey)
        for (k, v) in params { filter.setValue(v, forKey: k) }
        return filter.outputImage
    }
}
