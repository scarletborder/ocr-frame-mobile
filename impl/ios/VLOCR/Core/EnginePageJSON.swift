//
//  EnginePageJSON.swift
//  两条识别线（VL / 传统 OCR）共用的结果 JSON 结构与解码。
//
//  共享核心保证两边**同构**：
//    {"markdown":"…","blocks":[{"label","order","score","bbox","text","recognized","error"}],
//     "geometry":{…},"seconds":1.23}
//  所以解析只写一份，VL 线与 OCR 线都走 `EnginePageJSON.pageOutput`。
//

import CoreGraphics
import Foundation
import UIKit

/// 共享核心返回的整页 JSON。
struct EnginePageDTO: Decodable {

    struct Block: Decodable {
        let label: String
        let order: Int
        let score: Float
        /// [x1, y1, x2, y2]，单位是**展示底图**的像素。
        let bbox: [Double]
        let text: String
        let recognized: Bool
        let error: String?
    }

    /// 几何归一化摘要；传统 OCR 线固定返回 applied=false（它不做几何变换）。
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

enum EnginePageJSON {

    /// JSON → 展示用 `PageOutput`。
    ///
    /// `displayImage` 是核心回传的「实际用于识别的页面」；没有回传时（未做几何变换）
    /// 就用调用方传入的原图 —— 两者尺寸一致，bbox 不会错位。
    static func pageOutput(from json: String,
                           displayImage: UIImage?,
                           fallback: UIImage) throws -> PageOutput {
        guard let data = json.data(using: .utf8) else {
            throw VLError("识别结果编码异常。")
        }
        let page: EnginePageDTO
        do {
            page = try JSONDecoder().decode(EnginePageDTO.self, from: data)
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

        return PageOutput(image: displayImage ?? fallback,
                          loadOriginal: { fallback },
                          markdown: page.markdown,
                          blocks: blocks,
                          seconds: page.seconds,
                          geometryNote: page.geometry?.note ?? "")
    }
}
