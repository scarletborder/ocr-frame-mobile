//
//  DocumentMetalEnhancer.swift
//  传统图像增强：系统文档增强滤镜 + Metal 计算着色器 + MPS 背景估计。
//
//  与 DocRes 的区别：不依赖任何模型文件，进增强页即可用。
//  「现代文档」优先走系统 CIDocumentEnhancer；不可用时回退到自研 Metal：
//  低分辨率形态学膨胀抹掉字迹 → 高斯模糊估计纸张照度 → 亮度通道光照除法，
//  并用字迹/高饱和彩色掩码保护红章与图表。
//  「重度模糊」用同一套背景做亮度拉普拉斯高频 + 低频局部对比。
//

import CoreImage
import CoreImage.CIFilterBuiltins
import CoreGraphics
import Foundation
import Metal
import MetalKit
import MetalPerformanceShaders

final class DocumentMetalEnhancer {

    enum Preset {
        case modern
        case rescue
    }

    private struct EnhanceParams {
        var mode: Float
        var strength: Float
        var saturation: Float
        var contrast: Float
        var brightness: Float
        var whitePoint: Float
        var detail: Float
        var inkProtection: Float
        var whiteBalance: Float
        var colorProtection: Float
        var highDetail: Float
    }

    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let pipeline: MTLComputePipelineState?
    private let ciContext: CIContext?

    init() {
        let device = MTLCreateSystemDefaultDevice()
        self.device = device
        self.commandQueue = device?.makeCommandQueue()
        self.ciContext = device.map {
            CIContext(mtlDevice: $0, options: [.cacheIntermediates: false])
        }
        if let device = device,
           let library = device.makeDefaultLibrary(),
           let function = library.makeFunction(name: "document_enhance"),
           let pipeline = try? device.makeComputePipelineState(function: function) {
            self.pipeline = pipeline
        } else {
            self.pipeline = nil
        }
    }

    func enhance(_ image: CGImage, preset: Preset) throws -> CGImage {
        // 系统文档增强滤镜在普通办公文档上的去阴影/增白效果明显优于手写算子；
        // 它同样由 Core Image 调度到 Metal GPU，失败时再回退到自研 Metal 管线。
        if preset == .modern, let ciContext = ciContext,
           let result = try? documentEnhancer(image, context: ciContext) {
            VLOCRLogging.note("扫描：增强使用系统文档增强滤镜")
            return result
        }

        guard let device = device,
              let commandQueue = commandQueue,
              let pipeline = pipeline else {
            throw VLError("当前设备不支持该图像增强方式。")
        }

        let loader = MTKTextureLoader(device: device)
        let source = try loader.newTexture(cgImage: image, options: [
            .SRGB: true,
            .origin: MTKTextureLoader.Origin.topLeft.rawValue,
            .textureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
        ])
        guard source.pixelFormat == .rgba8Unorm_srgb else {
            throw VLError("图像增强需要 RGBA8 sRGB 纹理（当前 \(source.pixelFormat.rawValue)）。")
        }

        let width = source.width
        let height = source.height
        guard width > 0, height > 0 else { throw VLError("图像尺寸无效。") }
        guard width >= 64, height >= 64 else { throw VLError("图像过小，无法使用该增强方式。") }

        // 背景只保留低频照度：1/8 分辨率 + 高斯模糊，显存和耗时可忽略。
        let backgroundDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm_srgb,
            width: max(1, width / 8),
            height: max(1, height / 8),
            mipmapped: false)
        backgroundDescriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        backgroundDescriptor.storageMode = .private

