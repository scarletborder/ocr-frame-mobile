//
//  ModelStageDirector.swift
//  阶段模型的**唯一生命周期入口**。
//
//  调用方只表达「现在要用哪个阶段」，不再自己排卸载顺序、也不再手动通知失效：
//
//  ```swift
//  let paths = await stages.beginScanning()    // 阶段一（顺带卸掉识别 / 翻译）
//  let pipeline = try await stages.pipeline()  // 当前识别方案那条线（VL 或传统 OCR）
//  let runner = try await stages.translator()  // 阶段三（顺带卸掉阶段一 / 两条识别线）
//  ```
//
//  四条不变量由本类保证，而不是靠调用方记得：
//  1. **互斥驻留**：共有四个常驻槽位 —— 阶段一、阶段二 VL 线、阶段二传统 OCR 线、阶段三，
//     **两两互斥**，同一时刻只有一套权重在内存里（峰值取最大值而不是相加，8 GB 机型的硬约束）。
//     两条识别线虽然各占一个槽位（便于独立配置、独立失效），但按预设加载只有一条会真正
//     进入识别阶段，所以内存里也只保留一条。
//  2. **幂等**：签名（文件指纹 + 影响推理的参数）没变就直接复用，重复调用不重新加载。
//  3. **自动失效**：`ModelStore` 任何变更都会比对每个驻留槽位的签名，对不上就释放，
//     下次用到时按新配置重装 —— 设置页不再需要 `invalidate()`。
//  4. **内存兜底**：收到内存警告且队列空闲时，四个槽位一起释放。
//
//  串行假设：阶段切换由 `ProjectLibrary`（同一时刻只有一个队列在跑）与扫描流程串行发起，
//  本类不做并发合并；若将来要并发，给 `claim` 加一层串行队列即可。
//

import Combine
import Foundation
import UIKit

@MainActor
final class ModelStageDirector: ObservableObject {

    /// 当前驻留的槽位（互斥，最多 1 个）。
    @Published private(set) var residentStages: Set<ModelStage> = []

    /// 阶段一（框图 / 方向 / 展平 / 增强）。阶段内部的单元加载仍走它自己：
    /// 那是「同一阶段里先装哪个」的问题，不属于阶段切换。
    let scan = ScanModelHost()
    /// 阶段二 · VL 线（版面 + 视觉语言模型）。
    let recognize = EngineHost()
    /// 阶段二 · 传统 OCR 线（版面区域检测 + 文本检测 + 文本识别）。
    /// 与 `recognize` **各占一个槽位**（独立配置、独立失效），但两者互斥驻留：
    /// 按预设加载只有一条会进入识别阶段，内存里也只保留一条。
    let ocrRecognize = OCRRecognizeHost()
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
        // 设置页的任何改动都会走到这里：驻留槽位的签名对不上就放开，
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

    /// App 启动预热：只在没有任何槽位驻留时热阶段一，已有队列任务交给队列自己 claim。
    func warmUpOnLaunch() async {
        guard residentStages.isEmpty else { return }
        await claim(.scan)
        await scan.warmUpForLaunch(store: store)
    }

    /// 当前识别方案那条线就绪（顺带卸掉阶段一 / 阶段三 / **另一条识别线**）。
    ///
    /// 两条识别线按预设加载是互斥的：只有被选中的那条会进入识别阶段，
    /// 所以装载前先把另一条卸掉，内存里永远只留一条。
    func pipeline() async throws -> RecognizeRunning {
        switch store.recognizeScheme {
        case .ocr:
            await claim(.ocrRecognize)
            do {
                return try await ocrRecognize.load(store: store)
            } catch {
                residentStages.remove(.ocrRecognize)
                throw error
            }
        case .vl, .dotsOCR, .nuqta, .suryaOCR:
            // 四种 VL 方案共用同一个常驻槽位：引擎内部按方案切换对话包装 / 提示词 / 解析器。
            await claim(.recognize)
            do {
                return try await recognize.load(store: store)
            } catch {
                // 没装起来就别占着槽位，下次还会按新配置重试。
                residentStages.remove(.recognize)
                throw error
            }
        }
    }

