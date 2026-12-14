//
//  ModelStages.swift
//  常驻内存的「阶段」模型基础设施：阶段划分、阶段一的加载单元与线程安全引擎缓存。
//
//  阶段一（文本识别之前）：文档边缘检测、去除摩尔纹、方向分类、曲面展平、图像增强。
//  除去除摩尔纹是 Core ML（.mlpackage）外，其余都是 ONNX 小模型；加载耗时差一个量级
//  （框图约 1 s，增强 > 2 s）。因此阶段一内部再切成四个「加载单元」，
//  按流程里第一次真正用到它的时机排序加载：慢模型永远排在后面，不挡前面的流程。
//
//  识别分**两条并列的线**，各占一个常驻槽位（`ModelStage.recognize` / `ModelStage.ocrRecognize`）：
//    · VL 线：版面分析 + OCR VLM —— 见 `EngineHost`
//    · 传统 OCR 线：版面区域检测 + 文本检测 + 文本识别 —— 见 `OCRRecognizeHost`
//  两个槽位是为了让两套预设的模型 / 参数互不干扰；但按预设加载**只有一条**会进入识别阶段，
//  所以四个槽位两两互斥驻留，内存里永远只有一套权重。
//
//  阶段一（文本识别之前）：文档边缘检测、方向分类、曲面展平、图像增强。
//  阶段三（批量翻译）：Hy-MT 系列纯文本 GGUF —— 见 `TranslationHost`。
//
//  **阶段之间的互斥、装载顺序与失效全部由 `ModelStageDirector` 负责**：
//  业务代码只说「我要用阶段 X」，不写 `unload…` / `invalidate`。
//  本文件里的 `load` / `release` 是**阶段内部**的单元级操作（先装框图还是先装增强），
//  只应由 `ScanModelHost` 的使用者（扫描流程）与导演调用。
//

import Combine
import Foundation

// MARK: - 阶段

/// 常驻内存的阶段槽位。**四条槽位两两互斥**（同一时刻只驻留一套权重）；
/// 两条识别线分开只是为了「独立配置 / 独立失效」，不代表能同时驻留。
enum ModelStage: String, CaseIterable, Identifiable {
    /// 阶段一：文本识别之前（框图 / 方向分类 / 曲面展平 / 图像增强）。
    case scan
    /// 阶段二 · VL 线：版面分析 + 视觉语言模型。
    case recognize
    /// 阶段二 · 传统 OCR 线：版面区域检测 + 文本检测 + 文本识别（第四个独立常驻槽位）。
    case ocrRecognize
    /// 阶段三：批量翻译（Hy-MT 系列 GGUF，纯文本）。
    case translate

    var id: String { rawValue }

    /// 日志里区分两条识别线的名字。
    var title: String {
        switch self {
        case .scan: return "拍摄与图像处理"
        case .recognize: return "版面与文字识别（VL）"
        case .ocrRecognize: return "版面与文字识别（传统 OCR）"
        case .translate: return "翻译"
        }
    }

    /// **用户可见**的阶段号：两条识别线都属于「阶段2」，模型文件页按它分组。
    var displayStage: Int {
        switch self {
        case .scan: return 1
        case .recognize, .ocrRecognize: return 2
        case .translate: return 3
        }
    }

    /// **用户可见**的阶段标题（两条识别线共用「版面与文字识别」）。
    var displayTitle: String {
        switch self {
        case .scan: return "拍摄与图像处理"
        case .recognize, .ocrRecognize: return "版面与文字识别"
        case .translate: return "翻译"
        }
    }
}

/// 阶段一内部的加载单元：按「流程里第一次用到它的时机」切分，`allCases` 的顺序即加载顺序。
///
/// - `frame`：进相机前就要（文档边缘检测、静图四角检测）；
/// - `moire`：拿到照片、框图之后立刻要（去摩尔纹，Core ML）；
/// - `geometry`：选完图、裁完四角才要（方向分类 + 曲面展平）；
/// - `enhance`：进增强页才要，且加载 > 2 s，永远最后加载。
enum ScanModelUnit: String, CaseIterable, Identifiable {
    case frame
    case moire
    case geometry
    case enhance

    var id: String { rawValue }

