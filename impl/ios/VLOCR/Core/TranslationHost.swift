//
//  TranslationHost.swift
//  阶段三（翻译）的常驻宿主：Hy-MT 系列 GGUF 只创建一次。
//
//  与 `EngineHost`（阶段二）对称，只负责「按当前配置把阶段三装起来」：
//    load(store:)    幂等，签名未变直接复用；
//    release()       把引擎交给后台线程析构（1.8B 权重释放不便宜）。
//  与其它阶段的互斥、失效由 `ModelStageDirector` 调度，业务代码走 `stages.translator()`。
//

import Combine
import Foundation

/// 翻译执行面：把阻塞的 C 调用放到专用串行队列上，并带回计量。
///
/// 单独成类（而不是塞进 `TranslationHost`）是因为识别队列要在 `Task.detached` 里用它，
/// 需要它是 `Sendable` 且不依赖主线程。
final class TranslationRunner: @unchecked Sendable {

    struct Metrics: Sendable {
        let promptTokens: Int
        let promptSeconds: Double
        let generatedTokens: Int
        let seconds: Double
    }

    let model: String

    private let engine: VLOCRTranslateEngine
    private let queue = DispatchQueue(label: "ai.ocrframe.translate", qos: .userInitiated)

    init(engine: VLOCRTranslateEngine, model: String) {
        self.engine = engine
        self.model = model
    }

    /// 翻译一段文本。`maxTokens` 按原文长度估算，避免短句也要等满上限。
    func translate(_ segment: String, to language: TranslationLanguage) async throws -> (String, Metrics) {
        let budget = Self.maxTokens(for: segment)
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                var metrics = Metrics(promptTokens: 0, promptSeconds: 0, generatedTokens: 0, seconds: 0)
                do {
                    let text = try self.engine.translate(segment,
                                                         target: language.englishName,
                                                         maxTokens: budget) { prompt, promptSeconds, generated, seconds in
                        metrics = Metrics(promptTokens: prompt,
                                          promptSeconds: promptSeconds,
                                          generatedTokens: generated,
                                          seconds: seconds)
                    }
                    continuation.resume(returning: (text, metrics))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func maxTokens(for segment: String) -> Int {
        let estimated = Int(Double(segment.count) * 2.4) + 48
        return min(1024, max(128, estimated))
    }
}

@MainActor
final class TranslationHost: ObservableObject {

    /// 本宿主负责的阶段：阶段三。
    let stage = ModelStage.translate

    @Published private(set) var isLoading = false

    private var runner: TranslationRunner?
    /// 装载时用的签名；与当前配置对不上就是「已过期」，需要重装。
    private var loadedSignature = ""

    var isStageThreeLoaded: Bool { runner != nil }

    /// 阶段三装载（幂等）：签名（模型文件）未变时直接复用已常驻的引擎。
    func load(store: ModelStore) async throws -> TranslationRunner {
        let current = signature(for: store)
        if let runner, current == loadedSignature {
            return runner
        }
        // 换了翻译模型：先卸旧的再装新的，避免两套权重同时在内存里。
        if runner != nil { await release() }

        guard let url = store.translationURL else {
            throw VLError("请先在「设置 → 模型文件」里选择翻译模型。")
        }
        guard VLOCRTranslateEngine.translateEngineAvailable() else {
            throw VLError("当前构建未链接 llama.xcframework，翻译不可用。请先运行 scripts/bootstrap.sh。")
        }

        isLoading = true
        defer { isLoading = false }

        let threads = Self.inferenceThreads
        let path = url.path
        let engine = try await Task.detached(priority: .userInitiated) {
            try VLOCRTranslateEngine(modelPath: path, contextSize: 4096, threads: threads)
        }.value

        let created = TranslationRunner(engine: engine, model: url.lastPathComponent)
        runner = created
        loadedSignature = current
        VLOCRLogging.note("模型：\(stage.title) · 就绪（\(url.lastPathComponent)，\(threads) 线程）")
        return created
    }

    /// 释放阶段三：引擎交给后台线程析构（1.8B 权重释放不便宜）。
    func release() async {
        guard let dropped = runner else { return }
        runner = nil
        loadedSignature = ""
        VLOCRLogging.note("模型：\(stage.title) · 卸载")
        await Task.detached(priority: .utility) { _ = dropped }.value
    }

    /// 已常驻的引擎是否仍对应当前配置（换了翻译模型就过期）。
    func isUpToDate(store: ModelStore) -> Bool {
        guard runner != nil else { return true }
        return loadedSignature == signature(for: store)
    }

    private func signature(for store: ModelStore) -> String {
        store.translationURL?.path ?? "-"
    }

    /// 端侧推理线程数：性能核数量留出余量，避免把系统动画挤掉。
    private static var inferenceThreads: Int {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        return max(2, min(6, cores - 2))
    }
}
