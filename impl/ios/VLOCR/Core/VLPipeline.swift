//
//  VLPipeline.swift
//  VL 线的 Swift 侧执行面（阶段二 · VL 识别预设）：
//    1. UIImage → CGImage（方向归一化）；
//    2. 在串行队列上调用引擎（阻塞式）；
//    3. 把引擎返回的 JSON 解码成展示用模型（与 OCR 线共用 `EnginePageJSON`）。
//
//  三阶段编排（几何 → 版面 → 逐块 VLM → Markdown）全部在 impl/shard（C++）里。
//  几何归一化会改变页面尺寸，因此核心会把「实际用于识别的页面」一起回传，
//  这里用它当展示底图。
//

import CoreGraphics
import Foundation
import UIKit

private struct VLEngineResult {
    let json: String
    let displayImage: UIImage?
}

final class VLPipeline: RecognizeRunning, @unchecked Sendable {

    private let engine: VLOCREngine
    private let queue = DispatchQueue(label: "ai.ocrframe.vl.pipeline", qos: .userInitiated)

    init(engine: VLOCREngine) {
        self.engine = engine
    }

    func recognize(image: UIImage,
                   progress: ((Int, Int) -> Void)? = nil) async throws -> PageOutput {
        guard let cgImage = ImageTools.normalizedCGImage(from: image) else {
            throw VLError("图片无法解码，请重新拍摄或选择。")
        }

        let result: VLEngineResult = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<VLEngineResult, Error>) in
            queue.async {
                var display: UIImage?
                do {
                    let text = try self.engine.runJSON(cgImage,
                                                       progress: { done, total in
                                                           progress?(done, total)
                                                       },
                                                       displayImageOut: &display)
                    continuation.resume(returning: VLEngineResult(json: text, displayImage: display))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        // 展示底图必须是「核心实际识别的那张」：归一化会改变尺寸，用原图叠加会整体错位。
        return try EnginePageJSON.pageOutput(from: result.json,
                                             displayImage: result.displayImage,
                                             fallback: image)
    }
}