    var title: String {
        switch self {
        case .frame: return "文档边缘检测"
        case .moire: return "去除摩尔纹"
        case .geometry: return "方向与展平"
        case .enhance: return "图像增强"
        }
    }
}

// MARK: - 文件指纹

/// 模型文件的指纹：路径 + 大小 + 修改时间。
///
/// 只用路径不够：`copyIntoModels` 按文件名覆盖同名文件、重新扫描时 `replaceItemAt` 替换同名文件，
/// 路径不变但权重已经换了 —— 常驻引擎会继续用旧权重，而且签名对不上就不会被判定为过期。
enum ModelFileSignature {
    static func of(path: String?) -> String {
        guard let path, !path.isEmpty else { return "-" }
        let values = try? URL(fileURLWithPath: path)
            .resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = values?.fileSize ?? -1
        let modified = values?.contentModificationDate?.timeIntervalSince1970 ?? -1
        return "\(path)|\(size)|\(Int(modified))"
    }
}

// MARK: - 加载参数

/// 阶段一各槽位的当前文件路径。`spec(for:)` 决定某个单元这次到底要加载什么。
struct ScanModelPaths {
    var frameMode: CaptureFrameMode
    /// 文档边缘检测的两条方案各有一个模型文件槽位，按 `frameMode` 二选一。
    var docaligner: String?
    var mlsd: String?
    /// 去摩尔纹的两份权重：Core ML（.mlpackage）与 ONNX（.onnx）。
    /// 具体用哪份由 `demoireScheme` 决定；开关关闭时整步跳过。
    var demoire: String?
    var demoireOnnx: String?
    var demoireScheme: MoireScheme
    var demoireEnabled: Bool
    var orientation: String?
    var uvdoc: String?
    /// 文本方向分类 / 曲面展平的开关；关掉时对应步骤整步跳过，模型也不常驻。
    var orientationEnabled: Bool
    var uvdocEnabled: Bool
    var docres: String?
    /// DocRes 分块、内存阈值、线程与 CoreML 开关。
    var docresTile: Int
    var docresHalo: Int
    var docresMemoryMB: Int
    var docresThreads: Int
    var docresUseCoreML: Bool

    init(frameMode: CaptureFrameMode,
         docaligner: String?,
         mlsd: String? = nil,
         demoire: String? = nil,
         demoireOnnx: String? = nil,
         demoireScheme: MoireScheme = .coreML,
         demoireEnabled: Bool = true,
         orientation: String?,
         uvdoc: String?,
         orientationEnabled: Bool = true,
         uvdocEnabled: Bool = true,
         docres: String?,
         docresTile: Int = 0,
         docresHalo: Int = 16,
         docresMemoryMB: Int = 0,
         docresThreads: Int = 6,
         docresUseCoreML: Bool = false) {
        self.frameMode = frameMode
        self.docaligner = docaligner
        self.mlsd = mlsd
        self.demoire = demoire
        self.demoireOnnx = demoireOnnx
        self.demoireScheme = demoireScheme
        self.demoireEnabled = demoireEnabled
        self.orientation = orientation
        self.uvdoc = uvdoc
        self.orientationEnabled = orientationEnabled
        self.uvdocEnabled = uvdocEnabled
        self.docres = docres
        self.docresTile = docresTile
        self.docresHalo = docresHalo
        self.docresMemoryMB = docresMemoryMB
        self.docresThreads = docresThreads
        self.docresUseCoreML = docresUseCoreML
    }

    @MainActor
    init(store: ModelStore) {
        self.init(frameMode: store.captureFrameMode,
                  docaligner: store.docalignerURL?.path,
                  mlsd: store.mlsdURL?.path,
                  demoire: store.demoireURL?.path,
                  demoireOnnx: store.demoireOnnxURL?.path,
                  demoireScheme: store.demoireScheme,
                  demoireEnabled: store.demoireEnabled,
                  orientation: store.orientationURL?.path,
                  uvdoc: store.uvdocURL?.path,
                  orientationEnabled: store.orientationEnabled,
                  uvdocEnabled: store.uvdocEnabled,
                  docres: store.docresURL?.path,
                  docresTile: store.docresTile.rawValue,
                  docresHalo: store.docresTile.halo,
                  docresMemoryMB: store.docresMemoryMB,
                  docresThreads: store.docresThreads,
                  docresUseCoreML: store.docresUseCoreML)
    }

