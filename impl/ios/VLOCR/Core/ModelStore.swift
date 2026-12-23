//
//  ModelStore.swift
//  「设置 → 模型」的槽位管理：模型角色写死，用户只选择文件位置。
//
//  iOS 沙盒里没有后端那种目录约定，因此这里做两件事：
//    1. 用户从「文件」App 选中的模型统一复制进 Documents/Models/（已开启
//       UIFileSharingEnabled，可用 Finder / 文件 App 直接拖入大文件）；
//    2. 只持久化文件名 —— 复制后路径稳定，llama.cpp / ONNX Runtime 可直接按路径 mmap。
//

import Combine
import Foundation

/// 识别方案：四种 VL 方案 + 传统 OCR，各占一组独立配置，但**互斥驻留** ——
/// 按预设加载只有被选中的那条会进入识别阶段。
///
/// 它同时决定 ① 预设页显示哪一组参数、② 阶段二装载哪一组模型、③ 队列用哪条流水线。
/// 未被选中的方案参数仍然持久化，只是不显示、不装载。
enum RecognizeScheme: String, CaseIterable, Identifiable, Codable, Sendable {
    /// PaddleOCR-VL：官方两阶段产线（版面分析 + 逐块 VLM）。
    case vl
    /// dots.ocr：整页 JSON 或逐块转写。
    case dotsOCR
    /// Nuqta OCR：阿拉伯语系纯文本转写（0.8B / 4B 同一调用方式）。
    case nuqta
    /// surya-2.5：整页 div + data-bbox，或逐块 HTML。
    case suryaOCR
    /// 传统 OCR（PP-StructureV3）。
    case ocr

    var id: String { rawValue }

    /// 设置页「识别方案」下拉里的选项标题。
    var title: String {
        switch self {
        case .vl: return "Paddle VL"
        case .dotsOCR: return "dots ocr"
        case .nuqta: return "nuqta"
        case .suryaOCR: return "surya ocr"
        case .ocr: return "传统 OCR"
        }
    }

    /// 模型文件页阶段二内部的分块标题（与预设页同名，用户不会看到第二套叫法）。
    var lineTitle: String {
        switch self {
        case .vl: return "Paddle VL 识别"
        case .dotsOCR: return "dots ocr 识别"
        case .nuqta: return "nuqta 识别"
        case .suryaOCR: return "surya ocr 识别"
        case .ocr: return "传统 OCR 识别"
        }
    }

    var detail: String {
        switch self {
        case .vl: return "版面分析 + 视觉语言模型逐块生成，适合复杂版面与混排。"
        case .dotsOCR: return "单模型整页解析（JSON 带坐标）或逐块转写；表格输出 HTML、公式输出 LaTeX。"
        case .nuqta: return "阿拉伯语系专用转写模型，只输出文本（无坐标）；0.8B 与 4B 调用方式相同。"
        case .suryaOCR: return "单模型整页解析（div + 归一化坐标）或逐块 HTML；表格输出 HTML。"
        case .ocr: return "版面区域检测 + 文本检测 + 文本识别逐行识别，速度快、内存占用低。"
        }
    }

    /// 是否属于 VL 线（阶段二共用同一个常驻槽位）。
    var isVLLine: Bool { self != .ocr }

    /// 传给共享核心的模型族：0 paddle / 1 dots / 2 surya / 3 nuqta。
    var vlmFamily: Int {
        switch self {
        case .vl: return 0
        case .dotsOCR: return 1
        case .suryaOCR: return 2
        case .nuqta: return 3
        case .ocr: return 0
        }
    }

    /// 版面模型是否必需：只有 PaddleOCR-VL 的官方产线必须两阶段协同。
    var layoutRequired: Bool { self == .vl }

    /// 是否提供「跳过版面识别」开关（新增三族可以整页一次生成）。
    var supportsSkipLayout: Bool { isVLLine && self != .vl }

    /// 该方案的默认生成长度上限（整页模式需要比逐块大得多）。
    var defaultMaxNewTokens: Int {
        switch self {
        case .vl: return 2048
        case .dotsOCR: return 8192
        case .suryaOCR: return 6144
        case .nuqta: return 4096
        case .ocr: return 2048
        }
    }

    /// 只有 Paddle VL 支持远程识别服务（其余族依赖本地 llama.cpp 协议）。
    var supportsRemote: Bool { self == .vl }

    /// 模型文件名里的族标记，用于 mmproj 配对与自动归位。
    var familyToken: String? {
        switch self {
        case .vl: return "paddle"
        case .dotsOCR: return "dots"
        case .suryaOCR: return "surya"
        case .nuqta: return "nuqta"
        case .ocr: return nil
        }
    }
}

/// 阶段二内部的两条识别线。两者共用「阶段二」这一个内存槽位。
typealias RecognizeLine = RecognizeScheme

/// VL 方案的三个模型角色。每个方案各存一份，互不影响。
enum RecognizeModelRole: String, CaseIterable, Identifiable, Sendable {
    case layout
    case vlm
    case mmproj

    var id: String { rawValue }

    var title: String {
        switch self {
        case .layout: return "版面分析"
        case .vlm: return "OCR 识别"
        case .mmproj: return "视觉投影器"
        }
    }

    var purpose: String {
        switch self {
        case .layout: return "检测版面区域（标题、正文、表格、公式等）并给出坐标与阅读顺序；Paddle VL 必需，其余方案可跳过。"
        case .vlm: return "识别整页或逐块文字内容；不同方案的调用协议由模型族决定。"
        case .mmproj: return "视觉投影器（*-mmproj.gguf），与 OCR 模型成对使用，缺一不可。"
        }
    }

    var fileExtension: String {
        switch self {
        case .layout: return "onnx"
        case .vlm, .mmproj: return "gguf"
        }
    }
}

/// 「哪个方案 + 哪个角色」——模型文件槽位的唯一键。
struct RecognizeModelKey: Hashable, Sendable {
    let scheme: RecognizeScheme
    let role: RecognizeModelRole
}

/// 去摩尔纹的两种检测方案：同一份 MZNet 权重可以导出成 Core ML 或 ONNX。
///
/// iOS 两种都能跑；Android（Flutter 复刻）没有 Core ML，只保留 ONNX，
/// `.mlpackage` 选项在下拉里可见但置灰。两端持久化 key 同名，便于对照。
enum MoireScheme: String, CaseIterable, Identifiable, Codable, Sendable {
    case coreML
    case onnx

    var id: String { rawValue }

    var title: String {
        switch self {
        case .coreML: return "MZNet Core ML（.mlpackage）"
        case .onnx: return "MZNet ONNX（.onnx）"
        }
    }

    var shortTitle: String {
        switch self {
        case .coreML: return "Core ML"
        case .onnx: return "ONNX"
        }
    }

    var fileExtension: String {
        switch self {
        case .coreML: return "mlpackage"
        case .onnx: return "onnx"
        }
    }

    var detail: String {
        switch self {
        case .coreML: return "由系统调度到 Neural Engine / GPU，iOS 上最省电。"
        case .onnx: return "走 ONNX Runtime，与其它阶段一模型同一套运行环境；Android 端只支持这一种。"
        }
    }
}

/// 每个识别方案的预设参数（各存一份；切换方案不影响另一套）。
struct RecognizePresetConfig: Codable, Equatable, Sendable {
    /// 单次生成上限（tokens）。
    var maxNewTokens: Int
    /// 跳过版面识别：整页一次生成（仅 dots / surya / nuqta）。
    var skipLayout: Bool

    static func defaults(for scheme: RecognizeScheme) -> RecognizePresetConfig {
        RecognizePresetConfig(maxNewTokens: scheme.defaultMaxNewTokens, skipLayout: false)
    }
}

/// 流程中固定的模型角色。顺序即拍摄 → 识别 → 翻译的流水线顺序。
///
/// 阶段二有两组：`layout`/`vlm` 属于 VL 线（槽位 `.recognize`），
/// `ocr*` 属于传统 OCR 线（槽位 `.ocrRecognize`）。两个槽位互斥驻留，只有一条会进入识别阶段；
/// 对用户而言它们**都是第二阶段**，分组只是为了让两套预设的模型不混在一起。
enum ModelSlot: String, Identifiable, CaseIterable {
    // 阶段一
    /// 文档边缘检测的两条方案各占一个槽位：用户选哪个方案就用哪个模型文件。
    case docaligner
    case mlsd
    /// 去摩尔纹（Core ML .mlpackage）：位于文档边缘检测之后、方向分类之前，可选。
    case demoire
    case orientation
    case uvdoc
    case docres
    // 阶段二 · VL 线
    case layout
    case vlm
    // 阶段二 · 传统 OCR 线（PP-StructureV3）
    case ocrLayout
    case ocrDet
    case ocrRec
    case ocrRecDict
    case ocrTable
    case ocrFormula
    case ocrSeal
    case ocrChart
    // 阶段三
    case translation

    var id: String { rawValue }

    var title: String {
        switch self {
        case .docaligner: return "文档边缘检测 · docaligner"
        case .mlsd: return "文档边缘检测 · M-LSD"
        case .demoire: return "去除摩尔纹"
        case .orientation: return "方向纠正"
        case .uvdoc: return "曲面展平"
        case .docres: return "图像增强"
        case .layout: return "版面分析"
        case .vlm: return "OCR 识别"
        case .ocrLayout: return "版面区域检测"
        case .ocrDet: return "文本检测"
        case .ocrRec: return "文本识别"
        case .ocrRecDict: return "识别字符表"
        case .ocrTable: return "表格结构识别"
        case .ocrFormula: return "公式识别"
        case .ocrSeal: return "印章文本检测"
        case .ocrChart: return "图表解析"
        case .translation: return "翻译"
        }
    }

