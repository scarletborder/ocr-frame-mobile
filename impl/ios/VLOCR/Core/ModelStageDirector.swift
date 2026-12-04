//
//  ModelStageDirector.swift
//  阶段模型的**唯一生命周期入口**。
//
//  调用方只表达「现在要用哪个阶段」，不再自己排卸载顺序、也不再手动通知失效：
//
//  ```swift
//  let paths = await stages.beginScanning()    // 阶段一（顺带卸掉阶段二/三）
//  let pipeline = try await stages.pipeline()  // 阶段二（顺带卸掉阶段一/三）
//  let runner = try await stages.translator()  // 阶段三（顺带卸掉阶段一/二）
//  ```
//
//  三条不变量由本类保证，而不是靠调用方记得：
//  1. **互斥驻留**：同一时刻只有一套阶段权重在内存里；切换时先释放旧的再装新的，
//     峰值内存取最大值而不是相加（8 GB 机型的硬约束）。
//  2. **幂等**：签名（模型文件 + 影响推理的参数）没变就直接复用，重复调用不重新加载。
//  3. **自动失效**：`ModelStore` 任何变更都会比对驻留阶段的签名，对不上就立刻释放，
//     下次用到时按新配置重装 —— 设置页不再需要 `invalidate()`。
//
//  串行假设：阶段切换由 `ProjectLibrary`（同一时刻只有一个队列在跑）与扫描流程串行发起，
//  本类不做并发合并；若将来要并发，给 `claim` 加一层串行队列即可。
//

import Combine
import Foundation

@MainActor
final class ModelStageDirector: ObservableObject {

    /// 当前驻留的阶段；nil 表示没有阶段模型在内存里。
    @Published private(set) var resident: ModelStage?

    /// 阶段一（框图 / 方向 / 展平 / 增强）。阶段内部的单元加载仍走它自己：
    /// 那是「同一阶段里先装哪个」的问题，不属于阶段切换。
    let scan = ScanModelHost()
    /// 阶段二（版面 + OCR）。
    let recognize = EngineHost()
    /// 阶段三（翻译）。
    let translate = TranslationHost()

    private let store: ModelStore
    private var cancellables: Set<AnyCancellable> = []

    init(store: ModelStore) {
        self.store = store
        // 设置页的任何改动都会走到这里：驻留阶段的签名对不上就立刻放开，
        // 调用方不需要（也没有地方）再写 `invalidate()`。
        store.objectWillChange
            .sink { [weak self] _ in
                // objectWillChange 先于赋值发出，下一拍再比对签名。
                Task { @MainActor [weak self] in await self?.releaseIfStale() }
            }
            .store(in: &cancellables)
    }

    // MARK: - 阶段切换

    /// 进入扫描流程：切到阶段一，返回本次流程的加载参数。
    ///
    /// 只做「切阶段 + 后台预热」，不等框图模型 —— 相机页自己按需
    /// `stages.scan.load([.frame], paths:)`，避免进相机前多等一次加载。
    @discardableResult
    func beginScanning() async -> ScanModelPaths {
        await claim(.scan)
        let paths = ScanModelPaths(store: store)
        scan.warmUp(paths: paths)
        return paths
    }

    /// App 启动预热：只在没有驻留阶段时热阶段一，已有队列任务交给队列自己 claim。
    func warmUpOnLaunch() async {
        guard resident == nil else { return }
        await claim(.scan)
        await scan.warmUpForLaunch(store: store)
    }

    /// 阶段二就绪：先卸掉其它阶段，再返回常驻的识别管线。
    func pipeline() async throws -> VLPipeline {
        await claim(.recognize)
        do {
            return try await recognize.load(store: store)
        } catch {
            // 没装起来就别占着槽位，下次还会按新配置重试。
            if resident == .recognize { resident = nil }
            throw error
        }
    }

    /// 阶段三就绪：先卸掉其它阶段，再返回常驻的翻译执行面。
    func translator() async throws -> TranslationRunner {
        await claim(.translate)
        do {
            return try await translate.load(store: store)
        } catch {
            if resident == .translate { resident = nil }
            throw error
        }
    }

    /// 释放全部阶段（内存警告 / 退出 / 用户手动清空）。
    func releaseAll() async {
        guard let resident else { return }
        self.resident = nil
        await release(resident)
    }

    // MARK: - 内部

    /// 占住某个阶段：先把上一个阶段卸掉，再交给调用方装载。
    private func claim(_ stage: ModelStage) async {
        guard resident != stage else { return }
        let previous = resident
        resident = stage
        if let previous {
            VLOCRLogging.note("模型：\(previous.title) → \(stage.title)")
            await release(previous)
        }
    }

    private func release(_ stage: ModelStage) async {
        switch stage {
        case .scan:
            await scan.release()
        case .recognize:
            await recognize.release()
        case .translate:
            await translate.release()
        }
    }

    /// store 变更后：驻留阶段的签名对不上就立刻放开。
    ///
    /// 阶段一按单元粒度处理（换了框图设置不该把已装好的方向/展平也扔掉）；
    /// 阶段二/三是整体签名，对不上就整个释放。
    private func releaseIfStale() async {
        guard let resident else { return }
        switch resident {
        case .scan:
            let paths = ScanModelPaths(store: store)
            guard !scan.isUpToDate(paths: paths) else { return }
            await scan.releaseStaleUnits(paths: paths)
            // 期间可能已经切到别的阶段，别把新阶段的槽位一起清掉。
            if self.resident == .scan, !scan.hasResidentEngines { self.resident = nil }
        case .recognize:
            guard !recognize.isUpToDate(store: store) else { return }
            self.resident = nil
            VLOCRLogging.note("模型：\(resident.title) · 配置已变更，释放常驻引擎")
            await recognize.release()
        case .translate:
            guard !translate.isUpToDate(store: store) else { return }
            self.resident = nil
            VLOCRLogging.note("模型：\(resident.title) · 配置已变更，释放常驻引擎")
            await translate.release()
        }
    }
}
