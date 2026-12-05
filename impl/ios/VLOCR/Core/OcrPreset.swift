//
//  OcrPreset.swift
//  传统（classic）OCR 预设的参数：与 VL 预设并列的第二套「识别方案」。
//
//  字段与 PP-StructureV3 产线 `pipeline.predict(...)` 的同名参数一一对应，
//  端上只暴露**会影响识别流程**的那几项；模型 I/O 与后处理规则在 impl/shard 里，
//  这里不重复定义任何阈值语义（只负责取值与持久化）。
//

import Foundation

/// 预设信息。名字与版本只在端上做展示，规则本体在共享核心 `impl/shard`。
enum OcrPresetInfo {
    static let name = "传统 OCR 通用文档解析"
    static let version = "1.0"
    static let pipelineVersion = "PP-StructureV3"
}

/// 版面框合并方式（官方 `layout_merge_bboxes_mode`）。
enum LayoutMergeMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case large
    case small
    case union

    var id: String { rawValue }

    var title: String {
        switch self {
        case .large: return "大框优先"
        case .small: return "小框优先"
        case .union: return "取并集"
        }
    }

    var detail: String {
        switch self {
        case .large: return "正文大框会吸收落在它里面的小框，适合单栏文献。"
        case .small: return "优先保留小框，表格、图注不会被正文吞掉。"
        case .union: return "按重叠面积取归属，版面较乱时更稳。"
        }
    }

    var code: Int32 {
        switch self {
        case .large: return 0
        case .small: return 1
        case .union: return 2
        }
    }
}

/// 文本检测的限长策略（官方 `text_det_limit_type`）。
enum TextDetLimitType: String, CaseIterable, Identifiable, Codable, Sendable {
    case min
    case max

    var id: String { rawValue }

    var title: String {
        switch self {
        case .min: return "短边不小于"
        case .max: return "长边不大于"
        }
    }

    var detail: String {
        switch self {
        case .min: return "小图放大到目标边长，小字更容易检出；耗时随图片变大。"
        case .max: return "大图压到目标边长，省内存；过小的字可能漏检。"
        }
    }

    var code: Int32 {
        switch self {
        case .min: return 0
        case .max: return 1
        }
    }
}

/// 传统 OCR 预设的全部参数。
struct OcrPreset: Codable, Equatable, Sendable {

    // MARK: 版面区域检测（可选）

    var useLayoutDetection: Bool = true
    /// 区域置信度阈值（官方 `layout_threshold`）。
    var layoutThreshold: Double = 0.35
    var layoutMergeMode: LayoutMergeMode = .large
    /// 区域框外扩比例（官方 `layout_unclip_ratio`）。
    var layoutUnclipRatio: Double = 1.0
    /// 同/异类框去重（官方 `layout_nms`）。
    var layoutNMS: Bool = true

    // MARK: 文本检测（必须）

    /// 检测限长边长（官方 `text_det_limit_side_len`）。
    var detLimitSideLen: Int = 736
    var detLimitType: TextDetLimitType = .min
    /// 二值化阈值（官方 `text_det_thresh`）。
    var detThresh: Double = 0.3
    /// 框置信度阈值（官方 `text_det_box_thresh`）。
    var detBoxThresh: Double = 0.6
    /// 框外扩比例（官方 `text_det_unclip_ratio`）。
    var detUnclipRatio: Double = 1.5
    /// 膨胀一次把断裂笔画连起来（官方 `text_det_use_dilation`）。
    var detUseDilation: Bool = false

    // MARK: 文本识别（必须）

    /// 识别批大小（官方 `text_rec_batch_size`）。端上逐行串行推理，字段只为与官方参数对齐，
    /// 界面上不提供控件（不做一个不起作用的开关）。
    var recBatchSize: Int = 6
    /// 行置信度下限（官方 `text_rec_score_thresh`），低于它的行仍保留但标记为低置信。
    var recScoreThresh: Double = 0.0

    // MARK: 可选模块

    var useTableRecognition: Bool = false
    var useFormulaRecognition: Bool = false
    var useSealRecognition: Bool = false
    var useChartRecognition: Bool = false

    /// 可选枚举取值集合（Picker 用）。
    static let detSideLengths = [640, 736, 960, 1280]

    /// 摘要文案：预设流程页展示「这一页会怎么跑」。
    var summary: String {
        var parts: [String] = []
        parts.append(useLayoutDetection ? "版面区域检测" : "整页文本行")
        parts.append("检测限长 \(detLimitSideLen)")
        var extras: [String] = []
        if useSealRecognition { extras.append("印章") }
        if useTableRecognition { extras.append("表格") }
        if useFormulaRecognition { extras.append("公式") }
        if useChartRecognition { extras.append("图表") }
        if !extras.isEmpty { parts.append("可选：" + extras.joined(separator: "、")) }
        return parts.joined(separator: " · ")
    }
}