    /// 设置页与预设页共用的一行用途描述。
    var purpose: String {
        switch self {
        case .docaligner: return "四角点热力图模型：256×256 输入直接回归四个角点，轻量但对小目标不敏感。"
        case .mlsd: return "线段检测模型：tiny / large、320 / 512、fp16 / fp32 都能直接用，端上拟合成四边形。"
        case .demoire: return "去摩尔纹（Moire-Zero · MZNet）：清掉翻拍屏幕、印刷网点产生的高频条纹；检测方案可选 MZNet Core ML（.mlpackage）或 MZNet ONNX（.onnx），可选。"
        case .orientation: return "自动判断 0/90/180/270，把倒置或侧放的页面转正。"
        case .uvdoc: return "把卷曲、弯曲的书页展平成平面，减少文字扭曲。"
        case .docres: return "图像增强：一个模型切换提示词，实现增白、去阴影、去模糊。"
        case .layout: return "检测版面区域（标题、正文、表格、公式等），决定识别顺序。"
        case .vlm: return "逐块识别文字内容，生成整页 Markdown。"
        case .ocrLayout: return "检测标题、正文、表格、公式等区域，给文本行贴标签并排阅读顺序；不装也能整页识别。"
        case .ocrDet: return "逐行检测文本位置（DB 检测），是传统 OCR 线的必需模型。"
        case .ocrRec: return "把每一行文本图转成文字（CTC 识别），是传统 OCR 线的必需模型。"
        case .ocrRecDict: return "文本识别模型的字符表（ppocr_keys_v1.txt / ppocrv5_dict.txt），必须与识别模型配套。"
        case .ocrTable: return "把表格区域还原成结构化 HTML；该子产线尚未实装，开启后只记日志并跳过。"
        case .ocrFormula: return "把公式区域转成 LaTeX；该子产线尚未实装，开启后只记日志并跳过。"
        case .ocrSeal: return "检测印章内的文字并识别，需要单独的印章检测模型。"
        case .ocrChart: return "把图表转成表格；该子产线尚未实装，开启后只记日志并跳过。"
        case .translation: return "把识别结果逐块译成所选目标语言；与识别模型互斥驻留。"
        }
    }

    var fileExtension: String {
        switch self {
        case .docaligner, .mlsd, .orientation, .uvdoc, .docres, .layout,
             .ocrLayout, .ocrDet, .ocrRec, .ocrTable, .ocrFormula, .ocrSeal, .ocrChart:
            return "onnx"
        case .demoire: return "mlpackage"
        case .ocrRecDict: return "txt"
        case .vlm, .translation: return "gguf"
        }
    }

    /// 所属识别线（阶段一 / 阶段三的槽位不属于任何识别线）。
    var line: RecognizeLine? {
        switch self {
        case .layout, .vlm: return .vl
        case .ocrLayout, .ocrDet, .ocrRec, .ocrRecDict,
             .ocrTable, .ocrFormula, .ocrSeal, .ocrChart:
            return .ocr
        case .docaligner, .mlsd, .demoire, .orientation, .uvdoc, .docres, .translation: return nil
        }
    }

    /// 流程必需：VL 线的版面 + OCR；OCR 线的文本检测 + 文本识别 + 字符表。
    /// 其余缺失只降级，不阻断识别。
    var isRequired: Bool {
        switch self {
        case .layout, .vlm, .ocrDet, .ocrRec, .ocrRecDict: return true
        default: return false
        }
    }

    var isOptional: Bool { !isRequired }

    /// 该槽位属于哪个常驻阶段（模型文件页按阶段分组展示，装载互斥见 `ModelStage`）。
    ///
    /// 两条识别线分属两个槽位（`.recognize` / `.ocrRecognize`），但互斥驻留；
    /// 但对用户来说都是「阶段2 · 版面与文字识别」。
    var stage: ModelStage {
        switch self {
        case .docaligner, .mlsd, .demoire, .orientation, .uvdoc, .docres: return .scan
        case .layout, .vlm: return .recognize
        case .ocrLayout, .ocrDet, .ocrRec, .ocrRecDict,
             .ocrTable, .ocrFormula, .ocrSeal, .ocrChart:
            return .ocrRecognize
        case .translation: return .translate
        }
    }

    /// 文档边缘检测的两条端侧分支（「无」「系统 Vision」不需要模型文件，不出现在模型文件页）。
    static var frameBranches: [ModelSlot] { allCases.filter { $0.captureFrameMode != nil } }

    /// 分支短名：选择器标题已经是「文档边缘检测」，这里不再重复前缀。
    var frameBranchName: String? {
        switch self {
        case .docaligner: return "docaligner-lcnet100"
        case .mlsd: return "M-LSD 线段检测"
        default: return nil
        }
    }

    /// 该槽位对应的检测方案（非检测槽位为 nil）。
    var captureFrameMode: CaptureFrameMode? {
        switch self {
        case .docaligner: return .docaligner
        case .mlsd: return .mlsd
        default: return nil
        }
    }
}

/// 文档边缘检测的方案。
///
/// 三个方案共用同一套流程：预览帧 → 检测器 → 四角 → 裁剪。差别只在「谁来给四角」：
///   · `vision`     iOS 系统文档分割，无模型；
///   · `docaligner` 四角点热力图 ONNX 小模型；
///   · `mlsd`       M-LSD 线段检测 ONNX（tiny/large、320/512、fp16/fp32 由用户选的模型文件决定）。
/// 任何方案在连续 2 秒拿不到有效边框后都会启用传统 OpenCV LSD 兜底，原方案一旦恢复立即优先。
enum CaptureFrameMode: String, CaseIterable, Identifiable {
    case none
    case vision
    case docaligner
    case mlsd

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "无（整张照片）"
        case .vision: return "iOS 原生（Vision）"
        case .docaligner: return "docaligner-lcnet100（.onnx）"
        case .mlsd: return "M-LSD 线段检测（.onnx）"
        }
    }

    var subtitle: String {
        switch self {
        case .none: return "不做实时框图，拍完整张照片。"
        case .vision: return "使用 iOS 系统文档检测，无需额外模型文件。"
        case .docaligner: return "端侧四角点检测，需要单独选择模型文件。"
        case .mlsd: return "端侧线段检测 + 四边形拟合；tiny / large、320 / 512、fp16 / fp32 都能直接用。"
        }
    }

    /// 拍摄时是否显示实时框图（显示时相机页出现「网格顶点 / 相机」双按钮）。
    var showsLiveFrame: Bool { self != .none }

    /// 该方案需要哪个模型槽位（nil = 不需要模型文件）。
    var requiredSlot: ModelSlot? {
        switch self {
        case .none, .vision: return nil
        case .docaligner: return .docaligner
        case .mlsd: return .mlsd
        }
    }

    /// 该方案是否需要外置模型文件。
    var requiresModelFile: Bool { requiredSlot != nil }
}

/// OCR 生成长度上限（tokens）。
enum OcrMaxNewTokens: Int, CaseIterable, Identifiable {
    case t2048 = 2048
    case t4096 = 4096
    case t6144 = 6144
    case t8192 = 8192

    var id: Int { rawValue }
    var title: String { "\(rawValue) tokens" }
}

/// DocRes 增强的分块策略。`automatic` 按可用内存选 256 或 128。
enum DocResTile: Int, CaseIterable, Identifiable {
    case memorySaving = 128
    case automatic = 0
    case fast = 256

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .memorySaving: return "省内存"
        case .automatic: return "自动（推荐）"
        case .fast: return "更快"
        }
    }

    var halo: Int {
        switch self {
        case .memorySaving, .automatic: return 16
        case .fast: return 32
        }
    }
}

/// VLM 的来源。共享核心同时支持「本地 GGUF」与「远程回调」，两者走同一条编排。
enum VLMEngineMode: String, CaseIterable, Identifiable {
    case local
    case remote

    var id: String { rawValue }

    var title: String {
        switch self {
        case .local: return "本地 GGUF（llama.cpp）"
        case .remote: return "远程服务（OpenAI 兼容）"
        }
    }
}

@MainActor
final class ModelStore: ObservableObject {

    @Published private(set) var docalignerName: String? = nil
    @Published private(set) var mlsdName: String? = nil
    /// 去摩尔纹（Core ML .mlpackage）与它的开关。
    @Published private(set) var demoireName: String? = nil
    /// 去摩尔纹的 ONNX 模型（与 Core ML 包各存一份，切换方案不丢文件）。
    @Published private(set) var demoireOnnxName: String? = nil
    /// 去摩尔纹当前使用哪种检测方案。
    @Published private(set) var demoireScheme: MoireScheme = .coreML
    @Published private(set) var demoireEnabled: Bool = true
    @Published private(set) var orientationName: String? = nil
    @Published private(set) var uvdocName: String? = nil
    /// 文本方向分类 / 曲面展平的开关（设置 → 模型预设），作为单图「调整」的默认值。
    @Published private(set) var orientationEnabled: Bool = true
    @Published private(set) var uvdocEnabled: Bool = true
    @Published private(set) var docresName: String? = nil
    /// 每个识别方案各自的模型文件（layout / vlm / mmproj），切换方案不会互相覆盖。
    @Published private(set) var recognizeModels: [RecognizeModelKey: String] = [:]
    /// 每个识别方案的预设参数（生成长度上限 / 跳过版面）。
    @Published private(set) var recognizeConfigs: [RecognizeScheme: RecognizePresetConfig] = [:]
    @Published private(set) var translationName: String? = nil
    /// 传统 OCR 线（PP-StructureV3）的模型文件名，按槽位存。
    /// 8 个新槽位用字典而不是逐个属性：读写都走 `fileName(for:)` / `setName(_:for:)`，不会再漏一处。
    @Published private(set) var ocrModelNames: [ModelSlot: String] = [:]
    /// 每个槽位 / 识别角色各自的历史模型引用名（最新在前，全部指向 Models/ 内文件）。
    @Published private(set) var modelHistory: [String: [String]] = [:]

    /// 识别方案：VL / 传统 OCR。决定识别队列用哪条线、预设页哪一组参数可编辑。
    /// 两条线各占一个常驻槽位，方案切换**不会**卸载另一条线的引擎。
    @Published private(set) var recognizeScheme: RecognizeScheme = .vl
    /// 传统 OCR 预设参数（与 `ocrModelNames` 一起构成 OCR 识别预设）。
    @Published private(set) var ocrPreset = OcrPreset()

    @Published private(set) var captureFrameMode: CaptureFrameMode = .none
    @Published private(set) var docresTile: DocResTile = .automatic
    @Published private(set) var docresMemoryMB: Int = 4096
    @Published private(set) var docresThreads: Int = 4
    @Published private(set) var docresUseCoreML: Bool = false
    @Published private(set) var mode: VLMEngineMode = .local
    @Published var remoteBaseURL: String = ""
    /// 翻译目标语言（`TranslationLanguage.code`）。只存 code，语言表改动后仍能回查中文名。
    @Published private(set) var translationTargetCode: String = TranslationLanguage.fallbackCode

