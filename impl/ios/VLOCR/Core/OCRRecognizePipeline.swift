//
//  OCRRecognizePipeline.swift
//  传统 OCR 线（PP-StructureV3）的 Swift 侧执行面与常驻宿主。
//
//  与 VL 线的关系：
//    · 两条线都属于「阶段二」（版面与文字识别），各占一个槽位（`.recognize` / `.ocrRecognize`），
//      但**互斥驻留**：按预设加载只有一条会进入识别阶段，内存里只留一条；
//    · 用户侧的「识别方案」决定识别队列这次用哪一条，装载前先卸掉另一条；
//    · 返回的结果与 VL 线同构（`EnginePageJSON` 一份解析器）。
//

import Foundation
import UIKit

private struct OCREngineResult {
    let json: String
    let displayImage: UIImage?
}

/// 传统 OCR 线的执行面：逐页调用共享核心的 `vlcore_ocr_run`。
final class OCRRecognizePipeline: RecognizeRunning, @unchecked Sendable {

    private let engine: VLOCROcrEngine
    private let queue = DispatchQueue(label: "ai.ocrframe.ocr.pipeline", qos: .userInitiated)

    init(engine: VLOCROcrEngine) {
        self.engine = engine
    }

    func recognize(image: UIImage,
                   progress: ((Int, Int) -> Void)? = nil) async throws -> PageOutput {
        guard let cgImage = ImageTools.normalizedCGImage(from: image) else {
            throw VLError("图片无法解码，请重新拍摄或选择。")
        }

        let result: OCREngineResult = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<OCREngineResult, Error>) in
            queue.async {
                var display: UIImage?
                do {
                    let json = try self.engine.runJSON(cgImage,
                                                       progress: { done, total in
                                                           progress?(done, total)
                                                       },
                                                       displayImageOut: &display)
                    continuation.resume(returning: OCREngineResult(json: json, displayImage: display))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        // 传统线不做几何归一化：核心回传的就是解码后的整页，bbox 与它同坐标系。
        return try EnginePageJSON.pageOutput(from: result.json,
                                             displayImage: result.displayImage,
                                             fallback: image)
    }
}

/// 阶段二 · 传统 OCR 线的常驻宿主（第四个独立常驻槽位）。
///
/// 装载/卸载时机由 `ModelStageDirector` 决定：识别队列开始 → 装；
/// 切到扫描 / 翻译 / 另一条识别线 / 改模型或参数 → 卸。
/// 这里只负责「按当前配置把这一组装起来」，与 `EngineHost` 的分工完全对称。
@MainActor
final class OCRRecognizeHost: ObservableObject {

    /// 本宿主负责的槽位：阶段二 · 传统 OCR 线（与 VL 线的 `.recognize` 并列）。
    nonisolated let stage = ModelStage.ocrRecognize

    @Published private(set) var isLoading = false

    private var pipeline: OCRRecognizePipeline?
    /// 装载时用的签名；与当前配置对不上就是「已过期」，需要重装。
    private var loadedSignature = ""

    var isLoaded: Bool { pipeline != nil }

