//
//  BackgroundQueue.swift
//  BGProcessingTask：切到后台后继续把排队的识别 / 翻译跑完。
//
//  约束与取舍：
//  · 只申请「处理」类后台任务（`UIBackgroundModes = processing` +
//    `BGTaskSchedulerPermittedIdentifiers`），不申请 background fetch；
//  · 系统给的是一段不确定长度的后台时间，到点会调 `expirationHandler`：
//    这里让队列**做完手头这一页**就停，剩余排队意图留在磁盘上，下次再续；
//  · 需要 `BGTaskScheduler.shared.register` 在 App 启动阶段完成，所以由 `VLOCRApp.init` 调用。
//
//  耗电 / 发热：连续后台跑大模型会明显发热，属于「用户主动排了队」的预期行为，
//  但真机上要观察是否触发系统降频或提前回收（`setTaskCompleted(success: false)` 会被降权）。
//

import BackgroundTasks
import Foundation

@MainActor
final class BackgroundQueue: ObservableObject {

    static let identifier = "ai.ocrframe.vlocr.queue"

    private let library: ProjectLibrary
    private let stages: ModelStageDirector
    private let store: ModelStore

    init(library: ProjectLibrary, stages: ModelStageDirector, store: ModelStore) {
        self.library = library
        self.stages = stages
        self.store = store
    }

    /// 必须在 App 启动阶段注册（`application(_:didFinishLaunching:)` 之前）。
    func register() {
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.identifier,
                                                         using: nil) { [weak self] task in
            guard let processing = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor [weak self] in
                await self?.handle(processing)
            }
        }
        if !registered {
            VLOCRLogging.note("后台队列：注册失败（Info.plist 缺少 BGTaskSchedulerPermittedIdentifiers？）",
                              level: .warn)
        }
    }

    /// 还有排队任务时申请一次后台机会；进入后台、队列被打断时调用。
    func scheduleIfNeeded() {
        guard library.hasPendingWork else { return }
        let request = BGProcessingTaskRequest(identifier: Self.identifier)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: 30)
        do {
            try BGTaskScheduler.shared.submit(request)
            VLOCRLogging.note("后台队列：已申请后台处理机会")
        } catch {
            VLOCRLogging.note("后台队列：提交失败，\(error.localizedDescription)", level: .warn)
        }
    }

    private func handle(_ task: BGProcessingTask) async {
        VLOCRLogging.note("后台队列：开始处理排队任务")
        let completion = CompletionGuard()
        task.expirationHandler = { [weak self] in
            // 到点：做完手头这一页就停，剩余意图留在磁盘上等下次。
            Task { @MainActor [weak self] in
                VLOCRLogging.note("后台队列：后台时间用尽，让位")
                await self?.library.pauseActiveTask()
                if completion.claim() { task.setTaskCompleted(success: false) }
            }
        }

        let drained = await library.drain(stages: stages,
                                          language: store.translationTargetLanguage)
        guard completion.claim() else { return }
        task.setTaskCompleted(success: drained)
        VLOCRLogging.note("后台队列：处理结束，\(drained ? "队列已排空" : "仍有排队任务")")
        if !drained { scheduleIfNeeded() }
    }

    /// `setTaskCompleted` 只能调一次：过期回调与正常结束可能同时到。
    private final class CompletionGuard: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false

        func claim() -> Bool {
            lock.withLock {
                if done { return false }
                done = true
                return true
            }
        }
    }
}
