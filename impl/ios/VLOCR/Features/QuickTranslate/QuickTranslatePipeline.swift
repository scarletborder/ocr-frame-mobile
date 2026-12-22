//
//  QuickTranslatePipeline.swift
//  屏幕翻译管线：复用现有阶段二（版面 + OCR）与阶段三（翻译）。
//
//  模型阶段遵守 ModelStageDirector 的互斥约束：
//    stages.pipeline() → 识别截图 → stages.translator()（顺带卸掉阶段二）→ 逐块翻译。
//  若项目识别/翻译队列正在跑，先暂停当前任务，避免两套权重同时驻留。
//

import CoreGraphics
import Foundation
import UIKit

@MainActor
enum QuickTranslatePipeline {

    static func run(image: UIImage,
                    target: TranslationLanguage,
                    stages: ModelStageDirector,
                    library: ProjectLibrary,
                    progress: @escaping (String) -> Void) async throws -> QuickTranslateOutput {
        if library.activeTask != nil {
            progress("正在暂停当前任务…")
            await library.pauseActiveTask()
        }
        stages.setQueueBusy(true)
        defer { stages.setQueueBusy(false) }

        // 1. 阶段二：版面 + OCR。
        progress("正在加载识别模型…")
        let pipeline = try await stages.pipeline()
        progress("正在识别画面文字…")
        let page = try await pipeline.recognize(image: image, progress: { done, total in
            guard total > 0 else { return }
            Task { @MainActor in
                progress("正在识别 \(done)/\(total)…")
            }
        })

        let sourceSize = image.size
        let recognizedSize = page.image.size
        let scaleX = recognizedSize.width > 0 ? sourceSize.width / recognizedSize.width : 1
        let scaleY = recognizedSize.height > 0 ? sourceSize.height / recognizedSize.height : 1
        if abs(scaleX - 1) > 0.001 || abs(scaleY - 1) > 0.001 {
            VLOCRLogging.note(String(format: "屏幕翻译：识别底图 %.0fx%.0f 与截图 %.0fx%.0f 不同，按比例映射块框。",
                                     recognizedSize.width, recognizedSize.height,
                                     sourceSize.width, sourceSize.height), level: .warn)
        }

        let blocks = page.blocks.filter { block in
            guard block.isTextLike, block.recognized else { return false }
            return !block.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !blocks.isEmpty else {
            return QuickTranslateOutput(items: [], ocrSeconds: page.seconds, translateSeconds: 0)
        }

        // 2. 阶段三：翻译（会释放阶段二，遵守互斥驻留）。
        progress("正在加载翻译模型…")
        let runner = try await stages.translator()
        var items: [QuickOverlayItem] = []
        let translateStarted = Date()
        let direction: QuickTextDirection = target.isRightToLeft ? .rtl : .ltr
        let pageWidth = max(sourceSize.width, 1)

        for (index, block) in blocks.enumerated() {
            progress("正在翻译 \(index + 1)/\(blocks.count)…")
            let original = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
            do {
                let (translated, _) = try await runner.translate(original, to: target)
                let text = translated.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let mapped = CGRect(x: block.bbox.minX * scaleX,
                                    y: block.bbox.minY * scaleY,
                                    width: block.bbox.width * scaleX,
                                    height: block.bbox.height * scaleY)
                let clipped = mapped.intersection(CGRect(origin: .zero, size: sourceSize))
                guard clipped.width >= 4, clipped.height >= 4 else { continue }
                let alignment = inferAlignment(bbox: clipped, pageWidth: pageWidth, direction: direction)
                items.append(QuickOverlayItem(bbox: clipped,
                                              originalText: original,
                                              translatedText: text,
                                              direction: direction,
                                              alignment: alignment))
            } catch {
                // 单块失败保留原文，不阻断整屏。
                VLOCRLogging.note("屏幕翻译：第 \(index + 1) 块翻译失败，保留原文 —— \(error.localizedDescription)",
                                  level: .warn)
            }
        }
        let translateSeconds = Date().timeIntervalSince(translateStarted)
        return QuickTranslateOutput(items: items,
                                    ocrSeconds: page.seconds,
                                    translateSeconds: translateSeconds)
    }

    /// 根据块在页面里的横向位置推断视觉对齐，再按译文方向映射为语义 start / end。
    private static func inferAlignment(bbox: CGRect,
                                       pageWidth: CGFloat,
                                       direction: QuickTextDirection) -> QuickTextAlignment {
        guard pageWidth > 0 else { return .start }
        let relative = bbox.midX / pageWidth
        if relative >= 0.38, relative <= 0.62 {
            return .center
        }
        let onLeft = relative < 0.38
        switch direction {
        case .rtl:
            return onLeft ? .end : .start
        case .ltr:
            return onLeft ? .start : .end
        }
    }
}