    /// 单图「调整」的三个开关覆盖：只影响本次重跑，不写回全局设置。
    func withProcessingAdjustment(_ adjustment: ScanProcessingAdjustment) -> ScanModelPaths {
        var copy = self
        copy.demoireEnabled = adjustment.removeMoire
        copy.orientationEnabled = adjustment.textDirection
        copy.uvdocEnabled = adjustment.flattenCurve
        return copy
    }

    /// 文档边缘检测这次要用的模型路径（Vision / 无框图 时为 nil）。
    var frameModel: String? {
        switch frameMode {
        case .none, .vision: return nil
        case .docaligner: return docaligner
        case .mlsd: return mlsd
        }
    }

    /// 去摩尔纹这次要加载的模型；开关关闭 / 当前方案未选文件时为 nil（流程按「跳过」处理）。
    ///
    /// Core ML 与 ONNX 两种方案共用一份描述（`MoireModelSpec`），签名同时带
    /// 方案名与文件指纹 —— 换方案或换同名文件都必须重建。
    var moireSpec: MoireModelSpec? {
        guard demoireEnabled else { return nil }
        let path: String?
        switch demoireScheme {
        case .coreML: path = demoire
        case .onnx: path = demoireOnnx
        }
        guard let path, !path.isEmpty else { return nil }
        return MoireModelSpec(scheme: demoireScheme,
                              path: path,
                              signature: "demoire|" + demoireScheme.rawValue + "|" + ModelFileSignature.of(path: path))
    }

    /// 该单元本次要加载的引擎规格；返回 nil 表示这次流程用不到它（未配置 / 框图设置不需要）。
    ///
    /// 签名用**文件指纹**（路径 + 大小 + mtime），同名文件被替换时也能判过期；
    /// 方案名也进签名 —— 换方案必须重建引擎（同一个文件不可能既是 docaligner 又是 M-LSD）。
    func spec(for unit: ScanModelUnit) -> ScanEngineSpec? {
        switch unit {
        case .moire:
            // Core ML 单元不走 ONNX 引擎，见 `moireSpec`。
            return nil
        case .frame:
            // 只有「外置模型」方案才需要加载；Vision / 无框图 不加载。
            guard let model = frameModel else { return nil }
            return ScanEngineSpec(unit: unit,
                                  signature: frameMode.rawValue + "|" + ModelFileSignature.of(path: model),
                                  frameScheme: frameMode == .mlsd ? 1 : 0,
                                  frameModel: model,
                                  orientation: nil,
                                  uvdoc: nil,
                                  docres: nil)
        case .geometry:
            // 两个开关都关掉、或对应模型都没配时，这个单元这次用不到。
            guard (orientationEnabled && orientation != nil) || (uvdocEnabled && uvdoc != nil) else { return nil }
            // 开关进签名：改开关后导演会把旧引擎判过期，按单元重新装配。
            return ScanEngineSpec(unit: unit,
                                  signature: [ModelFileSignature.of(path: orientation),
                                              ModelFileSignature.of(path: uvdoc),
                                              orientationEnabled ? "ori" : "-",
                                              uvdocEnabled ? "uv" : "-"].joined(separator: "|"),
                                  frameScheme: 0,
                                  frameModel: nil,
                                  orientation: orientation,
                                  uvdoc: uvdoc,
                                  docres: nil)
        case .enhance:
            guard let docres else { return nil }
            return ScanEngineSpec(unit: unit,
                                  signature: [ModelFileSignature.of(path: docres), String(docresTile),
                                              String(docresMemoryMB), String(docresThreads),
                                              docresUseCoreML ? "coreml" : "cpu"]
                                      .joined(separator: "|"),
                                  frameScheme: 0,
                                  frameModel: nil,
                                  orientation: nil,
                                  uvdoc: nil,
                                  docres: docres,
                                  docresTile: docresTile,
                                  docresHalo: docresHalo,
                                  docresMemoryMB: docresMemoryMB,
                                  docresThreads: docresThreads,
                                  docresUseCoreML: docresUseCoreML)
        }
    }
}

