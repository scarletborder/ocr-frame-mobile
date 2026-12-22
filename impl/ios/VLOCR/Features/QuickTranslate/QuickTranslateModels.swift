//
//  QuickTranslateModels.swift
//  跨端「一键屏幕翻译」的数据模型：截图请求、原位覆盖项与文字方向。
//
//  bbox 一律使用**截图像素坐标**（截图先归一化为 scale=1），
//  与共享核心返回的块框同坐标系，平台渲染层只做 1:1 映射。
//

import CoreGraphics
import Foundation
import UIKit

struct QuickTranslatePreloadedResult {
    /// 已渲染的透明译文覆盖层。
    let overlayImage: UIImage
    let items: [QuickOverlayItem]
    let targetName: String
}

struct QuickTranslateRequest: Identifiable {
    let id = UUID()
    /// 已归一化为 scale=1 的整屏截图。
    let image: UIImage
    /// App Group inbox 中的临时文件，关闭后必须删除。
    let sourceURL: URL?
    /// 非 nil 表示直接展示上一次翻译结果，不再重新跑识别 / 翻译。
    let preloaded: QuickTranslatePreloadedResult?

    init(image: UIImage, sourceURL: URL? = nil, preloaded: QuickTranslatePreloadedResult? = nil) {
        self.image = image
        self.sourceURL = sourceURL
        self.preloaded = preloaded
    }
}

enum QuickTextDirection: String, Sendable {
    case ltr
    case rtl
}

enum QuickTextAlignment: String, Sendable {
    case start
    case center
    case end
}

struct QuickOverlayItem: Identifiable, Sendable {
    let id: UUID
    /// 截图物理像素坐标。
    let bbox: CGRect
    let originalText: String
    let translatedText: String
    let direction: QuickTextDirection
    let alignment: QuickTextAlignment
    /// 预留旋转角（弧度）。当前共享核心只输出轴对齐 bbox，固定为 0。
    let rotationRadians: Double

    init(id: UUID = UUID(),
         bbox: CGRect,
         originalText: String,
         translatedText: String,
         direction: QuickTextDirection = .ltr,
         alignment: QuickTextAlignment = .start,
         rotationRadians: Double = 0) {
        self.id = id
        self.bbox = bbox
        self.originalText = originalText
        self.translatedText = translatedText
        self.direction = direction
        self.alignment = alignment
        self.rotationRadians = rotationRadians
    }
}

struct QuickTranslateOutput: Sendable {
    let items: [QuickOverlayItem]
    let ocrSeconds: Double
    let translateSeconds: Double
}

extension TranslationLanguage {
    /// 译文是否为从右向左书写。
    var isRightToLeft: Bool {
        switch code {
        case "ar", "fa", "ps", "ur", "he", "yi", "sd", "ckb", "kk", "ug":
            return true
        default:
            return false
        }
    }
}