    /// 阶段二（传统 OCR 线）装载（幂等）：签名未变时直接复用已常驻的引擎。
    func load(store: ModelStore) async throws -> OCRRecognizePipeline {
        var attempt = 0
        while true {
            let current = signature(for: store)
            if let pipeline, current == loadedSignature {
                return pipeline
            }
            // 配置变了：先卸旧的再装新的，避免两套权重同时在内存里。
            if pipeline != nil { await release() }

            guard let detURL = store.ocrDetURL else {
                throw VLError("请先在「设置 → 模型文件 → 传统 OCR 识别」里选择文本检测模型。")
            }
            guard let recURL = store.ocrRecURL else {
                throw VLError("请先在「设置 → 模型文件 → 传统 OCR 识别」里选择文本识别模型。")
            }
            guard let dictURL = store.ocrRecDictURL else {
                throw VLError("文本识别需要配套的字符表（ppocr_keys_v1.txt / ppocrv5_dict.txt），请在模型文件里选择。")
            }
            guard VLOCROcrEngine.ocrEngineAvailable() else {
                throw VLError("当前构建未链接 onnxruntime.xcframework，传统 OCR 不可用。请先运行 scripts/bootstrap.sh。")
            }

            // 装载前体检：坏文件（半截 / 0 字节 / 格式不对）在这里就说清楚，
            // 不让 ORT 丢一句没头没尾的「Protobuf parsing failed」。
            let checked: [(String, URL?)] = [
                ("文本检测", detURL),
                ("文本识别", recURL),
                ("识别字符表", dictURL),
                ("版面区域检测", store.ocrPreset.useLayoutDetection ? store.ocrLayoutURL : nil),
                ("印章文本检测", store.ocrPreset.useSealRecognition ? store.ocrSealURL : nil),
            ]
            for (title, url) in checked {
                guard let url, let problem = ONNXModelFiles.validate(url) else { continue }
                throw VLError("\(title)模型不可用：\(problem)")
            }

            let preset = store.ocrPreset
            let layoutPath = preset.useLayoutDetection ? store.ocrLayoutURL?.path : nil
            if preset.useLayoutDetection, layoutPath == nil {
                VLOCRLogging.note("传统 OCR：版面区域检测已开启但未选择模型，本次按整页文本行处理。", level: .warn)
            }
            let sealPath = preset.useSealRecognition ? store.ocrSealURL?.path : nil
            if preset.useSealRecognition, sealPath == nil {
                VLOCRLogging.note("传统 OCR：印章文本检测已开启但未选择模型，本次跳过印章。", level: .warn)
            }
            // 三个子产线的解码器尚未实装：开关打开时明确说明，不让用户以为「开了却没效果」。
            if preset.useTableRecognition {
                VLOCRLogging.note("传统 OCR：表格结构识别子产线尚未实装，本次按文本行输出。", level: .warn)
            }
            if preset.useFormulaRecognition {
                VLOCRLogging.note("传统 OCR：公式识别子产线尚未实装，本次按文本行输出。", level: .warn)
            }
            if preset.useChartRecognition {
                VLOCRLogging.note("传统 OCR：图表解析子产线尚未实装，本次不输出图表内容。", level: .warn)
            }

            isLoading = true
            defer { isLoading = false }

            let engine = try await Task.detached(priority: .userInitiated) { () -> VLOCROcrEngine in
                let options = VLOCROcrOptions()
                options.useLayoutDetection = preset.useLayoutDetection
                options.layoutThreshold = Float(preset.layoutThreshold)
                options.layoutMergeMode = Int(preset.layoutMergeMode.code)
                options.layoutUnclipRatio = Float(preset.layoutUnclipRatio)
                options.layoutNMS = preset.layoutNMS
                options.detLimitSideLen = preset.detLimitSideLen
                options.detLimitType = Int(preset.detLimitType.code)
                options.detThresh = Float(preset.detThresh)
                options.detBoxThresh = Float(preset.detBoxThresh)
                options.detUnclipRatio = Float(preset.detUnclipRatio)
                options.detUseDilation = preset.detUseDilation
                options.recBatchSize = preset.recBatchSize
                options.recScoreThresh = Float(preset.recScoreThresh)
                options.useTableRecognition = preset.useTableRecognition
                options.useFormulaRecognition = preset.useFormulaRecognition
                options.useSealRecognition = preset.useSealRecognition
                options.useChartRecognition = preset.useChartRecognition
                return try VLOCROcrEngine(layoutPath: layoutPath,
                                          detPath: detURL.path,
                                          recPath: recURL.path,
                                          recDictPath: dictURL.path,
                                          sealPath: sealPath,
                                          options: options)
            }.value

            if signature(for: store) != current {
                await Task.detached(priority: .utility) { _ = engine }.value
                attempt += 1
                if attempt >= 2 { throw VLError("模型配置在加载过程中发生变化，请重试。") }
                continue
            }

            VLOCRLogging.note("平台：传统 OCR 线就绪（\(preset.summary)）")
            let created = OCRRecognizePipeline(engine: engine)
            pipeline = created
            loadedSignature = current
            return created
        }
    }

    /// 释放阶段二（传统 OCR 线）：把引擎交给后台线程析构（三个 ONNX 会话释放不便宜）。
    func release() async {
        guard let dropped = pipeline else { return }
        pipeline = nil
        loadedSignature = ""
        VLOCRLogging.note("模型：\(stage.title) · 卸载（传统 OCR：版面 / 检测 / 识别）")
        await Task.detached(priority: .utility) { _ = dropped }.value
    }

    /// 已常驻的引擎是否仍对应当前配置。
    func isUpToDate(store: ModelStore) -> Bool {
        guard pipeline != nil else { return true }
        return loadedSignature == signature(for: store)
    }

    /// 这次要加载什么：所有 OCR 线模型的文件指纹 + 预设参数。
    ///
    /// **不含识别方案**：方案切换属于「该不该驻留」，由 `ModelStageDirector.isFresh` 判定；
    /// 签名只描述「这套模型与参数有没有变」，两件事分开才好定位问题。
    func signature(for store: ModelStore) -> String {
        let encoded = (try? JSONEncoder().encode(store.ocrPreset))
            .map { String(decoding: $0, as: UTF8.self) } ?? ""
        return [
            ModelFileSignature.of(path: store.ocrLayoutURL?.path),
            ModelFileSignature.of(path: store.ocrDetURL?.path),
            ModelFileSignature.of(path: store.ocrRecURL?.path),
            ModelFileSignature.of(path: store.ocrRecDictURL?.path),
            ModelFileSignature.of(path: store.ocrSealURL?.path),
            ModelFileSignature.of(path: store.ocrTableURL?.path),
            ModelFileSignature.of(path: store.ocrFormulaURL?.path),
            ModelFileSignature.of(path: store.ocrChartURL?.path),
            encoded,
        ].joined(separator: "|")
    }
}
