//
//  QuickTranslateRenderer.swift
//  原位覆盖渲染规范（iOS 实现）：
//    1. 背景色：bbox 外扩 2~4px，取边框环带像素逐通道中位数；
//    2. 前景色：框内与背景色差最大的像素簇均值；
//    3. 字号：二分搜索不溢出的最大字号，保留对齐与方向；
//    4. 绘制：圆角 + 轻微羽化，预留 Inpainting 扩展接口。
//
//  输出一张透明底覆盖层 PNG/UIImage：全屏页把它叠在原截图上，
//  快捷指令预览则直接合成为一张图。
//

import CoreGraphics
import UIKit

/// 复杂背景（海报 / 漫画）的 Inpainting 扩展点；默认实现为背景色填充。
protocol QuickTranslateBackgroundFiller {
    func fill(rect: CGRect, color: UIColor, in context: CGContext)
}

struct QuickColorBackgroundFiller: QuickTranslateBackgroundFiller {
    func fill(rect: CGRect, color: UIColor, in context: CGContext) {
        let radius = min(max(rect.height * 0.12, 2), 8)
        context.saveGState()
        context.setShadow(offset: .zero, blur: 2, color: color.withAlphaComponent(0.55).cgColor)
        context.setFillColor(color.cgColor)
        UIBezierPath(roundedRect: rect, cornerRadius: radius).fill()
        context.restoreGState()
    }
}

enum QuickTranslateRenderer {

    /// 当前默认填充器；后续可替换为 Inpainting 实现而不改调用方。
    static var filler: QuickTranslateBackgroundFiller = QuickColorBackgroundFiller()

    static func renderOverlay(image: UIImage, items: [QuickOverlayItem]) -> UIImage? {
        guard !items.isEmpty, let pixels = QuickPixelBuffer(image: image) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let bounds = CGRect(origin: .zero, size: image.size)
        return UIGraphicsImageRenderer(size: image.size, format: format).image { rendererContext in
            let cg = rendererContext.cgContext
            for item in items {
                let clipped = item.bbox.intersection(bounds)
                guard clipped.width >= 2, clipped.height >= 2 else { continue }
                let margin = max(2, min(4, min(clipped.width, clipped.height) * 0.05))
                let rect = clipped.insetBy(dx: -margin, dy: -margin).intersection(bounds)
                let background = pixels.backgroundColor(for: clipped)
                let foreground = pixels.foregroundColor(for: clipped, background: background)
                filler.fill(rect: rect, color: background, in: cg)
                drawText(item: item, rect: rect, color: foreground, in: cg)
            }
        }
    }