    /// 阶段三就绪：先卸掉与它互斥的槽位，再返回常驻的翻译执行面。
    func translator() async throws -> TranslationRunner {
        await claim(.translate)
        do {
            return try await translate.load(store: store)
        } catch {
            residentStages.remove(.translate)
            throw error
        }
    }

    /// 释放全部阶段（内存警告 / 退出 / 用户手动清空）。
    func releaseAll() async {
        for stage in residentStages {
            await releaseAndClear(stage)
        }
    }

    /// `ProjectLibrary` 在队列开始 / 结束时调用：跑着的时候不释放，结束后补上记账的释放。
    func setQueueBusy(_ busy: Bool) {
        queueBusy = busy
        guard !busy, pendingRelease else { return }
        pendingRelease = false
        Task { await releaseIfStale() }
    }

    // MARK: - 内部

    /// 占住某个槽位：先把其它槽位全卸掉，再交给调用方装载。
    ///
    /// 四个槽位两两互斥 —— 包括阶段二的两条识别线：它们在设置里各占一个槽位
    /// 只是为了让「VL 的模型 / 参数」与「传统 OCR 的模型 / 参数」互不干扰，
    /// 按预设加载只有一条会进入识别阶段，内存里不能同时留两套。
    private func claim(_ stage: ModelStage) async {
        pendingRelease = false
        let drop = residentStages.subtracting([stage])
        if !drop.isEmpty {
            let names = drop.map(\.title).sorted().joined(separator: "、")
            VLOCRLogging.note("模型：\(names) → \(stage.title)")
        }
        for stale in drop {
            await releaseAndClear(stale)
        }
        residentStages.insert(stage)
    }

    /// 只释放该槽位自己的引擎（不会牵连另一条识别线）。
    private func release(_ stage: ModelStage) async {
        switch stage {
        case .scan:
            await scan.release()
        case .recognize:
            await recognize.release()
        case .ocrRecognize:
            await ocrRecognize.release()
        case .translate:
            await translate.release()
        }
    }

    /// 先真的释放、再清槽位：`await` 期间 `claim` 仍能看到旧槽位，
    /// 不会在旧权重还没释放完时就开始装载新阶段。
    private func releaseAndClear(_ stage: ModelStage) async {
        await release(stage)
        residentStages.remove(stage)
    }

    /// store 变更后：比对驻留槽位的签名，对不上就释放（互斥，最多只有一个槽位在驻留）。
    ///
    /// 阶段一按单元粒度处理（换了框图设置不该把已装好的方向/展平也扔掉）；
    /// 阶段二/三是整体签名，对不上就整个释放。
    /// 识别方案一变，原来那条识别线会立刻被判为过期 —— 只有被选中的那条该占内存。
    private func releaseIfStale() async {
        let stale = residentStages.filter { !isFresh($0) }
        guard !stale.isEmpty else { return }
        if queueBusy {
            pendingRelease = true
            let names = stale.map(\.title).sorted().joined(separator: "、")
            VLOCRLogging.note("模型：\(names) 配置已变更，等当前任务结束后释放")
            return
        }
        for stage in stale {
            VLOCRLogging.note("模型：\(stage.title) · 配置已变更，释放常驻引擎")
            await releaseAndClear(stage)
        }
    }

    private func isFresh(_ stage: ModelStage) -> Bool {
        switch stage {
        case .scan:
            return scan.isUpToDate(paths: ScanModelPaths(store: store))
        case .recognize:
            // 只有「当前方案是某条 VL 方案」时这条线才该常驻：切到传统 OCR 立刻释放。
            return store.recognizeScheme.isVLLine && recognize.isUpToDate(store: store)
        case .ocrRecognize:
            return store.recognizeScheme == .ocr && ocrRecognize.isUpToDate(store: store)
        case .translate:
            return translate.isUpToDate(store: store)
        }
    }

    /// 内存警告：队列在跑就什么都不动（释放了也回收不了，反而要重装）。
    private func handleMemoryWarning() async {
        guard !queueBusy, !residentStages.isEmpty else { return }
        VLOCRLogging.note("模型：收到内存警告，释放全部常驻阶段")
        await releaseAll()
    }
}
