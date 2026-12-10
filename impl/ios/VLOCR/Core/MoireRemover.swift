//
//  MoireRemover.swift
//  去摩尔纹（Moire-Zero · MZNet）的 Core ML 执行面。
//
//  阶段一里唯一的非 ONNX 模型：模型由 `tools/export_moire_mlpackage.py` 直接导出成
//  `.mlpackage`（mlprogram + FLOAT16），端上用 Core ML 跑，由系统调度到 Neural Engine。
//
//  端侧约定（与导出脚本同源，改一处必须同步另一处）：
//    输入  image  [1,3,S,S] float32，RGB，取值 [0,1]（只 /255，不减均值）
//    输出  output [1,3,S,S] float32，RGB，取值 [0,1]（已叠加残差、已 clamp 的整图）
//  S 由模型自身给出（读 MLMultiArray 约束），端上不写死；大图按 S 分块，
//  每块留一圈上下文（halo），只取中心区域拼接 —— 模型内部有按块统计的 LayerNorm，
//  块边界的像素不可信，直接整块拼会留下网格状接缝。
//

import CoreGraphics
import CoreImage
import CoreML
import Foundation

final class MoireRemover: @unchecked Sendable {

    private let model: MLModel
    private let inputName: String
    private let outputName: String
    private let inputWidth: Int
    private let inputHeight: Int
    /// 模型要求的输入 dtype（coremltools 默认 float32；跟着模型走，不硬编码）。
    private let inputDataType: MLMultiArrayDataType
    /// 分块重叠（像素）：只保留中心区域，边缘交给模型当上下文。
    private let halo: Int
    private let ciContext: CIContext
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    /// - Parameters:
    ///   - modelURL: `.mlpackage`（会编译一次并缓存到 Caches）或已编译的 `.mlmodelc`。
    ///   - halo: 分块重叠像素；实际值会被夹到输入边长的 1/4 以内。
    init(modelURL: URL, halo: Int = 32) throws {
        let compiled = try Self.compiledModelURL(for: modelURL)
        let configuration = MLModelConfiguration()
        // .all：ANE > GPU > CPU 由系统挑；去摩尔纹是纯卷积，ANE 最省电也最快。
        configuration.computeUnits = .all
        let model = try MLModel(contentsOf: compiled, configuration: configuration)
        let description = model.modelDescription

        guard let input = description.inputDescriptionsByName.first(where: { $0.value.type == .multiArray }),
              let constraint = input.value.multiArrayConstraint else {
            throw VLError("\(modelURL.lastPathComponent) 的输入不是 MLMultiArray，请用 tools/export_moire_mlpackage.py 重新导出。")
        }
        let shape = constraint.shape.map(\.intValue)
        guard shape.count == 4, shape[0] == 1, shape[1] == 3, shape[2] > 0, shape[3] > 0 else {
            throw VLError("去摩尔纹模型输入应为 [1,3,H,W]，实际 \(shape)。")
        }
        guard let output = description.outputDescriptionsByName.first(where: { $0.value.type == .multiArray }) else {
            throw VLError("去摩尔纹模型没有 MLMultiArray 输出，请用 tools/export_moire_mlpackage.py 重新导出。")
        }

        self.model = model
        self.inputName = input.key
        self.outputName = output.key
        self.inputHeight = shape[2]
        self.inputWidth = shape[3]
        self.inputDataType = constraint.dataType
        self.halo = max(0, min(halo, min(shape[2], shape[3]) / 4))
        self.ciContext = CIContext(options: [.cacheIntermediates: false])
    }

    /// 模型固定的输入边长（UI / 日志用）。
    var inputSize: CGSize { CGSize(width: inputWidth, height: inputHeight) }

    // MARK: - 推理