    static func composite(image: UIImage, items: [QuickOverlayItem]) -> UIImage {
        guard let overlay = renderOverlay(image: image, items: items) else { return image }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let rect = CGRect(origin: .zero, size: image.size)
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            image.draw(in: rect)
            overlay.draw(in: rect)
        }
    }

    // MARK: - 文本拟合

    private static func drawText(item: QuickOverlayItem,
                                 rect: CGRect,
                                 color: UIColor,
                                 in context: CGContext) {
        let paddingX = max(2, min(6, rect.width * 0.03))
        let paddingY = max(1, min(4, rect.height * 0.06))
        let inner = rect.insetBy(dx: paddingX, dy: paddingY)
        guard inner.width > 4, inner.height > 4 else { return }

        let maxSize = min(max(inner.height, 8), 180)
        let minSize: CGFloat = 6
        var low = minSize
        var high = maxSize
        var best = minSize
        var iterations = 0
        while low <= high, iterations < 16 {
            iterations += 1
            let mid = (low + high) / 2
            if fits(item: item, fontSize: mid, size: inner.size) {
                best = mid
                low = mid + 0.5
            } else {
                high = mid - 0.5
            }
        }

        let attributes = textAttributes(item: item, fontSize: best, color: color)
        let text = item.translatedText as NSString
        let measured = text.boundingRect(with: CGSize(width: inner.width, height: .greatestFiniteMagnitude),
                                         options: [.usesLineFragmentOrigin, .usesFontLeading],
                                         attributes: attributes,
                                         context: nil)
        let drawHeight = min(ceil(measured.height), inner.height)

        context.saveGState()
        context.clip(to: rect)
        if abs(item.rotationRadians) > 0.0001 {
            let center = CGPoint(x: rect.midX, y: rect.midY)
            context.translateBy(x: center.x, y: center.y)
            context.rotate(by: CGFloat(item.rotationRadians))
            let drawRect = CGRect(x: -inner.width / 2,
                                  y: -drawHeight / 2,
                                  width: inner.width,
                                  height: drawHeight)
            text.draw(with: drawRect,
                      options: [.usesLineFragmentOrigin, .usesFontLeading],
                      attributes: attributes,
                      context: nil)
        } else {
            let drawRect = CGRect(x: inner.minX,
                                  y: inner.minY + max(0, (inner.height - drawHeight) / 2),
                                  width: inner.width,
                                  height: drawHeight)
            text.draw(with: drawRect,
                      options: [.usesLineFragmentOrigin, .usesFontLeading],
                      attributes: attributes,
                      context: nil)
        }
        context.restoreGState()
    }

    private static func fits(item: QuickOverlayItem, fontSize: CGFloat, size: CGSize) -> Bool {
        let attributes = textAttributes(item: item, fontSize: fontSize, color: .black)
        let measured = (item.translatedText as NSString).boundingRect(
            with: CGSize(width: size.width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attributes,
            context: nil)
        return measured.height <= size.height + 0.5 && measured.width <= size.width + 1.0
    }

    private static func textAttributes(item: QuickOverlayItem,
                                       fontSize: CGFloat,
                                       color: UIColor) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = max(0, fontSize * 0.12)
        paragraph.baseWritingDirection = item.direction == .rtl ? .rightToLeft : .leftToRight
        switch item.alignment {
        case .center:
            paragraph.alignment = .center
        case .start:
            paragraph.alignment = item.direction == .rtl ? .right : .left
        case .end:
            paragraph.alignment = item.direction == .rtl ? .left : .right
        }
        return [
            .font: UIFont.systemFont(ofSize: fontSize, weight: .regular),
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ]
    }
}

/// 截图像素缓冲（RGBA8），用于背景 / 前景色采样。
private struct QuickPixelBuffer {

    let width: Int
    let height: Int
    private let bytes: [UInt8]