/// 一个加载单元要构建的引擎描述（纯值，可安全跨线程）。
struct ScanEngineSpec: Sendable {
    let unit: ScanModelUnit
    /// 文件路径签名：用户换了模型文件后签名变化，缓存自动失效。
    let signature: String
    /// 文档边缘检测方案：0 = docaligner，1 = M-LSD（与 `vlcore_scan_options.frame_scheme` 一致）。
    let frameScheme: Int
    /// 文档边缘检测模型路径（docaligner 或 M-LSD，由 `frameScheme` 解释）。
    let frameModel: String?
    let orientation: String?
    let uvdoc: String?
    let docres: String?
    let docresTile: Int
    let docresHalo: Int
    let docresMemoryMB: Int
    let docresThreads: Int
    let docresUseCoreML: Bool

    init(unit: ScanModelUnit, signature: String, frameScheme: Int = 0, frameModel: String?,
         orientation: String?,
         uvdoc: String?, docres: String?, docresTile: Int = 0, docresHalo: Int = 16,
         docresMemoryMB: Int = 0, docresThreads: Int = 6, docresUseCoreML: Bool = false) {
        self.unit = unit
        self.signature = signature
        self.frameScheme = frameScheme
        self.frameModel = frameModel
        self.orientation = orientation
        self.uvdoc = uvdoc
        self.docres = docres
        self.docresTile = docresTile
        self.docresHalo = docresHalo
        self.docresMemoryMB = docresMemoryMB
        self.docresThreads = docresThreads
        self.docresUseCoreML = docresUseCoreML
    }
}

/// 去摩尔纹单元的描述：方案（Core ML / ONNX）、模型路径与指纹。
struct MoireModelSpec: Sendable {
    let scheme: MoireScheme
    let path: String
    /// 文件指纹：用户换了权重后签名变化，缓存自动失效。
    let signature: String
}

// MARK: - 引擎缓存

/// 线程安全的引擎存放处：加载发生在后台线程，推理发生在 `ScanProcessor` 的工作队列，两边都从这里取。
final class ScanEngineCache: @unchecked Sendable {

    private let lock = NSLock()
    private var engines: [ScanModelUnit: VLOCRScanEngine] = [:]
    private var signatures: [ScanModelUnit: String] = [:]
    /// 代次：卸载一次就 +1，用来丢弃「卸载之后才回来的」加载结果。
    private var generation = 0

    var currentGeneration: Int { lock.withLock { generation } }

    func engine(_ unit: ScanModelUnit) -> VLOCRScanEngine? {
        lock.withLock { engines[unit] }
    }

    func signature(_ unit: ScanModelUnit) -> String? {
        lock.withLock { signatures[unit] }
    }

    /// 只在代次没变时落库，避免「刚卸完又被装回去」。
    @discardableResult
    func store(_ engine: VLOCRScanEngine, for spec: ScanEngineSpec, generation: Int) -> Bool {
        lock.withLock {
            guard generation == self.generation else { return false }
            engines[spec.unit] = engine
            signatures[spec.unit] = spec.signature
            return true
        }
    }

    /// 移除并返回被摘下的引擎，由调用方决定在哪释放。
    func remove(_ units: Set<ScanModelUnit>) -> [VLOCRScanEngine] {
        lock.withLock {
            generation &+= 1
            var dropped: [VLOCRScanEngine] = []
            for unit in units {
                if let engine = engines.removeValue(forKey: unit) { dropped.append(engine) }
                signatures[unit] = nil
            }
            return dropped
        }
    }
}

/// 去摩尔纹的执行面：Core ML 的 `MoireRemover` 或挂了 ONNX 去摩尔纹引擎的扫描引擎。
enum MoireModel: @unchecked Sendable {
    case coreML(MoireRemover)
    case onnx(VLOCRScanEngine)

    var inputSize: CGSize {
        switch self {
        case .coreML(let remover):
            return remover.inputSize
        case .onnx(let engine):
            let side = CGFloat(engine.moireInputSize)
            return CGSize(width: side, height: side)
        }
    }

    func remove(_ image: CGImage, cancelled: @escaping () -> Bool) throws -> CGImage? {
        switch self {
        case .coreML(let remover):
            return try remover.removeMoire(image, cancelled: cancelled)
        case .onnx(let engine):
            return try engine.removeMoire(image, cancelled: cancelled)?.cgImage
        }
    }
}

