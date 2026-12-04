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
//  2. **幂等**：签名（文件指纹 + 影响推理的参数）没变就直接复用，重复调用不重新加载。
//  3. **自动失效**：`ModelStore` 任何变更都会比对驻留阶段的签名，对不上就释放，
//     下次用到时按新配置重装 —— 设置页不再需要 `invalidate()`。
//
//  串行假设：阶段切换由 `ProjectLibrary`（同一时刻只有一个队列在跑）与扫描流程串行发起，
//  本类不做并发合并；若将来要并发，给 `claim` 加一层串行队列即可。
//

import Combine
import Foundation
import UIKit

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
    /// 队列是否正在跑：跑着的时候配置变了只记账，等队列结束再释放
    /// （队列强持有引擎，提前释放既回收不了内存，又会让新旧两套权重并存）。
    private var queueBusy = false
    private var pendingRelease = false

    init(store: ModelStore) {
        self.store = store
        // 设置页的任何改动都会走到这里：驻留阶段的签名对不上就放开，
        // 调用方不需要（也没有地方）再写 `invalidate()`。
        store.objectWillChange
            .sink { [weak self] _ in
                // objectWillChange 先于赋值发出，下一拍再比对签名。
                Task { @MainActor [weak self] in await self?.releaseIfStale() }
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in await self?.handleMemoryWarning() }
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
        await releaseAndClear(resident)
    }

    /// `ProjectLibrary` 在队列开始 / 结束时调用：跑着的时候不释放，结束后补上记账的释放。
    func setQueueBusy(_ busy: Bool) {
        queueBusy = busy
        guard !busy, pendingRelease else { return }
        pendingRelease = false
        Task { await releaseIfStale() }
    }

    // MARK: - 内部

    /// 占住某个阶段：先把上一个阶段卸掉，再交给调用方装载。
    private func claim(_ stage: ModelStage) async {
        guard resident != stage else { return }
        let previous = resident
        resident = stage
        pendingRelease = false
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

    /// 先真的释放、再清槽位：`await` 期间 `claim` 仍能看到旧阶段，
    /// 不会在旧权重还没释放完时就开始装载新阶段。
    private func releaseAndClear(_ stage: ModelStage) async {
        await release(stage)
        if resident == stage { resident = nil }
    }

    /// store 变更后：驻留阶段的签名对不上就释放。
    ///
    /// 阶段一按单元粒度处理（换了框图设置不该把已装好的方向/展平也扔掉）；
    /// 阶段二/三是整体签名，对不上就整个释放。
    private func releaseIfStale() async {
        guard let resident else { return }
        guard !isFresh(resident) else { return }
        if queueBusy {
            pendingRelease = true
            VLOCRLogging.note("模型：\(resident.title) 配置已变更，等当前任务结束后释放")
            return
        }
        VLOCRLogging.note("模型：\(resident.title) · 配置已变更，释放常驻引擎")
        await releaseAndClear(resident)
    }

    private func isFresh(_ stage: ModelStage) -> Bool {
        switch stage {
        case .scan:
            return scan.isUpToDate(paths: ScanModelPaths(store: store))
        case .recognize:
            return recognize.isUpToDate(store: store)
        case .translate:
            return translate.isUpToDate(store: store)
        }
    }

    /// 内存警告：队列在跑就什么都不动（释放了也回收不了，反而要重装）。
    private func handleMemoryWarning() async {
        guard !queueBusy, resident != nil else { return }
        VLOCRLogging.note("模型：收到内存警告，释放常驻阶段")
        await releaseAll()
    }
}