    init?(image: UIImage) {
        guard let cg = image.cgImage else { return nil }
        let w = cg.width
        let h = cg.height
        guard w > 0, h > 0 else { return nil }
        let count = w * h * 4
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: count)
        defer { buffer.deallocate() }
        buffer.initialize(repeating: 0, count: count)
        guard let context = CGContext(data: buffer,
                                      width: w,
                                      height: h,
                                      bitsPerComponent: 8,
                                      bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                        | CGBitmapInfo.byteOrder32Big.rawValue) else {
            return nil
        }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        width = w
        height = h
        bytes = Array(UnsafeBufferPointer(start: buffer, count: count))
    }

    private func rgb(x: Int, y: Int) -> (Int, Int, Int)? {
        guard x >= 0, y >= 0, x < width, y < height else { return nil }
        let index = (y * width + x) * 4
        return (Int(bytes[index]), Int(bytes[index + 1]), Int(bytes[index + 2]))
    }

    func backgroundColor(for rect: CGRect) -> UIColor {
        let x0 = max(0, Int(floor(rect.minX)))
        let y0 = max(0, Int(floor(rect.minY)))
        let x1 = min(width - 1, Int(ceil(rect.maxX)) - 1)
        let y1 = min(height - 1, Int(ceil(rect.maxY)) - 1)
        guard x0 <= x1, y0 <= y1 else { return .white }
        let margin = max(2, min(4, Int(min(rect.width, rect.height) * 0.05)))
        let left = max(0, x0 - margin)
        let right = min(width - 1, x1 + margin)
        let top = max(0, y0 - margin)
        let bottom = min(height - 1, y1 + margin)

        var reds = [Int](repeating: 0, count: 256)
        var greens = [Int](repeating: 0, count: 256)
        var blues = [Int](repeating: 0, count: 256)
        var total = 0
        let span = max(1, ((right - left) + (bottom - top)) / 120)
        func add(_ x: Int, _ y: Int) {
            guard let (r, g, b) = rgb(x: x, y: y) else { return }
            reds[r] += 1
            greens[g] += 1
            blues[b] += 1
            total += 1
        }
        var x = left
        while x <= right {
            add(x, top)
            add(x, bottom)
            x += span
        }
        var y = top
        while y <= bottom {
            add(left, y)
            add(right, y)
            y += span
        }
        guard total > 0 else {
            if let (r, g, b) = rgb(x: (x0 + x1) / 2, y: (y0 + y1) / 2) {
                return UIColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
            }
            return .white
        }
        return UIColor(red: CGFloat(median(reds, total: total)) / 255,
                       green: CGFloat(median(greens, total: total)) / 255,
                       blue: CGFloat(median(blues, total: total)) / 255,
                       alpha: 1)
    }

    private func median(_ histogram: [Int], total: Int) -> Int {
        let target = total / 2
        var accumulated = 0
        for value in 0..<256 {
            accumulated += histogram[value]
            if accumulated > target { return value }
        }
        return 255
    }

    func foregroundColor(for rect: CGRect, background: UIColor) -> UIColor {
        var bgR: CGFloat = 0, bgG: CGFloat = 0, bgB: CGFloat = 0, bgA: CGFloat = 0
        guard background.getRed(&bgR, green: &bgG, blue: &bgB, alpha: &bgA) else { return .black }
        let br = Double(bgR * 255), bg = Double(bgG * 255), bb = Double(bgB * 255)
        let x0 = max(0, Int(floor(rect.minX)))
        let y0 = max(0, Int(floor(rect.minY)))
        let x1 = min(width - 1, Int(ceil(rect.maxX)) - 1)
        let y1 = min(height - 1, Int(ceil(rect.maxY)) - 1)
        guard x0 <= x1, y0 <= y1 else { return fallbackForeground(background) }
        let area = (x1 - x0 + 1) * (y1 - y0 + 1)
        let step = max(1, Int(sqrt(Double(area) / 1500.0)))
        var samples: [(Double, Int, Int, Int)] = []
        samples.reserveCapacity(1600)
        var y = y0
        while y <= y1 {
            var x = x0
            while x <= x1 {
                if let (r, g, b) = rgb(x: x, y: y) {
                    let dr = Double(r) - br
                    let dg = Double(g) - bg
                    let db = Double(b) - bb
                    samples.append((dr * dr + dg * dg + db * db, r, g, b))
                }
                x += step
            }
            y += step
        }
        guard let maxSample = samples.max(by: { $0.0 < $1.0 }) else {
            return fallbackForeground(background)
        }
        if maxSample.0 < 18 * 18 {
            return fallbackForeground(background)
        }
        samples.sort { $0.0 > $1.0 }
        let take = max(1, min(samples.count, samples.count / 6))
        var sumR = 0, sumG = 0, sumB = 0
        for sample in samples.prefix(take) {
            sumR += sample.1
            sumG += sample.2
            sumB += sample.3
        }
        return UIColor(red: CGFloat(sumR) / CGFloat(take) / 255,
                       green: CGFloat(sumG) / CGFloat(take) / 255,
                       blue: CGFloat(sumB) / CGFloat(take) / 255,
                       alpha: 1)
    }

    private func fallbackForeground(_ background: UIColor) -> UIColor {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard background.getRed(&r, green: &g, blue: &b, alpha: &a) else { return .black }
        let luminance = 0.299 * r + 0.587 * g + 0.114 * b
        return luminance < 0.5 ? .white : .black
    }
}