    private let defaults = UserDefaults.standard
    // 统一的 models.* 命名空间：后续再加检测 / 增强 / 语种识别等槽位时按同一规律扩展。
    private let docalignerKey = "models.docaligner"
    private let mlsdKey = "models.mlsd"
    private let demoireKey = "models.demoire"
    private let demoireOnnxKey = "models.demoire.onnx"
    private let demoireSchemeKey = "scan.demoire.scheme"
    private let demoireEnabledKey = "scan.demoire.enabled"
    private let orientationKey = "models.orientation"
    private let uvdocKey = "models.uvdoc"
    private let orientationEnabledKey = "scan.orientation.enabled"
    private let uvdocEnabledKey = "scan.uvdoc.enabled"
    private let docresKey = "models.docres"
    private let translationKey = "models.translation"
    private let captureModeKey = "capture.frameMode"
    private let docresTileKey = "enhance.docres.tile"
    private let docresMemoryKey = "enhance.docres.memoryMB"
    private let docresThreadsKey = "enhance.docres.threads"
    private let docresCoreMLKey = "enhance.docres.coreml"
    private let coreMLDeviceCheckedKey = "enhance.coreml.deviceChecked"
    private let modeKey = "engine.vlm.mode"
    private let remoteKey = "engine.vlm.remoteURL"
    private let translationTargetKey = "translate.target"
    private let schemeKey = "recognize.scheme"
    private let ocrPresetKey = "ocr.preset.v1"
    private let historyStoreKey = "models.history.v1"

    /// 传统 OCR 线槽位的持久化 key（`models.ocr.<slot>`）。
    private func ocrKey(_ slot: ModelSlot) -> String { "models.ocr.\(slot.rawValue)" }

    /// VL 方案槽位的持久化 key（`models.<scheme>.<role>`）。
    private func recognizeKey(_ scheme: RecognizeScheme, _ role: RecognizeModelRole) -> String {
        "models.\(scheme.rawValue).\(role.rawValue)"
    }

    /// 方案参数的持久化 key（`recognize.<scheme>.config`）。
    private func configKey(_ scheme: RecognizeScheme) -> String {
        "recognize.\(scheme.rawValue).config"
    }

    /// 旧版本用的是 `model.*` / `engine.*` 扁平 key，启动时一次性搬到新命名空间，
    /// 避免升级后用户已选的模型丢失。
    private static let legacyKeys: [(old: String, new: String)] = [
        ("model.layout", "models.layout"),
        ("model.orientation", "models.orientation"),
        ("model.vlm", "models.vlm"),
        ("model.mmproj", "models.vlm.mmproj"),
        ("engine.mode", "engine.vlm.mode"),
        ("engine.remote", "engine.vlm.remoteURL"),
    ]

    /// `nonisolated`：这是纯常量（URL 是 Sendable），不该因为 `ModelStore` 是 @MainActor
    /// 就被隔离 —— 否则后台线程（导入 / 扫描）访问它会变成隐式 async，Swift 6 直接报错。
    nonisolated static let modelsDirectory: URL = {
        let directory = ONNXModelFiles.modelsDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }()

    init() {
        migrateLegacyKeysIfNeeded()
        loadHistory()
        docalignerName = defaults.string(forKey: docalignerKey)
        mlsdName = defaults.string(forKey: mlsdKey)
        demoireName = defaults.string(forKey: demoireKey)
        demoireOnnxName = defaults.string(forKey: demoireOnnxKey)
        demoireScheme = MoireScheme(rawValue: defaults.string(forKey: demoireSchemeKey) ?? "") ?? .coreML
        // 开关默认打开：没配模型时整步自动跳过，打开不会带来额外代价。
        demoireEnabled = (defaults.object(forKey: demoireEnabledKey) as? Bool) ?? true
        orientationName = defaults.string(forKey: orientationKey)
        uvdocName = defaults.string(forKey: uvdocKey)
        // 与去摩尔纹一致：开关默认打开，没配模型时整步自动跳过。
        orientationEnabled = (defaults.object(forKey: orientationEnabledKey) as? Bool) ?? true
        uvdocEnabled = (defaults.object(forKey: uvdocEnabledKey) as? Bool) ?? true
        docresName = defaults.string(forKey: docresKey)
        translationName = defaults.string(forKey: translationKey)
        captureFrameMode = CaptureFrameMode(rawValue: defaults.string(forKey: captureModeKey) ?? "") ?? .none
        loadRecognizeModels()
        docresTile = DocResTile(rawValue: defaults.integer(forKey: docresTileKey)) ?? .automatic
        let storedDocResMB = defaults.integer(forKey: docresMemoryKey)
        // 旧默认 1536 会让手机误选慢的 256 块，迁移到 4096；用户手动改过的值保留。
        docresMemoryMB = (storedDocResMB > 0 && storedDocResMB != 1536) ? storedDocResMB : 4096
        let storedThreads = defaults.integer(forKey: docresThreadsKey)
        docresThreads = storedThreads > 0 ? storedThreads : 4
        docresUseCoreML = defaults.bool(forKey: coreMLDeviceCheckedKey) && defaults.bool(forKey: docresCoreMLKey)
        if let phase = CoreMLAttempt.recoverInterrupted() {
            setDocResUseCoreML(false)
            VLOCRLogging.note("Core ML：上次在\(phase)时中断，已关闭加速并恢复 CPU。", level: .warn)
        }
        mode = VLMEngineMode(rawValue: defaults.string(forKey: modeKey) ?? "") ?? .local
        remoteBaseURL = defaults.string(forKey: remoteKey) ?? "http://192.168.1.10:8118/v1"
        translationTargetCode = defaults.string(forKey: translationTargetKey)
            ?? TranslationLanguage.fallbackCode
        recognizeScheme = RecognizeScheme(rawValue: defaults.string(forKey: schemeKey) ?? "") ?? .vl
        if let data = defaults.data(forKey: ocrPresetKey),
           let decoded = try? JSONDecoder().decode(OcrPreset.self, from: data) {
            ocrPreset = decoded
        }
        var storedOCR: [ModelSlot: String] = [:]
        for slot in ModelSlot.allCases where slot.line == .ocr {
            if let name = defaults.string(forKey: ocrKey(slot)) { storedOCR[slot] = name }
        }
        ocrModelNames = storedOCR
        // 上次记录的模型被删掉时自动清空，避免用旧名字去加载。
        clearMissingFiles()
        // iTunes 文件共享把模型丢进 Documents 根目录时，这里自动收纳并选好槽位
        rescanLooseModels()
        seedHistoryWithCurrentModels()
    }

    /// 读取每个 VL 方案的模型与参数；旧版单槽位（`models.layout` / `models.vlm` /
    /// `models.vlm.mmproj`）一次性迁移到 Paddle VL 方案。
    private func loadRecognizeModels() {
        let legacy: [(String, RecognizeModelRole)] = [
            ("models.layout", .layout),
            ("models.vlm", .vlm),
            ("models.vlm.mmproj", .mmproj),
        ]
        for (oldKey, role) in legacy {
            guard defaults.string(forKey: recognizeKey(.vl, role)) == nil,
                  let value = defaults.string(forKey: oldKey) else { continue }
            defaults.set(value, forKey: recognizeKey(.vl, role))
            defaults.removeObject(forKey: oldKey)
        }

        for scheme in RecognizeScheme.allCases where scheme.isVLLine {
            for role in RecognizeModelRole.allCases {
                if let name = defaults.string(forKey: recognizeKey(scheme, role)) {
                    recognizeModels[RecognizeModelKey(scheme: scheme, role: role)] = name
                }
            }
            if let data = defaults.data(forKey: configKey(scheme)),
               let decoded = try? JSONDecoder().decode(RecognizePresetConfig.self, from: data) {
                recognizeConfigs[scheme] = decoded
            } else {
                var config = RecognizePresetConfig.defaults(for: scheme)
                // 旧版全局「生成长度上限」迁到 Paddle VL。
                if scheme == .vl {
                    let legacyTokens = defaults.integer(forKey: "ocr.maxNewTokens")
                    if legacyTokens > 0 { config.maxNewTokens = legacyTokens }
                }
                recognizeConfigs[scheme] = config
            }
        }
    }

    // MARK: - 路径

    var docalignerURL: URL? { docalignerName.flatMap(url(for:)) }
    var mlsdURL: URL? { mlsdName.flatMap(url(for:)) }
    var demoireURL: URL? { demoireName.flatMap(url(for:)) }
    var demoireOnnxURL: URL? { demoireOnnxName.flatMap(url(for:)) }
    /// 当前检测方案对应的模型文件；扫描流程只认这一份。
    var activeDemoireURL: URL? {
        switch demoireScheme {
        case .coreML: return demoireURL
        case .onnx: return demoireOnnxURL
        }
    }
    var activeDemoireName: String? {
        switch demoireScheme {
        case .coreML: return demoireName
        case .onnx: return demoireOnnxName
        }
    }
    var orientationURL: URL? { orientationName.flatMap(url(for:)) }
    var uvdocURL: URL? { uvdocName.flatMap(url(for:)) }
    var docresURL: URL? { docresName.flatMap(url(for:)) }
    /// 当前方案的模型文件名（视图与引擎装配都从这里取，避免各处重复拼 key）。
    var layoutName: String? { fileName(scheme: recognizeScheme, role: .layout) }
    var vlmName: String? { fileName(scheme: recognizeScheme, role: .vlm) }
    var mmprojName: String? { fileName(scheme: recognizeScheme, role: .mmproj) }

    func fileName(scheme: RecognizeScheme, role: RecognizeModelRole) -> String? {
        recognizeModels[RecognizeModelKey(scheme: scheme, role: role)]
    }

    func url(scheme: RecognizeScheme, role: RecognizeModelRole) -> URL? {
        fileName(scheme: scheme, role: role).flatMap(url(for:))
    }

    func hasFile(scheme: RecognizeScheme, role: RecognizeModelRole) -> Bool {
        url(scheme: scheme, role: role) != nil
    }

    /// 槽位文件的体检结果（nil = 正常或未选择）。
    func validationProblem(scheme: RecognizeScheme, role: RecognizeModelRole) -> String? {
        guard let name = fileName(scheme: scheme, role: role), let url = url(for: name) else { return nil }
        return ONNXModelFiles.validate(url)
    }

    var layoutURL: URL? { url(scheme: recognizeScheme, role: .layout) }
    var vlmURL: URL? { url(scheme: recognizeScheme, role: .vlm) }
    var mmprojURL: URL? { url(scheme: recognizeScheme, role: .mmproj) }
    var translationURL: URL? { translationName.flatMap(url(for:)) }

