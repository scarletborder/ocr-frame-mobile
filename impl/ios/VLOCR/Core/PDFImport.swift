//
//  PDFImport.swift
//  把 PDF 逐页渲染成图片，复用现有的扫描 / 增强 / 识别流水线。
//

import PDFKit
import UIKit

enum PDFImport {
    /// 每页最长边上限（像素）；与扫描流程的整页像素预算保持一致。
    static let maxDimension: CGFloat = 2000

    static func render(data: Data, maxDimension: CGFloat = PDFImport.maxDimension) throws -> [UIImage] {
        guard let document = PDFDocument(data: data), document.pageCount > 0 else {
            throw VLError("无法读取 PDF 文件。")
        }
        var pages: [UIImage] = []
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            let bounds = page.bounds(for: .mediaBox)
            let rotation = ((page.rotation % 360) + 360) % 360
            let size = (rotation == 90 || rotation == 270)
                ? CGSize(width: bounds.height, height: bounds.width)
                : bounds.size
            guard size.width > 0, size.height > 0 else { continue }
            let scale = min(maxDimension / max(size.width, size.height), 3.0)
            let target = CGSize(width: max(1, size.width * scale),
                                height: max(1, size.height * scale))
            let image = page.thumbnail(of: target, for: .mediaBox)
            pages.append(image)
        }
        guard !pages.isEmpty else {
            throw VLError("PDF 中没有可读取的页面。")
        }
        return pages
    }
}