    /// 返回去掉摩尔纹后的整页图；`cancelled` 在分块之间检查（Core ML 单次 predict 不可中断）。
    ///
    /// 结果直接画进一张整页位图：不把每块结果串成 CIImage 链 —— 1200 万像素的页面有
    /// 几十块，链式合成会同时吊着几十张中间图，位图累加的内存可预测得多。
    func removeMoire(_ image: CGImage, cancelled: () -> Bool = { false }) throws -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        guard let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            return nil
        }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .none

        let source = CIImage(cgImage: image)
        let page = CGRect(x: 0, y: 0, width: width, height: height)
        // 核心区域边长：输入边长减去两侧上下文；小图时退化为「一块就够」。
        let core = max(1, min(inputWidth, inputHeight) - halo * 2)

        var top = 0
        while top < height {
            if cancelled() { return nil }
            var left = 0
            while left < width {
                if cancelled() { return nil }
                let coreRect = CGRect(x: left, y: top,
                                      width: min(core, width - left),
                                      height: min(core, height - top))
                if let tile = try predictTile(source, core: coreRect, page: page) {
                    // 左上角坐标 → Quartz 的左下角坐标（位图上下文原点在左下）。
                    context.draw(tile, in: CGRect(x: coreRect.minX,
                                                  y: page.height - coreRect.maxY,
                                                  width: coreRect.width,
                                                  height: coreRect.height))
                }
                left += core
            }
            top += core
        }
        return context.makeImage()
    }

    /// 单块推理：取「核心区域 + 一圈上下文」→ 白底铺满固定输入 → 只取回核心区域。
    private func predictTile(_ source: CIImage, core: CGRect, page: CGRect) throws -> CGImage? {
        let expanded = core.insetBy(dx: -CGFloat(halo), dy: -CGFloat(halo))
            .intersection(page)
            .integral
        guard !expanded.isEmpty else { return nil }
        // 核心区域在这块输入画布里的左上角偏移；贴边时上下文被裁掉，偏移自然变小。
        let dx = core.minX - expanded.minX
        let dy = core.minY - expanded.minY

        // CoreImage 的 y 轴向上：把「左上角坐标」翻成 CI 坐标。
        let expandedCI = CGRect(x: expanded.minX, y: page.height - expanded.maxY,
                                width: expanded.width, height: expanded.height)
        let placedCI = CGRect(x: dx, y: CGFloat(inputHeight) - (dy + expanded.height),
                              width: expanded.width, height: expanded.height)
        let moved = source.cropped(to: expandedCI)
            .transformed(by: CGAffineTransform(translationX: placedCI.minX - expandedCI.minX,
                                                y: placedCI.minY - expandedCI.minY))
        let canvasBounds = CGRect(x: 0, y: 0, width: inputWidth, height: inputHeight)
        let canvas = moved.composited(over: CIImage(color: CIColor.white).cropped(to: canvasBounds))

        let input = try MLMultiArray(shape: [1, 3,
                                             NSNumber(value: inputHeight),
                                             NSNumber(value: inputWidth)],
                                     dataType: inputDataType)
        let pixels = UnsafeMutablePointer<UInt8>.allocate(capacity: inputWidth * inputHeight * 4)
        defer { pixels.deallocate() }
        ciContext.render(canvas,
                         toBitmap: pixels,
                         rowBytes: inputWidth * 4,
                         bounds: canvasBounds,
                         format: .RGBA8,
                         colorSpace: colorSpace)
        write(pixels, into: input)

        let provider = try MLDictionaryFeatureProvider(
            dictionary: [inputName: MLFeatureValue(multiArray: input)])
        let prediction = try model.prediction(from: provider)
        guard let result = prediction.featureValue(for: outputName)?.multiArrayValue else { return nil }

        // 只取核心区域：外圈是给模型的上下文，不是结果。
        let tile = try makeImage(from: result)
        return tile.cropping(to: CGRect(x: dx, y: dy, width: core.width, height: core.height))
    }

    // MARK: - 像素 ↔ MLMultiArray

    /// RGBA8（top-down）→ [1,3,H,W] float，RGB 顺序，/255。
    private func write(_ buffer: UnsafePointer<UInt8>, into array: MLMultiArray) {
        let strides = array.strides.map(\.intValue)
        let plane = strides[1]
        let row = strides[2]
        let column = strides[3]
        let count = inputWidth * inputHeight

        switch array.dataType {
        case .float32:
            let data = array.dataPointer.bindMemory(to: Float32.self, capacity: array.count)
            for y in 0..<inputHeight {
                let line = buffer + y * inputWidth * 4
                let base = y * row
                for x in 0..<inputWidth {
                    let pixel = line + x * 4
                    data[base + x * column] = Float32(pixel[0]) / 255
                    data[base + plane + x * column] = Float32(pixel[1]) / 255
                    data[base + 2 * plane + x * column] = Float32(pixel[2]) / 255
                }
            }
        case .float16:
            let data = array.dataPointer.bindMemory(to: Float16.self, capacity: array.count)
            for y in 0..<inputHeight {
                let line = buffer + y * inputWidth * 4
                let base = y * row
                for x in 0..<inputWidth {
                    let pixel = line + x * 4
                    data[base + x * column] = Float16(Float(pixel[0]) / 255)
                    data[base + plane + x * column] = Float16(Float(pixel[1]) / 255)
                    data[base + 2 * plane + x * column] = Float16(Float(pixel[2]) / 255)
                }
            }
        default:
            for index in 0..<count {
                let line = buffer + index * 4
                array[index] = NSNumber(value: Double(line[0]) / 255)
                array[plane + index] = NSNumber(value: Double(line[1]) / 255)
                array[2 * plane + index] = NSNumber(value: Double(line[2]) / 255)
            }
        }
    }

    /// [1,3,H,W] float（[0,1]）→ RGBA8 图像（top-down）。
    private func makeImage(from array: MLMultiArray) throws -> CGImage {
        let shape = array.shape.map(\.intValue)
        guard shape.count == 4, shape[0] == 1, shape[1] >= 3 else {
            throw VLError("去摩尔纹模型输出应为 [1,3,H,W]，实际 \(shape)。")
        }
        let width = shape[3]
        let height = shape[2]
        let strides = array.strides.map(\.intValue)
        let plane = strides[1]
        let row = strides[2]
        let column = strides[3]

        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        func byte(_ value: Float) -> UInt8 {
            UInt8(clamping: Int((min(max(value, 0), 1) * 255).rounded()))
        }
        pixels.withUnsafeMutableBufferPointer { buffer in
            switch array.dataType {
            case .float32:
                let data = array.dataPointer.bindMemory(to: Float32.self, capacity: array.count)
                for y in 0..<height {
                    let base = y * row
                    for x in 0..<width {
                        let index = (y * width + x) * 4
                        buffer[index] = byte(data[base + x * column])
                        buffer[index + 1] = byte(data[base + plane + x * column])
                        buffer[index + 2] = byte(data[base + 2 * plane + x * column])
                    }
                }
            case .float16:
                let data = array.dataPointer.bindMemory(to: Float16.self, capacity: array.count)
                for y in 0..<height {
                    let base = y * row
                    for x in 0..<width {
                        let index = (y * width + x) * 4
                        buffer[index] = byte(Float(data[base + x * column]))
                        buffer[index + 1] = byte(Float(data[base + plane + x * column]))
                        buffer[index + 2] = byte(Float(data[base + 2 * plane + x * column]))
                    }
                }
            default:
                for y in 0..<height {
                    let base = y * row
                    for x in 0..<width {
                        let index = (y * width + x) * 4
                        buffer[index] = byte(array[base + x * column].floatValue)
                        buffer[index + 1] = byte(array[base + plane + x * column].floatValue)
                        buffer[index + 2] = byte(array[base + 2 * plane + x * column].floatValue)
                    }
                }
            }
        }

        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else {
            throw VLError("去摩尔纹结果无法转为图像。")
        }
        guard let image = CGImage(width: width, height: height,
                                  bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4,
                                  space: colorSpace,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil,
                                  shouldInterpolate: false, intent: .defaultIntent) else {
            throw VLError("去摩尔纹结果无法转为图像（\(width)×\(height)）。")
        }
        return image
    }

    // MARK: - 编译缓存

    /// `.mlpackage` 每次加载都要编译（30 MB 模型约 1–3 s），编译结果放进 Caches 复用；
    /// 用户换了同名模型时按修改时间重编。
    private static func compiledModelURL(for url: URL) throws -> URL {
        if url.pathExtension.lowercased() == "mlmodelc" { return url }
        let manager = FileManager.default
        let directory = manager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CompiledModels", isDirectory: true)
        let target = directory
            .appendingPathComponent(url.deletingPathExtension().lastPathComponent)
            .appendingPathExtension("mlmodelc")
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)

        if manager.fileExists(atPath: target.path),
           let built = try? target.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           let source = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           built >= source {
            return target
        }
        let compiled = try MLModel.compileModel(at: url)
        try? manager.removeItem(at: target)
        try manager.moveItem(at: compiled, to: target)
        return target
    }
}