/// 去摩尔纹模型的存放处：与 `ScanEngineCache` 同构，但装的是 `MoireModel`。
///
/// 单独一个缓存而不是把 `ScanEngineCache` 泛型化：ONNX 引擎与 Core ML 模型的
/// 构建 / 释放方式完全不同，混在一起只会让两边的生命周期都变模糊。
final class MoireModelCache: @unchecked Sendable {

    private let lock = NSLock()
    private var remover: MoireModel?
    private var currentSignature: String?
    /// 代次：卸载一次就 +1，用来丢弃「卸载之后才回来的」加载结果。
    private var generation = 0

    var currentGeneration: Int { lock.withLock { generation } }
    var model: MoireModel? { lock.withLock { remover } }
    var signature: String? { lock.withLock { currentSignature } }

    @discardableResult
    func store(_ model: MoireModel, for spec: MoireModelSpec, generation: Int) -> Bool {
        lock.withLock {
            guard generation == self.generation else { return false }
            remover = model
            currentSignature = spec.signature
            return true
        }
    }

    /// 移除并返回被摘下的模型，由调用方决定在哪释放。
    func remove() -> MoireModel? {
        lock.withLock {
            generation &+= 1
            let dropped = remover
            remover = nil
            currentSignature = nil
            return dropped
        }
    }
}

// MARK: - 阶段一宿主

/// 阶段一（框图 / 方向 / 展平 / 增强）的常驻宿主：App 级唯一实例，随 App 生命周期存活。
///
/// 之所以放在 App 级而不是 `ScanFlowView` 里：阶段一要在「打开 App 时」就装好，
/// 且卸载时机是「采纳增强结果」而不是「扫描页关闭」，两者都不在扫描页的生命周期内。
@MainActor
final class ScanModelHost: ObservableObject {

    /// 本宿主负责的阶段：阶段一。
    nonisolated let stage = ModelStage.scan

    /// 已就绪的单元（UI 据此判断「框图模型是否已经能用了」）。
    @Published private(set) var loaded: Set<ScanModelUnit> = []
    /// 正在加载的单元。
    @Published private(set) var loading: Set<ScanModelUnit> = []

    /// 引擎存放处。`nonisolated`：推理侧（`ScanProcessor` 的工作队列）要能同步取用。
    nonisolated let cache = ScanEngineCache()
    /// 去摩尔纹是 Core ML 模型，不进 ONNX 引擎缓存。
    nonisolated let moireCache = MoireModelCache()

    private var tasks: [ScanModelUnit: Task<Void, Never>] = [:]
    private var taskTokens: [ScanModelUnit: UUID] = [:]

    /// 只读查询走缓存本身，不需要切回主线程。
    nonisolated func engine(_ unit: ScanModelUnit) -> VLOCRScanEngine? { cache.engine(unit) }

    nonisolated func isLoaded(_ unit: ScanModelUnit) -> Bool {
        unit == .moire ? moireCache.model != nil : cache.engine(unit) != nil
    }

    // MARK: 阶段一 · 单元加载

    /// 串行加载指定单元（默认按 `frame → moire → geometry → enhance` 全量加载）。幂等：已就绪直接跳过。
    func load(_ units: [ScanModelUnit] = ScanModelUnit.allCases, paths: ScanModelPaths) async {
        let generation = cache.currentGeneration
        for unit in units {
            guard generation == cache.currentGeneration, !Task.isCancelled else { return }
            await load(unit, paths: paths)
        }
    }

    /// App 启动入口：预热阶段一，使用 Core ML 的增强会话延迟到选预设时创建。
    func warmUpForLaunch(store: ModelStore) async {
        let paths = ScanModelPaths(store: store)
        await load(warmupUnits(ScanModelUnit.allCases, paths: paths), paths: paths)
    }

    /// 不等返回的后台加载：用于「先把快的装上，慢的慢慢来」——App 启动、进入扫描流程。
    func warmUp(_ units: [ScanModelUnit] = ScanModelUnit.allCases, paths: ScanModelPaths) {
        let generation = cache.currentGeneration
        Task {
            guard generation == cache.currentGeneration else { return }
            await load(warmupUnits(units, paths: paths), paths: paths)
        }
    }

    private func warmupUnits(_ units: [ScanModelUnit], paths: ScanModelPaths) -> [ScanModelUnit] {
        paths.docresUseCoreML ? units.filter { $0 != .enhance } : units
    }