    // 传统 OCR 线（阶段二 · 另一条线）
    var ocrLayoutURL: URL? { ocrURL(for: .ocrLayout) }
    var ocrDetURL: URL? { ocrURL(for: .ocrDet) }
    var ocrRecURL: URL? { ocrURL(for: .ocrRec) }
    var ocrRecDictURL: URL? { ocrURL(for: .ocrRecDict) }
    var ocrTableURL: URL? { ocrURL(for: .ocrTable) }
    var ocrFormulaURL: URL? { ocrURL(for: .ocrFormula) }
    var ocrSealURL: URL? { ocrURL(for: .ocrSeal) }
    var ocrChartURL: URL? { ocrURL(for: .ocrChart) }

    private func ocrURL(for slot: ModelSlot) -> URL? {
        ocrModelNames[slot].flatMap(url(for:))
    }

    /// 槽位当前文件名（mmproj 不是独立槽位，通过 vlm 的附属文件处理）。
    func fileName(for slot: ModelSlot) -> String? {
        switch slot {
        case .docaligner: return docalignerName
        case .mlsd: return mlsdName
        case .demoire: return activeDemoireName
        case .orientation: return orientationName
        case .uvdoc: return uvdocName
        case .docres: return docresName
        case .layout: return layoutName
        case .vlm: return vlmName
        case .translation: return translationName
        default: return ocrModelNames[slot]
        }
    }

    /// 槽位文件的体检结果（nil = 正常或未选择）。
    ///
    /// 模型文件页用它把「选了文件但文件是坏的」当场标出来 —— 半截的 .onnx 只有在
    /// 装载时才会变成 ORT 那句 Protobuf 解析失败，用户看不出是哪一步坏了。
    func validationProblem(for slot: ModelSlot) -> String? {
        guard let name = fileName(for: slot), let url = url(for: name) else { return nil }
        return ONNXModelFiles.validate(url)
    }

    func hasFile(for slot: ModelSlot) -> Bool {
        switch slot {
        case .docaligner: return docalignerURL != nil
        case .mlsd: return mlsdURL != nil
        case .demoire: return activeDemoireURL != nil
        case .orientation: return orientationURL != nil
        case .uvdoc: return uvdocURL != nil
        case .docres: return docresURL != nil
        case .layout: return layoutURL != nil
        case .vlm: return vlmURL != nil
        case .translation: return translationURL != nil
        default: return ocrURL(for: slot) != nil
        }
    }

    /// 当前识别方案下缺失的必需模型（用于设置页 / 预设页的红色 warning）。
    ///
    /// 只检查**当前方案**：选 VL 时不会因为没配传统 OCR 的模型而报警，反之亦然。
    var missingRequiredSlots: [ModelSlot] {
        missingRequiredSlots(for: recognizeScheme)
    }

    /// 传统 OCR 线的必需槽位（VL 方案的必需项见 `missingRequiredRecognizeModels(for:)`）。
    func missingRequiredSlots(for scheme: RecognizeScheme) -> [ModelSlot] {
        guard scheme == .ocr else { return [] }
        var missing: [ModelSlot] = []
        if ocrDetURL == nil { missing.append(.ocrDet) }
        if ocrRecURL == nil { missing.append(.ocrRec) }
        if ocrRecDictURL == nil { missing.append(.ocrRecDict) }
        return missing
    }

    /// 指定 VL 方案缺失的必需模型角色。
    ///
    /// 版面模型：Paddle VL 必需（官方要求两阶段协同）；新增三族可选，
    /// 「跳过版面」打开时不检查。OCR 模型与投影器始终成对必需（远程模式除外）。
    func missingRequiredRecognizeModels(for scheme: RecognizeScheme) -> [RecognizeModelRole] {
        guard scheme.isVLLine else { return [] }
        var missing: [RecognizeModelRole] = []
        let config = config(for: scheme)
        if scheme.layoutRequired && !config.skipLayout
            && url(scheme: scheme, role: .layout) == nil {
            missing.append(.layout)
        }
        let local = !(scheme.supportsRemote && mode == .remote)
        if local && (url(scheme: scheme, role: .vlm) == nil
            || url(scheme: scheme, role: .mmproj) == nil) {
            missing.append(.vlm)
        }
        return missing
    }

    /// 指定方案下「必需模型缺失 / 文件损坏」的可读原因；空数组表示该方案满足要求。
    ///
    /// 与 `missingRequiredSlots(for:)` / `missingRequiredRecognizeModels(for:)` 同源，
    /// 只是额外带上槽位名与文件后缀，供「模型预设」把方案行标红并解释原因。
    func requiredModelIssues(for scheme: RecognizeScheme) -> [String] {
        if scheme == .ocr {
            var issues = missingRequiredSlots(for: .ocr).map {
                "缺少「\($0.title)」模型文件（.\($0.fileExtension)）"
            }
            for slot in [ModelSlot.ocrDet, .ocrRec, .ocrRecDict] {
                if let problem = validationProblem(for: slot) {
                    issues.append("「\(slot.title)」文件不可用：\(problem)")
                }
            }
            return issues
        }

        guard scheme.isVLLine else { return [] }
        let config = config(for: scheme)
        var issues: [String] = []
        var requiredRoles: [RecognizeModelRole] = []

        if scheme.layoutRequired && !config.skipLayout {
            requiredRoles.append(.layout)
            if url(scheme: scheme, role: .layout) == nil {
                issues.append("缺少「\(RecognizeModelRole.layout.title)」模型文件（.onnx）")
            }
        }

        // 远程模式下 OCR 模型由服务端提供，本地不需要 vlm / mmproj。
        if !(scheme.supportsRemote && mode == .remote) {
            requiredRoles += [.vlm, .mmproj]
            if url(scheme: scheme, role: .vlm) == nil {
                issues.append("缺少「\(RecognizeModelRole.vlm.title)」模型文件（.gguf）")
            }
            if url(scheme: scheme, role: .mmproj) == nil {
                issues.append("缺少「\(RecognizeModelRole.mmproj.title)」模型文件（.gguf）")
            }
        }

        for role in requiredRoles {
            if let problem = validationProblem(scheme: scheme, role: role) {
                issues.append("「\(role.title)」文件不可用：\(problem)")
            }
        }
        return issues
    }

    /// 设置页 / 预设页的红点：当前方案的必需模型是否齐备（含文件损坏）。
    var hasMissingRequiredModels: Bool {
        !requiredModelIssues(for: recognizeScheme).isEmpty
    }

    /// 方向分类是可选的：没选模型或没链接 ONNX Runtime 时，几何归一化会跳过这一步。
    /// 用户开关见 `orientationEnabled`，两者同时满足才真正运行。
    var orientationModelAvailable: Bool {
        orientationURL != nil && VLOCREngine.orientationEngineAvailable()
    }

    var isReady: Bool {
        switch recognizeScheme {
        case .ocr:
            return ocrDetURL != nil && ocrRecURL != nil && ocrRecDictURL != nil
                && VLOCROcrEngine.ocrEngineAvailable()
        case .vl, .dotsOCR, .nuqta, .suryaOCR:
            let scheme = recognizeScheme
            let config = config(for: scheme)
            let skipLayout = scheme.supportsSkipLayout && config.skipLayout
            // Paddle VL 必须两阶段协同；新增三族可跳过版面（或干脆不配版面模型）。
            if scheme.layoutRequired && !skipLayout {
                guard layoutURL != nil, VLOCREngine.layoutEngineAvailable() else { return false }
            }
            if scheme.supportsRemote && mode == .remote {
                return !remoteBaseURL.isEmpty && URL(string: remoteBaseURL) != nil
            }
            return vlmURL != nil && mmprojURL != nil && VLOCREngine.localVlmAvailable()
        }
    }

    // MARK: - 偏好

    /// 切换识别方案：只决定识别队列用哪条线。两条线互斥驻留，
    /// 切换会让原来那条线被判定为过期并释放（切回来时重新装载）。
    func setRecognizeScheme(_ value: RecognizeScheme) {
        guard value != recognizeScheme else { return }
        recognizeScheme = value
        defaults.set(value.rawValue, forKey: schemeKey)
    }

