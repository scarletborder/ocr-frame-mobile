//
//  Models.swift
//  iOS 侧的展示用值对象。VL 线规则（标签表、提示词、阅读顺序、Markdown）
//  全部在 impl/shard 的共享核心里，这里不允许再出现第二份。
//

import CoreGraphics
import Foundation
import UIKit

/// 阶段二两条识别线（VL / 传统 OCR）的共同执行面。
///
/// 队列只认这个协议：`ProjectLibrary` 不关心当前装的是哪一条线，
/// 切换方案由 `ModelStageDirector.pipeline()` 在装载阶段决定。
protocol RecognizeRunning: Sendable {
    func recognize(image: UIImage, progress: ((Int, Int) -> Void)?) async throws -> PageOutput
}

extension RecognizeRunning {
    /// 不带进度的便捷重载。
    ///
    /// 协议要求本身不能带默认参数值，所以通过协议类型（`any RecognizeRunning`）调用时
    /// 必须显式写 `progress:`；这里补一个转发版本，队列侧照旧写 `recognize(image:)`。
    func recognize(image: UIImage) async throws -> PageOutput {
        try await recognize(image: image, progress: nil)
    }
}

struct VLError: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    init(_ message: String) {
        self.message = message
    }
}

/// 预设信息由共享核心提供（vlcore_preset_*），避免两端各写一份。
enum VLPreset {
    static let name = VLOCREngine.presetName()
    static let version = VLOCREngine.presetVersion()
    static let pipelineVersion = VLOCREngine.pipelineVersion()
    static let maxNewTokens = VLOCREngine.maxNewTokens()
}

/// 单块识别结果。label 是官方 25 类标签之一（text / table / display_formula …）。
struct RecognizedBlock: Identifiable, Codable, @unchecked Sendable {
    let id = UUID()
    let label: String
    let bbox: CGRect
    let order: Int
    let score: Float
    let text: String
    let recognized: Bool
    /// recognized=false 时的人话原因（由共享核心给出，端上不自己编）。
    let error: String
    /// 区域类型由共享核心的 RegionType 决定（text / heading / caption / table / image …），
    /// 端上不重复维护标签表。
    let regionType: String

    enum CodingKeys: String, CodingKey {
        case label, bbox, order, score, text, recognized, error, regionType
    }

    var isImageLike: Bool { regionType == "image" }

    var isTextLike: Bool {
        switch regionType {
        case "text", "heading", "subheading", "caption", "footnote", "page_number", "header", "footer":
            return true
        default:
            return false
        }
    }
}

struct PageOutput: Identifiable, @unchecked Sendable {
    let id = UUID()
    /// 展示底图：**几何归一化之后**的页面，与 blocks 的 bbox 同一坐标系。
    let image: UIImage
    /// 用户交给 App 的原图（「查看原图」用，不带任何叠加层）。
    ///
    /// 惰性加载：详情页打开时不额外解一张全尺寸图（48MP 约 190 MB），
    /// 只有真的切到「查看原图」才读盘。
    let loadOriginal: () -> UIImage?
    let markdown: String
    let blocks: [RecognizedBlock]
    let seconds: TimeInterval
    /// 几何归一化摘要（方向 / 倾角 / 透视），由共享核心给出，端上不自己编。
    let geometryNote: String
}