    private func load(_ unit: ScanModelUnit, paths: ScanModelPaths) async {
        if let running = tasks[unit] {
            await running.value
            return
        }
        // 去摩尔纹是 Core ML 模型：单独一条构建路径，但共用同一套「加载中 / 已就绪 / 代次」记账。
        if unit == .moire {
            await loadMoire(paths: paths)
            return
        }
        guard let spec = paths.spec(for: unit) else {
            // 未配置 / 本次流程用不到：不算失败，流程里按「跳过」处理。
            return
        }
        if cache.signature(unit) == spec.signature, cache.engine(unit) != nil { return }

        let generation = cache.currentGeneration
        let token = UUID()
        taskTokens[unit] = token
        loading.insert(unit)

        let task = Task { @MainActor in
            defer {
                // 期间被卸载过（token 已被清掉）就不要动新状态。
                if taskTokens[unit] == token {
                    taskTokens[unit] = nil
                    tasks[unit] = nil
                    loading.remove(unit)
                }
            }
            let started = ProcessInfo.processInfo.systemUptime
            let result = await Task.detached(priority: .userInitiated) {
                ScanModelHost.build(spec)
            }.value
            let millis = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)

            switch result {
            case .success(let engine):
                guard cache.store(engine, for: spec, generation: generation) else {
                    VLOCRLogging.note("模型：\(unit.title)加载结果已作废（期间发生了卸载）")
                    return
                }
                loaded.insert(unit)
                VLOCRLogging.note("模型：\(stage.title) · \(unit.title)就绪，\(millis) ms")
            case .failure(let error):
                VLOCRLogging.note("模型：\(stage.title) · \(unit.title)加载失败 —— \(error.localizedDescription)",
                                  level: .warn)
            }
        }
        tasks[unit] = task
        await task.value
    }

    /// 去摩尔纹：开关关闭 / 未选模型时直接返回（流程按「跳过」处理）。
    private func loadMoire(paths: ScanModelPaths) async {
        guard let spec = paths.moireSpec else { return }
        if moireCache.signature == spec.signature, moireCache.model != nil { return }

        let generation = moireCache.currentGeneration
        let token = UUID()
        taskTokens[.moire] = token
        loading.insert(.moire)

        let task = Task { @MainActor in
            defer {
                if taskTokens[.moire] == token {
                    taskTokens[.moire] = nil
                    tasks[.moire] = nil
                    loading.remove(.moire)
                }
            }
            let started = ProcessInfo.processInfo.systemUptime
            let result = await Task.detached(priority: .userInitiated) { () -> Result<MoireModel, VLError> in
                do {
                    switch spec.scheme {
                    case .coreML:
                        return .success(.coreML(try MoireRemover(modelURL: URL(fileURLWithPath: spec.path))))
                    case .onnx:
                        // 去摩尔纹 ONNX 与方向 / 展平共用同一套扫描引擎门面：
                        // 创建一个空引擎（不装其它模型），再懒挂去摩尔纹权重。
                        let engine = try VLOCRScanEngine(frameModelPath: nil,
                                                         frameScheme: 0,
                                                         orientationPath: nil,
                                                         uvdocPath: nil,
                                                         docresPath: nil)
                        try engine.attachMoireModelPath(spec.path)
                        return .success(.onnx(engine))
                    }
                } catch {
                    return .failure(VLError(error.localizedDescription))
                }
            }.value
            let millis = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)

            switch result {
            case .success(let remover):
                guard moireCache.store(remover, for: spec, generation: generation) else {
                    VLOCRLogging.note("模型：\(ScanModelUnit.moire.title)加载结果已作废（期间发生了卸载）")
                    return
                }
                loaded.insert(.moire)
                VLOCRLogging.note("模型：\(stage.title) · \(ScanModelUnit.moire.title)就绪，\(millis) ms")
            case .failure(let error):
                VLOCRLogging.note("模型：\(stage.title) · \(ScanModelUnit.moire.title)加载失败 —— \(error.localizedDescription)",
                                  level: .warn)
            }
        }
        tasks[.moire] = task
        await task.value
    }

    private nonisolated static func build(_ spec: ScanEngineSpec) -> Result<VLOCRScanEngine, VLError> {
        guard VLOCREngine.scanEngineAvailable() else {
            return .failure(VLError("当前构建未链接 onnxruntime.xcframework，拍摄与图像处理模型不可用。请先运行 scripts/bootstrap.sh。"))
        }
        return autoreleasepool {
            do {
                func prepare(_ path: String?) throws -> String? {
                    try path.map { try ONNXModelFiles.prepareForLoading(URL(fileURLWithPath: $0)) }
                }
                let docres = try prepare(spec.docres)
                func create(useCoreML: Bool) throws -> VLOCRScanEngine {
                    try VLOCRScanEngine(frameModelPath: prepare(spec.frameModel),
                                        frameScheme: spec.frameScheme,
                                        orientationPath: prepare(spec.orientation),
                                        uvdocPath: prepare(spec.uvdoc),
                                        docresPath: docres,
                                        docresThreads: spec.docresThreads,
                                        docresUseCoreML: useCoreML)
                }
                let engine: VLOCRScanEngine
                if let docres, spec.docresUseCoreML {
                    let file = URL(fileURLWithPath: docres).lastPathComponent
                    engine = try CoreMLAttempt.run("加载图像增强模型（\(file)）", create)
                } else {
                    engine = try create(useCoreML: false)
                }
                if spec.docres != nil {
                    engine.configureDocRes(tile: spec.docresTile, halo: spec.docresHalo,
                                           memoryMB: spec.docresMemoryMB)
                }
                return .success(engine)
            } catch {
                return .failure(VLError(error.localizedDescription))
            }
        }
    }

    // MARK: 阶段一 · 释放与失效

    /// 释放指定单元（默认全部）。引擎交给后台线程析构：ONNX session 释放不便宜，不占主线程。
    func release(_ units: Set<ScanModelUnit> = Set(ScanModelUnit.allCases)) async {
        // 只释放去摩尔纹时不要去动 ONNX 缓存的代次：`remove` 会 +1，把正在装的引擎判废。
        let onnxUnits = units.subtracting([.moire])
        let dropped: [VLOCRScanEngine] = onnxUnits.isEmpty ? [] : cache.remove(onnxUnits)
        let droppedMoire = units.contains(.moire) ? moireCache.remove() : nil
        let inFlight = units.compactMap { tasks[$0] }
        loaded.subtract(units)
        for unit in units {
            taskTokens[unit] = nil
            tasks[unit]?.cancel()
            tasks[unit] = nil
            loading.remove(unit)
        }
        let count = dropped.count + (droppedMoire == nil ? 0 : 1)
        if count > 0 {
            let names = ScanModelUnit.allCases.filter { units.contains($0) }.map(\.title).joined(separator: "、")
            VLOCRLogging.note("模型：\(stage.title) · 卸载 \(names)（\(count) 个引擎）")
            await Task.detached(priority: .utility) {
                _ = dropped
                _ = droppedMoire
            }.value
        }
        for task in inFlight { await task.value }
    }

    /// 是否还有常驻引擎（`releaseStaleUnits` 之后判断要不要放开阶段槽位）。
    var hasResidentEngines: Bool { !loaded.isEmpty }

    /// 已常驻的单元是否仍与当前配置一致：换了模型文件、改了框图来源或增强参数都会不一致。
    func isUpToDate(paths: ScanModelPaths) -> Bool {
        loaded.allSatisfy { unit in
            if unit == .moire {
                // 开关被关掉时 `moireSpec` 为 nil：这一步已不该常驻，按过期处理。
                guard let spec = paths.moireSpec else { return false }
                return moireCache.signature == spec.signature
            }
            guard let spec = paths.spec(for: unit) else { return false }
            return cache.signature(unit) == spec.signature
        }
    }

    /// 只摘掉与当前配置不一致的单元（按单元粒度失效，不牵连仍然可用的模型）。
    func releaseStaleUnits(paths: ScanModelPaths) async {
        var stale: Set<ScanModelUnit> = []
        for unit in loaded {
            if unit == .moire {
                if let spec = paths.moireSpec, moireCache.signature == spec.signature { continue }
                stale.insert(unit)
                continue
            }
            guard let spec = paths.spec(for: unit), cache.signature(unit) == spec.signature else {
                stale.insert(unit)
                continue
            }
        }
        guard !stale.isEmpty else { return }
        await release(stale)
    }
}
