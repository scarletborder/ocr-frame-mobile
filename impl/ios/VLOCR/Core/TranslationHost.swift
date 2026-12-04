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

    /// 翻译一段文本。预算按「原文长度 × 目标语言系数」估算，C 侧再按剩余上下文夹紧；
    /// 超出预算时 C 侧直接报错（不返回半截译文），这里原样抛出。
    func translate(_ segment: String, to language: TranslationLanguage) async throws -> (String, Metrics) {
        // C 门面按 C 字符串收文本：内嵌 \0 会被静默截断，先剔掉。
        let text = segment.replacingOccurrences(of: "\0", with: "")
        let budget = Self.maxTokens(for: text, language: language)
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                var metrics = Metrics(promptTokens: 0, promptSeconds: 0, generatedTokens: 0, seconds: 0)
                do {
                    let translated = try self.engine.translate(text,
                                                               target: language.englishName,
                                                               maxTokens: budget) { prompt, promptSeconds, generated, seconds in
                        metrics = Metrics(promptTokens: prompt,
                                          promptSeconds: promptSeconds,
                                          generatedTokens: generated,
                                          seconds: seconds)
                    }
                    continuation.resume(returning: (translated, metrics))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// 译文预算：宁宽勿紧 —— 估少了会被 C 侧判「超出长度上限」而整块失败；
    /// 估多了只是允许生成更长，遇到 EOG 立刻停。
    private static func maxTokens(for segment: String, language: TranslationLanguage) -> Int {
        let estimated = Int(Double(segment.count) * language.outputTokenFactor) + 64
        return min(1536, max(128, estimated))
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

    /// 阶段三装载（幂等）：签名（模型文件指纹）未变时直接复用已常驻的引擎。
    ///
    /// 1.8B 权重装载要一两秒，期间用户可能换了模型；返回后重算签名，
    /// 对不上就丢弃刚装好的引擎重装，避免常驻旧权重。
    func load(store: ModelStore) async throws -> TranslationRunner {
        var attempt = 0
        while true {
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

            if signature(for: store) != current {
                await Task.detached(priority: .utility) { _ = engine }.value
                attempt += 1
                if attempt >= 2 { throw VLError("模型配置在加载过程中发生变化，请重试。") }
                continue
            }

            let created = TranslationRunner(engine: engine, model: url.lastPathComponent)
            runner = created
            loadedSignature = current
            VLOCRLogging.note("模型：\(stage.title) · 就绪（\(url.lastPathComponent)，\(threads) 线程）")
            return created
        }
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
        ModelFileSignature.of(path: store.translationURL?.path)
    }

    /// 端侧推理线程数：性能核数量留出余量，避免把系统动画挤掉。
    private static var inferenceThreads: Int {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        return max(2, min(6, cores - 2))
    }
}