        let outputDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm_srgb,
            width: width,
            height: height,
            mipmapped: false)
        outputDescriptor.usage = [.shaderRead, .shaderWrite]
        // getBytes 需要 CPU 可见；iOS 统一内存下用 shared。
        outputDescriptor.storageMode = .shared

        guard let scaledBackground = device.makeTexture(descriptor: backgroundDescriptor),
              let dilatedBackground = device.makeTexture(descriptor: backgroundDescriptor),
              let blurredBackground = device.makeTexture(descriptor: backgroundDescriptor),
              let output = device.makeTexture(descriptor: outputDescriptor),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            throw VLError("无法创建图像增强缓冲区。")
        }

        let scaler = MPSImageBilinearScale(device: device)
        scaler.edgeMode = .clamp
        scaler.encode(commandBuffer: commandBuffer,
                      sourceTexture: source,
                      destinationTexture: scaledBackground)

        // 先在低分辨率背景上做形态学膨胀，抹掉深色字迹，避免把文字亮度当成阴影。
        let backgroundShortSide = min(scaledBackground.width, scaledBackground.height)
        let limitedKernel = min(9, backgroundShortSide)
        let kernelSize = max(3, limitedKernel % 2 == 0 ? limitedKernel - 1 : limitedKernel)
        let dilate = MPSImageAreaMax(device: device,
                                     kernelWidth: kernelSize,
                                     kernelHeight: kernelSize)
        dilate.encode(commandBuffer: commandBuffer,
                      sourceTexture: scaledBackground,
                      destinationTexture: dilatedBackground)

        let backgroundSide = Float(min(scaledBackground.width, scaledBackground.height))
        let sigma = max(0.5, min(backgroundSide * 0.02, 12.0))
        let blur = MPSImageGaussianBlur(device: device, sigma: sigma)
        blur.edgeMode = .clamp
        blur.encode(commandBuffer: commandBuffer,
                    sourceTexture: dilatedBackground,
                    destinationTexture: blurredBackground)

        var params = parameters(for: preset)
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw VLError("无法创建 GPU 编码器。")
        }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(blurredBackground, index: 1)
        encoder.setTexture(output, index: 2)
        encoder.setBytes(&params, length: MemoryLayout<EnhanceParams>.stride, index: 0)
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        encoder.endEncoding()

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error {
            throw VLError("GPU 增强失败：\(error.localizedDescription)")
        }

        return try makeCGImage(from: output)
    }

    private func documentEnhancer(_ image: CGImage, context: CIContext) throws -> CGImage {
        let input = CIImage(cgImage: image)
        let filter = CIFilter.documentEnhancer()
        filter.inputImage = input
        filter.amount = 0.8
        guard let output = filter.outputImage else {
            throw VLError("文档增强滤镜未能生成图片。")
        }
        let adjusted = output.applyingFilter("CIColorControls", parameters: [
            kCIInputSaturationKey: 1.04,
        ])
        let extent = input.extent.integral
        guard let result = context.createCGImage(adjusted, from: extent) else {
            throw VLError("文档增强滤镜未能输出图片。")
        }
        return result
    }

    private func parameters(for preset: Preset) -> EnhanceParams {
        switch preset {
        case .modern:
            return EnhanceParams(mode: 0, strength: 0.95, saturation: 1.04,
                                 contrast: 1.06, brightness: 0.01,
                                 whitePoint: 1.0, detail: 0,
                                 inkProtection: 0.7, whiteBalance: 1.0,
                                 colorProtection: 0.8, highDetail: 0)
        case .rescue:
            return EnhanceParams(mode: 1, strength: 1, saturation: 1.0,
                                 contrast: 1.10, brightness: 0.015,
                                 whitePoint: 1, detail: 0.2,
                                 inkProtection: 0.2, whiteBalance: 0,
                                 colorProtection: 0, highDetail: 0.35)
        }
    }

    private func makeCGImage(from texture: MTLTexture) throws -> CGImage {
        let width = texture.width
        let height = texture.height
        let bytesPerRow = width * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        bytes.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            texture.getBytes(base,
                             bytesPerRow: bytesPerRow,
                             from: MTLRegionMake2D(0, 0, width, height),
                             mipmapLevel: 0)
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: width,
                                  height: height,
                                  bitsPerComponent: 8,
                                  bitsPerPixel: 32,
                                  bytesPerRow: bytesPerRow,
                                  space: colorSpace,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue
                                      | CGBitmapInfo.byteOrder32Big.rawValue),
                                  provider: provider,
                                  decode: nil,
                                  shouldInterpolate: true,
                                  intent: .defaultIntent) else {
            throw VLError("无法生成增强后的图片。")
        }
        return image
    }
}
