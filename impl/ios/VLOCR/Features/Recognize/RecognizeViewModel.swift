//
//  RecognizeViewModel.swift
//  一次选图 → 逐页识别 → 展示结果。不做保存、不做项目，符合本 demo 的范围。
//

import Foundation
import UIKit

@MainActor
final class RecognizeViewModel: ObservableObject {

    enum Status {
        /// 阶段二（版面 + OCR）模型正在装载：文案是「加载识别器中」，不是排队。
        case preparing
        /// 已就绪、等待轮到它识别。当前单图不会出现，留给将来多图批量识别。
        case pending
        case running(done: Int, total: Int)
        case done(PageOutput)
        case failed(String)
    }

    struct Item: Identifiable {
        let id = UUID()
        let image: UIImage
        let thumbnail: UIImage
        var status: Status = .pending
    }

    @Published private(set) var items: [Item] = []
    @Published private(set) var isRunning = false
    @Published var errorMessage: String?

    func recognize(_ images: [UIImage], store: ModelStore, host: EngineHost, scanModels: ScanModelHost) {
        guard !images.isEmpty else { return }
        items = images.map {
            Item(image: $0, thumbnail: ImageTools.thumbnail($0, maxDimension: 320), status: .preparing)
        }
        errorMessage = nil
        isRunning = true
        // 平台事件写进日志页：一页都没跑起来时，先看日志里「模型未就绪」还是「引擎创建失败」。
        VLOCRLogging.note("平台：收到 \(images.count) 张图片，开始逐页识别（运行方式 \(store.mode.title)）")
        Task { await run(store: store, host: host, scanModels: scanModels) }
    }

    func clear() {
        guard !isRunning else { return }
        items = []
        errorMessage = nil
    }

    private func run(store: ModelStore, host: EngineHost, scanModels: ScanModelHost) async {
        defer { isRunning = false }
        do {
            // 阶段一 → 阶段二的显式交接：先把拍摄三件套卸掉，再装版面 + OCR，
            // 保证两套模型不会同时驻留（8 GB 机型峰值内存取两者较大值，而不是相加）。
            await scanModels.unloadStageOne()
            let pipeline = try await host.loadStageTwo(for: store)
            // 阶段二已就绪：还没轮到的页从「加载识别器中」变成「排队中」（当前单图不会出现）。
            for index in items.indices {
                if case .preparing = items[index].status {
                    items[index].status = .pending
                }
            }
            for index in items.indices {
                items[index].status = .running(done: 0, total: 0)
                let image = items[index].image
                do {
                    // 版面分析是同步阻塞调用，整体挪到后台线程，主线程只更新进度。
                    let output = try await Task.detached(priority: .userInitiated) {
                        try await pipeline.recognize(image: image) { done, total in
                            Task { @MainActor in
                                guard index < self.items.count else { return }
                                self.items[index].status = .running(done: done, total: total)
                            }
                        }
                    }.value
                    items[index].status = .done(output)
                    VLOCRLogging.note("平台：第 \(index + 1)/\(items.count) 页完成，用时 \(String(format: "%.2f", output.seconds)) s")
                } catch {
                    items[index].status = .failed(error.localizedDescription)
                    VLOCRLogging.note("平台：第 \(index + 1)/\(items.count) 页失败 —— \(error.localizedDescription)",
                                      level: .error)
                }
            }
        } catch {
            errorMessage = error.localizedDescription
            VLOCRLogging.note("平台：识别未开始 —— \(error.localizedDescription)", level: .error)
            for index in items.indices {
                switch items[index].status {
                case .preparing, .pending:
                    items[index].status = .failed("未执行")
                case .running, .done, .failed:
                    break
                }
            }
        }
    }
}