    /// 整体替换传统 OCR 预设参数（预设页每个控件都走这里）。
    func setOcrPreset(_ value: OcrPreset) {
        guard value != ocrPreset else { return }
        ocrPreset = value
        if let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: ocrPresetKey)
        }
    }

    /// 改一项参数：`updateOcrPreset { $0.detThresh = 0.4 }`。
    func updateOcrPreset(_ mutate: (inout OcrPreset) -> Void) {
        var copy = ocrPreset
        mutate(&copy)
        setOcrPreset(copy)
    }

    func setMode(_ value: VLMEngineMode) {
        mode = value
        defaults.set(value.rawValue, forKey: modeKey)
    }

    func saveRemoteURL() {
        defaults.set(remoteBaseURL, forKey: remoteKey)
    }

    /// 翻译目标语言。只影响**新发起**的翻译；已有译文按自身记录的 target 判断是否需要重译。
    var translationTargetLanguage: TranslationLanguage {
        TranslationLanguage.language(code: translationTargetCode) ?? Self.defaultTranslationTarget
    }

    func setTranslationTarget(_ language: TranslationLanguage) {
        translationTargetCode = language.code
        defaults.set(language.code, forKey: translationTargetKey)
    }

    private static let defaultTranslationTarget = TranslationLanguage.language(code: TranslationLanguage.fallbackCode)
        ?? TranslationLanguage(code: TranslationLanguage.fallbackCode, name: "中文",
                               englishName: "Chinese", tier: .hyMT2)

    func setCaptureFrameMode(_ value: CaptureFrameMode) {
        captureFrameMode = value
        defaults.set(value.rawValue, forKey: captureModeKey)
    }

    /// 去摩尔纹开关（设置 → 模型预设）。关掉后扫描流程整步跳过，模型也会在下一拍被卸掉。
    func setDemoireEnabled(_ value: Bool) {
        guard value != demoireEnabled else { return }
        demoireEnabled = value
        defaults.set(value, forKey: demoireEnabledKey)
    }

    /// 切换去摩尔纹的检测方案。只改「这次用哪份权重」，两份文件都保留。
    func setDemoireScheme(_ value: MoireScheme) {
        guard value != demoireScheme else { return }
        demoireScheme = value
        defaults.set(value.rawValue, forKey: demoireSchemeKey)
    }

    /// 文本方向分类开关（设置 → 模型预设）。关掉后扫描流程不再旋转原图与四角。
    func setOrientationEnabled(_ value: Bool) {
        guard value != orientationEnabled else { return }
        orientationEnabled = value
        defaults.set(value, forKey: orientationEnabledKey)
    }

    /// 曲面展平开关（设置 → 模型预设）。关掉后扫描流程不再跑 UVDoc。
    func setUvdocEnabled(_ value: Bool) {
        guard value != uvdocEnabled else { return }
        uvdocEnabled = value
        defaults.set(value, forKey: uvdocEnabledKey)
    }

    // MARK: - 方案参数（每个识别方案各存一份）

    /// 当前方案的预设参数。
    var currentConfig: RecognizePresetConfig { config(for: recognizeScheme) }

    func config(for scheme: RecognizeScheme) -> RecognizePresetConfig {
        recognizeConfigs[scheme] ?? .defaults(for: scheme)
    }

    func setConfig(_ value: RecognizePresetConfig, for scheme: RecognizeScheme) {
        guard value != config(for: scheme) else { return }
        recognizeConfigs[scheme] = value
        if let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: configKey(scheme))
        }
    }

    func updateConfig(for scheme: RecognizeScheme, _ mutate: (inout RecognizePresetConfig) -> Void) {
        var copy = config(for: scheme)
        mutate(&copy)
        setConfig(copy, for: scheme)
    }

    /// 当前方案的生成长度上限（预设页下拉用）。
    var maxNewTokens: OcrMaxNewTokens {
        OcrMaxNewTokens(rawValue: currentConfig.maxNewTokens) ?? .t2048
    }

    func setMaxNewTokens(_ value: OcrMaxNewTokens) {
        updateConfig(for: recognizeScheme) { $0.maxNewTokens = value.rawValue }
    }

    /// 「跳过版面识别」只对新增三族有效。
    var skipLayout: Bool {
        get { recognizeScheme.supportsSkipLayout && currentConfig.skipLayout }
        set {
            guard recognizeScheme.supportsSkipLayout else { return }
            updateConfig(for: recognizeScheme) { $0.skipLayout = newValue }
        }
    }

    func setDocResTile(_ value: DocResTile) {
        docresTile = value
        defaults.set(value.rawValue, forKey: docresTileKey)
    }

    func setDocResMemoryMB(_ value: Int) {
        let clamped = min(max(value, 512), 4096)
        docresMemoryMB = clamped
        defaults.set(clamped, forKey: docresMemoryKey)
    }

    func setDocResThreads(_ value: Int) {
        let clamped = min(max(value, 2), 8)
        docresThreads = clamped
        defaults.set(clamped, forKey: docresThreadsKey)
    }

    @discardableResult
    func setDocResUseCoreML(_ value: Bool) -> Bool {
        if value && !defaults.bool(forKey: coreMLDeviceCheckedKey) {
            let supported = VLOCREngine.coreMLAccelerationAvailable()
            VLOCRLogging.note("Core ML：设备\(supported ? "支持" : "不支持")硬件加速。")
            guard supported else { return false }
            defaults.set(true, forKey: coreMLDeviceCheckedKey)
        }
        docresUseCoreML = value
        defaults.set(value, forKey: docresCoreMLKey)
        return true
    }

    // MARK: - 槽位历史

    /// 槽位历史 key：普通槽位、去摩尔纹两种方案、识别方案角色各自独立。
    private func historyKey(for slot: ModelSlot, scheme: MoireScheme? = nil) -> String {
        if slot == .demoire {
            let resolved = scheme ?? demoireScheme
            return "demoire.\(resolved.rawValue)"
        }
        if slot == .layout {
            return historyKey(scheme: recognizeScheme, role: .layout)
        }
        if slot == .vlm {
            return historyKey(scheme: recognizeScheme, role: .vlm)
        }
        return "slot.\(slot.rawValue)"
    }

    private func historyKey(scheme: RecognizeScheme, role: RecognizeModelRole) -> String {
        "recognize.\(scheme.rawValue).\(role.rawValue)"
    }

    func history(for slot: ModelSlot, scheme: MoireScheme? = nil) -> [String] {
        switch slot {
        case .demoire:
            return modelHistory[historyKey(for: slot, scheme: scheme)] ?? []
        case .layout:
            return modelHistory[historyKey(scheme: recognizeScheme, role: .layout)] ?? []
        case .vlm:
            return modelHistory[historyKey(scheme: recognizeScheme, role: .vlm)] ?? []
        default:
            return modelHistory[historyKey(for: slot)] ?? []
        }
    }

    func history(scheme: RecognizeScheme, role: RecognizeModelRole) -> [String] {
        modelHistory[historyKey(scheme: scheme, role: role)] ?? []
    }

    /// 历史记录里的文件是否仍在 Models/ 目录中。
    func modelExists(_ name: String) -> Bool {
        url(for: name) != nil
    }

    /// 重新选中某个槽位的历史模型：不复制文件，只切回 Models/ 中的引用。
    func selectHistory(_ name: String, for slot: ModelSlot, scheme: MoireScheme? = nil) {
        guard url(for: name) != nil else { return }
        if slot == .demoire {
            let resolved = scheme ?? demoireScheme
            switch resolved {
            case .coreML:
                demoireName = name
                defaults.set(name, forKey: demoireKey)
            case .onnx:
                demoireOnnxName = name
                defaults.set(name, forKey: demoireOnnxKey)
            }
            setDemoireScheme(resolved)
            recordHistory(name, key: historyKey(for: slot, scheme: resolved))
            return
        }
        if slot == .layout {
            setRecognizeName(name, scheme: recognizeScheme, role: .layout)
            return
        }
        if slot == .vlm {
            let scheme = recognizeScheme
            setRecognizeName(name, scheme: scheme, role: .vlm)
            autoDetectMMProj(scheme: scheme)
            return
        }
        switch slot {
        case .docaligner:
            docalignerName = name
            defaults.set(name, forKey: docalignerKey)
        case .mlsd:
            mlsdName = name
            defaults.set(name, forKey: mlsdKey)
        case .orientation:
            orientationName = name
            defaults.set(name, forKey: orientationKey)
        case .uvdoc:
            uvdocName = name
            defaults.set(name, forKey: uvdocKey)
        case .docres:
            docresName = name
            defaults.set(name, forKey: docresKey)
        case .translation:
            translationName = name
            defaults.set(name, forKey: translationKey)
        default:
            setOCRName(name, for: slot)
        }
        recordHistory(name, key: historyKey(for: slot))
    }

    func selectHistory(_ name: String, scheme: RecognizeScheme, role: RecognizeModelRole) {
        guard url(for: name) != nil else { return }
        setRecognizeName(name, scheme: scheme, role: role)
        if role == .vlm { autoDetectMMProj(scheme: scheme) }
    }

    private func loadHistory() {
        guard let data = defaults.data(forKey: historyStoreKey),
              let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) else { return }
        var sanitized: [String: [String]] = [:]
        for (key, names) in decoded {
            var seen = Set<String>()
            let list = names.filter { !$0.isEmpty && seen.insert($0).inserted }
            if !list.isEmpty { sanitized[key] = list }
        }
        modelHistory = sanitized
    }

    private func persistHistory() {
        guard let data = try? JSONEncoder().encode(modelHistory) else { return }
        defaults.set(data, forKey: historyStoreKey)
    }

    private func recordHistory(_ name: String?, key: String, persist: Bool = true) {
        guard let name, !name.isEmpty else { return }
        var updated = modelHistory
        var list = updated[key] ?? []
        list.removeAll { $0 == name }
        list.insert(name, at: 0)
        updated[key] = list
        modelHistory = updated
        if persist { persistHistory() }
    }

    /// 启动或扫描后把当前槽位选择补进历史，兼容升级前已经选好的模型。
    private func seedHistoryWithCurrentModels() {
        for slot in ModelSlot.allCases {
            if slot == .demoire {
                if let name = demoireName {
                    recordHistory(name, key: historyKey(for: slot, scheme: .coreML), persist: false)
                }
                if let name = demoireOnnxName {
                    recordHistory(name, key: historyKey(for: slot, scheme: .onnx), persist: false)
                }
            } else if slot == .layout || slot == .vlm {
                continue
            } else if let name = fileName(for: slot) {
                recordHistory(name, key: historyKey(for: slot), persist: false)
            }
        }
        for scheme in RecognizeScheme.allCases where scheme.isVLLine {
            for role in RecognizeModelRole.allCases {
                if let name = fileName(scheme: scheme, role: role) {
                    recordHistory(name, key: historyKey(scheme: scheme, role: role), persist: false)
                }
            }
        }
        persistHistory()
    }

    // MARK: - 导入

    /// 计算导入落点：同名但大小不同时不覆盖旧文件，而是放到独立引用；
    /// 带外部权重的 ONNX 使用独立子目录保留伴生文件名（文件名写在 ONNX 内部，不能改名）。
    /// token 由源文件大小决定，保证 prepareExternalData 与 copyIntoModels 得到同一落点。
    private func importDestination(for source: URL,
                                   canonical: String,
                                   companions: [URL]) -> (fileName: String, destination: URL) {
        let existing = Self.modelsDirectory.appendingPathComponent(canonical)
        guard FileManager.default.fileExists(atPath: existing.path),
              ONNXModelFiles.fileSize(at: source) != ONNXModelFiles.fileSize(at: existing) else {
            return (canonical, existing)
        }
        let hasExternalData = !ONNXExternalDataProbe.referencedDataFiles(in: source).isEmpty
            || !companions.isEmpty
        let sourceSize = UInt64(max(0, ONNXModelFiles.fileSize(at: source) ?? 0))
        let token = String(sourceSize, radix: 16)
        if hasExternalData {
            let fileName = "\(token)/\(canonical)"
            let destination = Self.modelsDirectory
                .appendingPathComponent(token, isDirectory: true)
                .appendingPathComponent(canonical)
            return (fileName, destination)
        }
        let ns = canonical as NSString
        let ext = ns.pathExtension
        let stem = ns.deletingPathExtension
        let unique = ext.isEmpty ? "\(canonical)-\(token)" : "\(stem)-\(token).\(ext)"
        return (unique, Self.modelsDirectory.appendingPathComponent(unique))
    }

    /// 把选中的文件复制进 App 文档目录，返回槽位保存的**引用名**（可能是
    /// `Models/` 下的相对路径）。同名但内容不同的模型不会覆盖旧文件，而是另存为
    /// 新引用，避免一个预设换模型时把其它预设引用的文件一起改掉。
    ///
    /// 带外部权重的 ONNX（`UVDoc_grid.onnx` + `UVDoc_grid.onnx.data`）必须成对复制，
    /// 否则 ONNX Runtime 加载时会报外部数据缺失。这里在选 `.onnx` 时自动带上同目录的 `.data`。
    @discardableResult
    private func copyIntoModels(_ source: URL, companions: [URL] = []) async throws -> String {
        let needsScope = source.startAccessingSecurityScopedResource()
        defer {
            if needsScope { source.stopAccessingSecurityScopedResource() }
        }
        let canonical = ONNXModelFiles.canonicalName(for: source)
        let target = importDestination(for: source, canonical: canonical, companions: companions)
        let fileName = target.fileName
        let destination = target.destination
        if (destination.deletingLastPathComponent().standardizedFileURL.path
            != Self.modelsDirectory.standardizedFileURL.path) {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
        }

        try await Task.detached(priority: .userInitiated) {
            try ONNXModelFiles.installCompanions(for: source, beside: destination, selected: companions)
            try ONNXModelFiles.install(source, at: destination)
        }.value

        // 落地后立刻体检：坏文件不写槽位，也不留在 Models/ 里被下次扫描又捡回来。
        if let problem = ONNXModelFiles.validate(destination) {
            try? FileManager.default.removeItem(at: destination)
            throw VLError(problem)
        }
        return fileName
    }

    /// 真正导入之前，先把外部权重搬进沙盒；返回仍缺失的文件名。
    /// 用户没勾选 .data 时，同目录的兄弟文件在 iOS 安全作用域下通常读不到，
    /// 这时由调用方弹窗让用户补选，而不是静默降级。
    func prepareExternalData(for source: URL, selected: [URL], names: [String]) async throws -> [String] {
        let needsScope = source.startAccessingSecurityScopedResource()
        defer {
            if needsScope { source.stopAccessingSecurityScopedResource() }
        }
        let canonical = ONNXModelFiles.canonicalName(for: source)
        let target = importDestination(for: source, canonical: canonical, companions: selected)
        let destination = target.destination
        let directory = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try await Task.detached(priority: .userInitiated) {
            try ONNXModelFiles.installCompanions(for: source, beside: destination, selected: selected, names: names)
        }.value
        return names.filter { name in
            !FileManager.default.isReadableFile(atPath: directory.appendingPathComponent(name).path)
        }
    }

    func importFile(from source: URL, into slot: ModelSlot, companions: [URL] = [],
                    scheme: MoireScheme? = nil,
                    targetScheme: RecognizeScheme? = nil) async throws {
        let fileName = try await copyIntoModels(source, companions: companions)
        switch slot {
        case .docaligner:
            docalignerName = fileName
            defaults.set(fileName, forKey: docalignerKey)
            recordHistory(fileName, key: historyKey(for: slot))
        case .mlsd:
            mlsdName = fileName
            defaults.set(fileName, forKey: mlsdKey)
            recordHistory(fileName, key: historyKey(for: slot))
        case .demoire:
            // 按文件后缀落到对应方案槽位；同时把当前方案切到它，避免「选了文件但方案没切」。
            let resolved = scheme ?? (fileName.lowercased().hasSuffix(".onnx") ? .onnx : .coreML)
            switch resolved {
            case .coreML:
                demoireName = fileName
                defaults.set(fileName, forKey: demoireKey)
            case .onnx:
                demoireOnnxName = fileName
                defaults.set(fileName, forKey: demoireOnnxKey)
            }
            setDemoireScheme(resolved)
            recordHistory(fileName, key: historyKey(for: slot, scheme: resolved))
        case .orientation:
            orientationName = fileName
            defaults.set(fileName, forKey: orientationKey)
            recordHistory(fileName, key: historyKey(for: slot))
        case .uvdoc:
            uvdocName = fileName
            defaults.set(fileName, forKey: uvdocKey)
            recordHistory(fileName, key: historyKey(for: slot))
        case .docres:
            docresName = fileName
            defaults.set(fileName, forKey: docresKey)
            recordHistory(fileName, key: historyKey(for: slot))
        case .layout:
            setRecognizeName(fileName, scheme: targetScheme ?? recognizeScheme, role: .layout)
        case .vlm:
            let scheme = targetScheme ?? recognizeScheme
            setRecognizeName(fileName, scheme: scheme, role: .vlm)
            autoDetectMMProj(scheme: scheme)
        case .translation:
            translationName = fileName
            defaults.set(fileName, forKey: translationKey)
            recordHistory(fileName, key: historyKey(for: slot))
        default:
            setOCRName(fileName, for: slot)
        }
    }

    /// 传统 OCR 线槽位的唯一写入口（持久化 key 统一为 `models.ocr.<slot>`）。
    private func setOCRName(_ name: String?, for slot: ModelSlot) {
        guard slot.line == .ocr else { return }
        if let name {
            ocrModelNames[slot] = name
            defaults.set(name, forKey: ocrKey(slot))
            recordHistory(name, key: historyKey(for: slot))
        } else {
            ocrModelNames[slot] = nil
            defaults.removeObject(forKey: ocrKey(slot))
        }
    }

    /// 视觉投影器是独立文件（*-mmproj.gguf），优先自动在同目录找，找不到再手动选。
    ///
    /// 同目录里可能同时躺着四套模型（paddle / dots / surya / nuqta），
    /// 因此**必须按族前缀配对**（`mmproj-dots.ocr` ↔ `dots.ocr`、`nuqta-ocr-4b-mmproj` ↔
    /// `nuqta-ocr-4b`），不能取「目录里第一个 mmproj」—— 那会把投影器配错，
    /// 表现为「视觉投影器加载失败」或输出乱码。
    func autoDetectMMProj(scheme: RecognizeScheme) {
        guard let vlm = url(scheme: scheme, role: .vlm) else { return }
        let token = scheme.familyToken
        let vlmStem = vlm.deletingPathExtension().lastPathComponent.lowercased()
        let directories = [vlm.deletingLastPathComponent(), Self.modelsDirectory]
        var seen = Set<String>()
        var mmprojs: [URL] = []
        for directory in directories {
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            for file in files where !seen.contains(file.path) {
                let lower = file.lastPathComponent.lowercased()
                if lower.hasSuffix(".gguf") && (lower.contains("mmproj") || lower.contains("mm_proj")) {
                    seen.insert(file.path)
                    mmprojs.append(file)
                }
            }
        }
        let others = ["dots", "surya", "nuqta", "paddle"]
        // 同一族有多个版本（例如原版 / SFT）时，优先匹配主权重同名的投影器。
        let exact = mmprojs.first { file in
            let lower = file.lastPathComponent.lowercased()
            return lower == "\(vlmStem)-mmproj.gguf" || lower.hasPrefix(vlmStem + "-")
        }
        let match = exact ?? mmprojs.first { file in
            let lower = file.lastPathComponent.lowercased()
            if let token { return lower.contains(token) }
            // 无族标记（PaddleOCR-VL 的投影器常叫 `mmproj-…-f16.gguf`）：避开别的族。
            return !others.contains { lower.contains($0) }
        } ?? mmprojs.first
        guard let match else { return }
        let name = relativeModelName(for: match)
        setRecognizeName(name, scheme: scheme, role: .mmproj)
    }

    /// 把 Models/ 内的 URL 转回槽位保存的引用名（子目录模型保留相对路径）。
    private func relativeModelName(for url: URL) -> String {
        let root = Self.modelsDirectory.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        if path.hasPrefix(root + "/") {
            return String(path.dropFirst(root.count + 1))
        }
        return url.lastPathComponent
    }

    /// 手动选择某个方案的视觉投影器。
    func selectMMProj(from source: URL, scheme: RecognizeScheme) async throws {
        let fileName = try await copyIntoModels(source)
        setRecognizeName(fileName, scheme: scheme, role: .mmproj)
    }

    /// 某个方案的模型文件导入（layout / vlm / mmproj 共用一条路径）。
    func importRecognizeFile(from source: URL, scheme: RecognizeScheme,
                             role: RecognizeModelRole) async throws {
        let fileName = try await copyIntoModels(source)
        setRecognizeName(fileName, scheme: scheme, role: role)
        if role == .vlm { autoDetectMMProj(scheme: scheme) }
    }

    func clearRecognizeModel(scheme: RecognizeScheme, role: RecognizeModelRole) {
        setRecognizeName(nil, scheme: scheme, role: role)
        // OCR 模型与投影器成对：清掉主模型时投影器一并清掉，避免下次装载配错。
        if role == .vlm { setRecognizeName(nil, scheme: scheme, role: .mmproj) }
    }

    /// 方案槽位的唯一写入口（持久化 key 统一为 `models.<scheme>.<role>`）。
    private func setRecognizeName(_ name: String?, scheme: RecognizeScheme,
                                  role: RecognizeModelRole) {
        let key = RecognizeModelKey(scheme: scheme, role: role)
        if let name {
            recognizeModels[key] = name
            defaults.set(name, forKey: recognizeKey(scheme, role))
            recordHistory(name, key: historyKey(scheme: scheme, role: role))
        } else {
            recognizeModels[key] = nil
            defaults.removeObject(forKey: recognizeKey(scheme, role))
        }
    }

    func clear(slot: ModelSlot) {
        switch slot {
        case .docaligner:
            docalignerName = nil
            defaults.removeObject(forKey: docalignerKey)
        case .mlsd:
            mlsdName = nil
            defaults.removeObject(forKey: mlsdKey)
        case .demoire:
            switch demoireScheme {
            case .coreML:
                demoireName = nil
                defaults.removeObject(forKey: demoireKey)
            case .onnx:
                demoireOnnxName = nil
                defaults.removeObject(forKey: demoireOnnxKey)
            }
        case .orientation:
            orientationName = nil
            defaults.removeObject(forKey: orientationKey)
        case .uvdoc:
            uvdocName = nil
            defaults.removeObject(forKey: uvdocKey)
        case .docres:
            docresName = nil
            defaults.removeObject(forKey: docresKey)
        case .layout:
            setRecognizeName(nil, scheme: recognizeScheme, role: .layout)
        case .vlm:
            setRecognizeName(nil, scheme: recognizeScheme, role: .vlm)
            setRecognizeName(nil, scheme: recognizeScheme, role: .mmproj)
        case .translation:
            translationName = nil
            defaults.removeObject(forKey: translationKey)
        default:
            setOCRName(nil, for: slot)
        }
    }

    private func url(for name: String) -> URL? {
        let candidate = Self.modelsDirectory.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    private func clearMissingFiles() {
        if let name = docalignerName, url(for: name) == nil { docalignerName = nil }
        if let name = mlsdName, url(for: name) == nil { mlsdName = nil }
        if let name = demoireName, url(for: name) == nil { demoireName = nil }
        if let name = demoireOnnxName, url(for: name) == nil { demoireOnnxName = nil }
        if let name = orientationName, url(for: name) == nil { orientationName = nil }
        if let name = uvdocName, url(for: name) == nil { uvdocName = nil }
        if let name = docresName, url(for: name) == nil { docresName = nil }
        for (key, name) in recognizeModels where url(for: name) == nil {
            recognizeModels[key] = nil
        }
        if let name = translationName, url(for: name) == nil { translationName = nil }
        for slot in ModelSlot.allCases where slot.line == .ocr {
            if let name = ocrModelNames[slot], url(for: name) == nil { ocrModelNames[slot] = nil }
        }
    }

    /// Windows + iTunes 文件共享只能把文件放进 Documents 根目录（不能建子目录），
    /// 所以启动时/手动扫描时把根目录里的 .onnx / .gguf 收进 Models/，并自动填槽。
    func rescanLooseModels() {
        let manager = FileManager.default
        guard let documents = manager.urls(for: .documentDirectory, in: .userDomainMask).first,
              let items = try? manager.contentsOfDirectory(at: documents, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return
        }

        for item in items {
            let isDirectory = (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            let ext = item.pathExtension.lowercased()
            // `.mlpackage` 是文件夹形式的 Core ML 模型包，其余目录（相册导出等）一律跳过。
            guard !isDirectory || ext == "mlpackage" else { continue }
            // .txt 只收识别字符表（ppocr_keys_v1.txt / ppocrv5_dict.txt），不扫无关文本。
            let lower = item.lastPathComponent.lowercased()
            let isRecDictFile = ext == "txt"
                && (lower.contains("dict") || lower.contains("keys") || lower.contains("ppocr"))
            // PaddleX 官方导出（PaddlePP-DocLayoutV4_onnx）没有扩展名，按文件头认出后补 .onnx，
            // 否则 iTunes 文件共享拖进来的 V4 版面模型会被这里直接跳过。
            let onnxWithoutExtension = ONNXModelFiles.looksLikeOnnx(item)
            guard ext == "onnx" || ext == "gguf" || ext == "mlpackage" || isRecDictFile
                || onnxWithoutExtension else { continue }
            let name = ONNXModelFiles.canonicalName(for: item)
            let destination = Self.modelsDirectory.appendingPathComponent(name)
            // 同名模型已在库中时不覆盖：其它预设可能正引用它，保持引用稳定。
            if manager.fileExists(atPath: destination.path) { continue }
            do {
                try ONNXModelFiles.installCompanions(for: item, beside: destination)
                // 统一走 install：它会在落地后校验字节数（半截文件当场拒绝，
                // 不会静默变成一个装载时才炸的坏槽位）。
                try ONNXModelFiles.install(item, at: destination)
            } catch {
                VLOCRLogging.note("模型收纳失败：\(item.lastPathComponent)，\(error.localizedDescription)", level: .warn)
            }
        }

        let models = (try? manager.contentsOfDirectory(at: Self.modelsDirectory, includingPropertiesForKeys: nil)) ?? []

        // 多个 .onnx 槽位按文件名区分（命名不规范时用户可在设置页手动指定）。
        // 先体检再参与自动归位：坏文件（半截 / 0 字节 / 改了扩展名的 pdmodel）不填槽，
        // 否则它会在装载时变成一句没法行动的「Protobuf parsing failed」。
        let onnxFiles = models.filter {
            $0.pathExtension.lowercased() == "onnx" || ONNXModelFiles.looksLikeOnnx($0)
        }.filter { file in
            guard let problem = ONNXModelFiles.validate(file) else { return true }
            VLOCRLogging.note("模型文件不可用，已跳过自动归位：\(problem)", level: .warn)
            return false
        }
        let nameOf = { (url: URL) -> String in url.lastPathComponent.lowercased() }
        let isOrientation = { (u: URL) -> Bool in
            let n = nameOf(u)
            return n.contains("doc_ori") || n.contains("docori") || n.contains("orientation") || n.contains("doc-ori")
        }
        let isDocAligner = { (u: URL) -> Bool in
            let n = nameOf(u)
            return n.contains("docaligner") || n.contains("docalign")
        }
        // M-LSD 的官方文件名是 `M-LSD_320_large_fp32.onnx`，统一按 "mlsd" 认。
        let isMlsd = { (u: URL) -> Bool in nameOf(u).contains("mlsd") }
        let isUVDoc = { (u: URL) -> Bool in nameOf(u).contains("uvdoc") }
        let isDocRes = { (u: URL) -> Bool in nameOf(u).contains("docres") }
        // 去摩尔纹的模型包通常叫 `MZNet_S_UHDM.mlpackage` / `*-moire.mlpackage`。
        let isDemoire = { (u: URL) -> Bool in
            let n = nameOf(u)
            return n.contains("moire") || n.contains("mznet") || n.contains("demoire")
        }
        let isSeal = { (u: URL) -> Bool in nameOf(u).contains("seal") }
        let isTable = { (u: URL) -> Bool in
            let n = nameOf(u)
            return n.contains("table") || n.contains("slanet")
        }
        let isFormula = { (u: URL) -> Bool in
            let n = nameOf(u)
            return n.contains("formula") || n.contains("unimer")
        }
        let isChart = { (u: URL) -> Bool in nameOf(u).contains("chart") }
        let isLayoutModel = { (u: URL) -> Bool in nameOf(u).contains("layout") }
        let isV4LayoutModel = { (u: URL) -> Bool in ONNXModelFiles.isDocLayoutV4(nameOf(u)) }
        // 传统 OCR 线的检测 / 识别模型：排除掉上面所有专有名词之后才按 det / rec 认。
        // 判定顺序即优先级，否则 `PP-OCRv5_server_det.onnx` 会被「其余 onnx 归版面」的兜底抢走。
        let isOCRDet = { (u: URL) -> Bool in
            let n = nameOf(u)
            return !isDocAligner(u) && !isMlsd(u) && !isOrientation(u) && !isUVDoc(u) && !isDocRes(u)
                && !isDemoire(u) && !isSeal(u) && !isTable(u) && !isFormula(u) && !isChart(u)
                && !isLayoutModel(u) && n.contains("det")
        }
        let isOCRRec = { (u: URL) -> Bool in
            let n = nameOf(u)
            return !isDocAligner(u) && !isMlsd(u) && !isOrientation(u) && !isUVDoc(u) && !isDocRes(u)
                && !isDemoire(u) && !isSeal(u) && !isTable(u) && !isFormula(u) && !isChart(u)
                && !isLayoutModel(u) && n.contains("rec")
        }
        let isFallbackLayout = { (u: URL) -> Bool in
            !isOrientation(u) && !isDocAligner(u) && !isMlsd(u) && !isUVDoc(u) && !isDocRes(u)
                && !isDemoire(u) && !isSeal(u) && !isTable(u) && !isFormula(u) && !isChart(u)
                && !isOCRDet(u) && !isOCRRec(u) && !isLayoutModel(u)
        }

        if docalignerName == nil, let f = onnxFiles.first(where: isDocAligner) {
            docalignerName = f.lastPathComponent; defaults.set(f.lastPathComponent, forKey: docalignerKey)
        }
        if mlsdName == nil, let f = onnxFiles.first(where: isMlsd) {
            mlsdName = f.lastPathComponent; defaults.set(f.lastPathComponent, forKey: mlsdKey)
        }
        if orientationName == nil, let f = onnxFiles.first(where: isOrientation) {
            orientationName = f.lastPathComponent; defaults.set(f.lastPathComponent, forKey: orientationKey)
        }
        if uvdocName == nil, let f = onnxFiles.first(where: isUVDoc) {
            uvdocName = f.lastPathComponent; defaults.set(f.lastPathComponent, forKey: uvdocKey)
        }
        if docresName == nil, let f = onnxFiles.first(where: isDocRes) {
            docresName = f.lastPathComponent; defaults.set(f.lastPathComponent, forKey: docresKey)
        }
        // 去摩尔纹的 ONNX 方案：文件通常叫 `MZNet_S_UHDM.onnx` / `*-moire.onnx`。
        if demoireOnnxName == nil, let f = onnxFiles.first(where: isDemoire) {
            demoireOnnxName = f.lastPathComponent
            defaults.set(f.lastPathComponent, forKey: demoireOnnxKey)
        }
        // 去摩尔纹是 Core ML 模型包（目录），不参与上面的 .onnx 归位。
        let mlpackages = models.filter { $0.pathExtension.lowercased() == "mlpackage" }
        if demoireName == nil, let f = mlpackages.first(where: isDemoire) {
            demoireName = f.lastPathComponent; defaults.set(f.lastPathComponent, forKey: demoireKey)
        }
        // 版面模型：只为**尚未配置**的 VL 方案补默认值；已经配置过的方案保持原引用，
        // 避免配置/升级某个预设时把其它预设的版面模型一起改掉。
        let preferredLayout = onnxFiles.first(where: isV4LayoutModel)
            ?? onnxFiles.first(where: isLayoutModel)
        for scheme in RecognizeScheme.allCases where scheme.isVLLine {
            if fileName(scheme: scheme, role: .layout) == nil,
               let f = preferredLayout {
                setRecognizeName(relativeModelName(for: f), scheme: scheme, role: .layout)
            }
        }
        if fileName(scheme: .vl, role: .layout) == nil,
           let f = onnxFiles.first(where: isFallbackLayout) {
            setRecognizeName(relativeModelName(for: f), scheme: .vl, role: .layout)
        }

        // 传统 OCR 线：版面模型与 VL 线可以共用同一份权重（都是 PP-DocLayout）。
        let ocrAssignments: [(ModelSlot, (URL) -> Bool)] = [
            (.ocrLayout, isLayoutModel),
            (.ocrSeal, isSeal),
            (.ocrTable, isTable),
            (.ocrFormula, isFormula),
            (.ocrChart, isChart),
            (.ocrDet, isOCRDet),
            (.ocrRec, isOCRRec),
        ]
        for (slot, matches) in ocrAssignments where ocrModelNames[slot] == nil {
            guard let file = onnxFiles.first(where: matches) else { continue }
            setOCRName(file.lastPathComponent, for: slot)
        }

        // 识别字符表：与识别模型配套的 .txt（ppocr_keys_v1.txt / ppocrv5_dict.txt）。
        let textFiles = models.filter { $0.pathExtension.lowercased() == "txt" }.filter { file in
            guard let problem = ONNXModelFiles.validate(file) else { return true }
            VLOCRLogging.note("模型文件不可用，已跳过自动归位：\(problem)", level: .warn)
            return false
        }
        if ocrModelNames[.ocrRecDict] == nil,
           let file = textFiles.first(where: { url in
               let n = nameOf(url)
               return n.contains("dict") || n.contains("keys") || n.contains("ppocr")
           }) {
            setOCRName(file.lastPathComponent, for: .ocrRecDict)
        }

        let ggufs = models.filter { $0.pathExtension.lowercased() == "gguf" }
        let isMMProj = { (u: URL) -> Bool in nameOf(u).contains("mmproj") }
        let isTranslation = { (u: URL) -> Bool in
            let n = nameOf(u)
            return n.contains("translate") || n.contains("translation")
                || n.contains("opus-mt") || n.contains("nllb")
                || n.hasPrefix("mt-") || n.contains("-mt-")
                // Hy-MT2 / Hy-MT3 的官方权重名形如 `Hy-MT3-1.8B-Q8_0.gguf`。
                || n.contains("hy-mt")
        }

        if translationName == nil,
           let f = ggufs.first(where: { isTranslation($0) && !isMMProj($0) }) {
            translationName = f.lastPathComponent; defaults.set(f.lastPathComponent, forKey: translationKey)
        }
        // 每个 VL 方案按文件名族标记自动归位（dots / surya / nuqta / paddle）；
        // 同一族有多个尺寸（nuqta 0.8B / 4B）时先到先得，用户可在模型文件页改选。
        for scheme in RecognizeScheme.allCases where scheme.isVLLine {
            if fileName(scheme: scheme, role: .vlm) == nil,
               let f = ggufs.first(where: { file in
                   guard !isMMProj(file) && !isTranslation(file) else { return false }
                   let lower = nameOf(file)
                   guard let token = scheme.familyToken else { return true }
                   return lower.contains(token)
               }) {
                setRecognizeName(f.lastPathComponent, scheme: scheme, role: .vlm)
            }
            if fileName(scheme: scheme, role: .mmproj) == nil {
                autoDetectMMProj(scheme: scheme)
            }
        }
        seedHistoryWithCurrentModels()
    }

    /// 旧版 `model.*` / `engine.*` key 一次性迁移到 `models.*` / `engine.vlm.*`。
    private func migrateLegacyKeysIfNeeded() {
        for pair in Self.legacyKeys {
            guard defaults.object(forKey: pair.new) == nil,
                  let value = defaults.object(forKey: pair.old) else { continue }
            defaults.set(value, forKey: pair.new)
            defaults.removeObject(forKey: pair.old)
        }
    }
}

// MARK: - 引擎装配

/// 阶段二 · **VL 线**（版面分析 + 视觉语言模型）的常驻宿主：引擎只创建一次并缓存
/// （对应后端「模型常驻、绝不在请求里实例化」）。
///
/// 阶段二还有另一条线（传统 OCR，见 `OCRRecognizeHost`）：两者各占一个槽位但**互斥驻留**，
/// `ModelStageDirector.pipeline()` 按「识别方案」二选一，装载前先卸掉另一条。
/// 本类只负责「按当前配置把这一条线装起来」，互斥与失效都交给导演，
/// 业务代码通过 `stages.pipeline()` 取用，不直接调用这里的 `load` / `release`。
@MainActor
final class EngineHost: ObservableObject {

    /// 本宿主负责的槽位：阶段二 · VL 线（与 `.ocrRecognize` 并列，但互斥驻留）。
    let stage = ModelStage.recognize

    @Published private(set) var isLoading = false

    private var pipeline: VLPipeline?
    /// 装载时用的签名；与当前配置对不上就是「已过期」，需要重装。
    private var loadedSignature = ""

    var isStageTwoLoaded: Bool { pipeline != nil }

    /// 阶段二装载（幂等）：签名未变时直接复用已常驻的引擎。
    ///
    /// 装载要几秒，这期间用户可能在设置里换了文件；返回后必须重算签名，
    /// 对不上就丢弃刚装好的引擎重装，否则常驻的是旧权重而签名却是旧的。
    func load(store: ModelStore) async throws -> VLPipeline {
        var attempt = 0
        while true {
            let current = signature(for: store)
            if let pipeline, current == loadedSignature {
                return pipeline
            }
            // 配置变了：先卸旧的再装新的，避免两套权重同时在内存里（8 GB 机型的硬约束）。
            if pipeline != nil { await release() }

            let scheme = store.recognizeScheme
            guard scheme.isVLLine else {
                throw VLError("当前识别方案不是 VL 线。")
            }
            let config = store.config(for: scheme)
            let skipLayout = scheme.supportsSkipLayout && config.skipLayout
            let remote = scheme.supportsRemote && store.mode == .remote

            // 版面模型：Paddle VL 必需；新增三族可选（没配 / 跳过 → 整页一次生成）。
            var layoutURL: URL?
            if !skipLayout, let url = store.url(scheme: scheme, role: .layout) {
                if VLOCREngine.layoutEngineAvailable() {
                    layoutURL = url
                } else if scheme.layoutRequired {
                    throw VLError("当前构建未链接 onnxruntime.xcframework，无法进行版面分析。请先运行 scripts/bootstrap.sh。")
                } else {
                    VLOCRLogging.note("版面引擎不可用，本次按整页模式识别", level: .warn)
                }
            }
            if scheme.layoutRequired && !skipLayout && layoutURL == nil {
                throw VLError("请先在「设置 → 模型文件」里选择版面分析模型。")
            }

            let localVlm = !remote
            if localVlm {
                guard store.url(scheme: scheme, role: .vlm) != nil,
                      store.url(scheme: scheme, role: .mmproj) != nil else {
                    throw VLError("请先在「设置 → 模型文件」里选择 OCR 模型与视觉投影器。")
                }
                guard VLOCREngine.localVlmAvailable() else {
                    throw VLError("当前构建未链接 llama.xcframework（含 libmtmd）。请先运行 scripts/bootstrap.sh，或改用远程服务模式。")
                }
            }

            // 装载前先体检：坏文件在这里就说清楚「哪个文件、多大、为什么不对」，
            // 别让 ORT 只回一句 Protobuf 解析失败。
            let checked: [(String, URL?)] = [
                ("版面分析", layoutURL),
                ("OCR", localVlm ? store.url(scheme: scheme, role: .vlm) : nil),
                ("视觉投影器", localVlm ? store.url(scheme: scheme, role: .mmproj) : nil),
            ]
            for (title, url) in checked {
                guard let url, let problem = ONNXModelFiles.validate(url) else { continue }
                throw VLError("\(title)模型不可用：\(problem)")
            }

            isLoading = true
            defer { isLoading = false }

            let preparedLayout = try layoutURL.map { try ONNXModelFiles.prepareForLoading($0) }
            let vlmPath = localVlm ? store.url(scheme: scheme, role: .vlm)?.path : nil
            let mmprojPath = localVlm ? store.url(scheme: scheme, role: .mmproj)?.path : nil
            let family = scheme.vlmFamily
            let maxNewTokens = config.maxNewTokens
            let engine = try await Task.detached(priority: .userInitiated) {
                try VLOCREngine(layoutPath: preparedLayout,
                                orientationPath: nil,
                                vlmPath: vlmPath,
                                mmprojPath: mmprojPath,
                                vlmFamily: family,
                                maxNewTokens: maxNewTokens,
                                skipLayout: skipLayout)
            }.value

            if remote {
                guard let url = URL(string: store.remoteBaseURL) else {
                    throw VLError("远程服务地址无效。")
                }
                _ = try engine.useRemoteService(baseURL: url, model: "PaddleOCR-VL")
            }

            if signature(for: store) != current {
                await Task.detached(priority: .utility) { _ = engine }.value
                attempt += 1
                if attempt >= 2 { throw VLError("模型配置在加载过程中发生变化，请重试。") }
                continue
            }

            let layoutNote = layoutURL == nil ? "整页一次生成" : "版面使用已选 ONNX"
            VLOCRLogging.note("平台：\(scheme.title) · \(layoutNote)，OCR 使用\(localVlm ? "设备内模型与视觉投影器" : "远程服务")")
            let created = VLPipeline(engine: engine)
            pipeline = created
            loadedSignature = current
            return created
        }
    }

    /// 释放阶段二：把引擎交给后台线程析构（llama.cpp 释放 0.9B 权重不便宜）。
    func release() async {
        guard let dropped = pipeline else { return }
        pipeline = nil
        loadedSignature = ""
        VLOCRLogging.note("模型：\(stage.title) · 卸载（版面 + OCR）")
        await Task.detached(priority: .utility) { _ = dropped }.value
    }

    /// 已常驻的引擎是否仍对应当前配置（设置页换了模型 / 运行方式就过期）。
    func isUpToDate(store: ModelStore) -> Bool {
        guard pipeline != nil else { return true }
        return loadedSignature == signature(for: store)
    }

    /// 阶段二（VL 线）这次要加载什么：方案 + 族 + 参数 + 文件指纹 + 运行方式。
    ///
    /// 换方案（Paddle VL ↔ dots ↔ nuqta ↔ surya）必须重装引擎：对话包装、
    /// 提示词、解析器都不同，用旧引擎跑新方案会静默输出垃圾。
    private func signature(for store: ModelStore) -> String {
        let scheme = store.recognizeScheme
        let config = store.config(for: scheme)
        let skip = scheme.supportsSkipLayout && config.skipLayout
        return [
            scheme.rawValue,
            String(scheme.vlmFamily),
            String(config.maxNewTokens),
            skip ? "skip-layout" : "layout",
            ModelFileSignature.of(path: store.url(scheme: scheme, role: .layout)?.path),
            ModelFileSignature.of(path: store.url(scheme: scheme, role: .vlm)?.path),
            ModelFileSignature.of(path: store.url(scheme: scheme, role: .mmproj)?.path),
            store.mode.rawValue,
            store.remoteBaseURL,
        ].joined(separator: "|")
    }
}
