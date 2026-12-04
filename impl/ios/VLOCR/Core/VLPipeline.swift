//
//  VLPipeline.swift
//  三阶段编排全部在 impl/shard（C++），Swift 只负责：
//    1. UIImage → CGImage（方向归一化）；
//    2. 在串行队列上调用引擎（阻塞式）；
//    3. 把引擎返回的 JSON 解码成展示用模型。
//
//  几何归一化（方向 / 透视 / 倾角）也在共享核心里做：它会改变页面尺寸，
//  因此核心会把「实际用于识别的页面」一起回传，这里用它当展示底图。
//

import CoreGraphics
import Foundation
import UIKit

/// 共享核心返回的 JSON 结构（见 impl/shard/src/vlcore_c.cpp）。
private struct VLPageDTO: Decodable {

    struct Block: Decodable {
        let label: String
        let order: Int
        let score: Float
        let bbox: [Double]
        let text: String
        let recognized: Bool
        let error: String?
    }

    /// 几何归一化摘要；老版本核心不返回该字段时为 nil。
    struct Geometry: Decodable {
        let applied: Bool
        let orientation: Int
        let skew: Double
        let rectified: Bool
        let width: Int
        let height: Int
        let note: String
    }

    let markdown: String
    let blocks: [Block]
    let geometry: Geometry?
    let seconds: Double
}

private struct VLEngineResult {
    let json: String
    let displayImage: UIImage?
}

final class VLPipeline: @unchecked Sendable {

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

        guard let data = result.json.data(using: .utf8) else {
            throw VLError("识别结果编码异常。")
        }
        let page: VLPageDTO
        do {
            page = try JSONDecoder().decode(VLPageDTO.self, from: data)
        } catch {
            throw VLError("识别结果解析失败：\(error.localizedDescription)")
        }

        let blocks = page.blocks.map { block -> RecognizedBlock in
            let x1 = block.bbox.count > 0 ? block.bbox[0] : 0
            let y1 = block.bbox.count > 1 ? block.bbox[1] : 0
            let x2 = block.bbox.count > 2 ? block.bbox[2] : 0
            let y2 = block.bbox.count > 3 ? block.bbox[3] : 0
            return RecognizedBlock(label: block.label,
                                   bbox: CGRect(x: x1, y: y1, width: max(0, x2 - x1), height: max(0, y2 - y1)),
                                   order: block.order,
                                   score: block.score,
                                   text: block.text,
                                   recognized: block.recognized,
                                   error: block.error ?? "",
                                   regionType: VLOCREngine.regionType(forLabel: block.label))
        }

        // 展示底图必须是「核心实际识别的那张」：归一化会改变尺寸，用原图叠加会整体错位。
        let displayImage = result.displayImage ?? image
        return PageOutput(image: displayImage,
                          loadOriginal: { image },
                          markdown: page.markdown,
                          blocks: blocks,
                          seconds: page.seconds,
                          geometryNote: page.geometry?.note ?? "")
    }
}
