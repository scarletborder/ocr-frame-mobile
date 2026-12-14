//
//  PresetView.swift
//  「预设流程」：把**当前识别方案**参与的模型按流水线顺序摊开，
//  缺失的必需模型标红，可选模型未配置标橙，开关关闭的标「跳过」。
//
//  最后一段是「模型列表」：逐项列出这一套预设参与的全部模型与它们的
//  装载 / 卸载时机 —— 端上内存按阶段互斥，用户需要知道「什么时候会占内存」。
//

import SwiftUI

struct PresetView: View {

    @EnvironmentObject private var store: ModelStore

    private enum StepState {
        case ready
        case optionalMissing
        case requiredMissing
        case skipped

        var icon: String {
            switch self {
            case .ready: return "checkmark.circle.fill"
            case .optionalMissing: return "minus.circle"
            case .requiredMissing: return "exclamationmark.triangle.fill"
            case .skipped: return "circle.slash"
            }
        }

        var color: Color {
            switch self {
            case .ready: return .green
            case .optionalMissing: return .orange
            case .requiredMissing: return .red
            case .skipped: return .secondary
            }
        }

        var label: String {
            switch self {
            case .ready: return "已配置"
            case .optionalMissing: return "可选，未配置"
            case .requiredMissing: return "缺失（必需）"
            case .skipped: return "跳过"
            }
        }
    }

    private struct Step: Identifiable {
        let id: String
        let title: String
        let model: String
        let state: StepState
        let detail: String
    }

    private var scheme: RecognizeScheme { store.recognizeScheme }

    /// 当前方案缺失的必需模型标题（传统 OCR 用槽位名，VL 方案用角色名）。
    private var missingRequiredTitles: [String] {
        if scheme == .ocr { return store.missingRequiredSlots(for: .ocr).map(\.title) }
        return store.missingRequiredRecognizeModels(for: scheme).map(\.title)
    }

    var body: some View {
        List {
            if !missingRequiredTitles.isEmpty {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("缺少必需模型").font(.subheadline.bold())
                            Text(missingRequiredTitles.joined(separator: "、")
                                 + "。请回到「设置 → 模型文件」手动选择。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section("预设") {
                LabeledContent("识别方案", value: scheme.title)
                switch scheme {
                case .vl:
                    LabeledContent("名称", value: "\(VLPreset.name) \(VLPreset.version)")
                    LabeledContent("产线版本", value: VLPreset.pipelineVersion)
                    LabeledContent("生成长度上限", value: store.maxNewTokens.title)
                    LabeledContent("运行方式", value: store.mode.title)
                case .dotsOCR, .nuqta, .suryaOCR:
                    LabeledContent("生成长度上限", value: store.maxNewTokens.title)
                    LabeledContent("版面分析", value: vlLayoutSummary)
                case .ocr:
                    LabeledContent("名称", value: "\(OcrPresetInfo.name) \(OcrPresetInfo.version)")
                    LabeledContent("产线版本", value: OcrPresetInfo.pipelineVersion)
                    LabeledContent("参数摘要", value: store.ocrPreset.summary)
                }
                LabeledContent("文档边缘检测", value: store.captureFrameMode.title)
            }

            Section("流程") {
                ForEach(steps) { step in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: step.state.icon)
                            .foregroundStyle(step.state.color)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(step.title).font(.subheadline.bold())
                                Spacer()
                                Text(step.state.label)
                                    .font(.caption2)
                                    .foregroundStyle(step.state.color)
                            }
                            Text(step.model)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if !step.detail.isEmpty {
                                Text(step.detail)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            Section {
                ForEach(stages) { row in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.title).font(.subheadline.bold())
                        Text("装载：" + row.load).font(.caption2).foregroundStyle(.secondary)
                        Text("卸载：" + row.unload).font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("阶段与驻留时机")
            } footer: {
                Text("共四个常驻槽位，两两互斥：阶段一、阶段二 VL 线、阶段二传统 OCR 线、阶段三。两条识别线各自独立配置，但按预设加载只有一条会进入识别阶段，另一条在切换方案时释放 —— 内存里永远只有一套模型。")
            }

            Section {
                ForEach(modelRows) { row in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: row.state.icon)
                            .foregroundStyle(row.state.color)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(row.title).font(.subheadline)
                                Spacer()
                                Text(row.stage).font(.caption2).foregroundStyle(.secondary)
                            }
                            Text(row.file)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Text(row.timing)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("模型列表")
            } footer: {
                Text("按当前识别方案列出参与的全部模型；标红的是缺失的必需项。")
            }
        }
        .navigationTitle("预设流程")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - 流程步骤

    private var steps: [Step] {
        var result: [Step] = []

        // 1. 拍摄 / 选图
        switch store.captureFrameMode {
        case .none:
            result.append(Step(id: "capture", title: "拍摄 / 选图", model: "整张照片",
                               state: .skipped, detail: "未启用文档边缘检测"))
        case .vision:
            result.append(Step(id: "capture", title: "拍摄 / 选图",
                               model: "VNDetectDocumentSegmentationRequest",
                               state: .ready, detail: "系统原生，无需模型文件"))
        case .docaligner, .mlsd:
            let slot = store.captureFrameMode.requiredSlot ?? .docaligner
            let has = store.hasFile(for: slot)
            let fallback = VLOCRScanEngine.lsdAvailable() ? "；2 秒无结果时用传统 LSD 兜底" : ""
            result.append(Step(id: "capture", title: "拍摄 / 选图",
                               model: store.fileName(for: slot) ?? slot.title,
                               state: has ? .ready : .optionalMissing,
                               detail: has
                                   ? "运行时校验，不可用时退回 Vision" + fallback
                                   : "未选择模型文件，将退回 Vision" + fallback))
        }

        // 2. 去除摩尔纹（可选，位于框图之后、方向分类之前）
        result.append(demoireStep)

        // 3-5. 几何与增强（可选，两条线共用）
        result.append(geometryStep(.orientation, title: "文本方向分类", enabled: store.orientationEnabled,
                                  detail: "未配置时跳过转正", configuredDetail: "整页按 0/90/180/270 纠正"))
        result.append(geometryStep(.uvdoc, title: "曲面展平", enabled: store.uvdocEnabled,
                                  detail: "未配置时跳过展平", configuredDetail: "把弯曲、褶皱的扫描页拉平"))
        result.append(optionalStep(.docres, title: "图像增强", detail: "未配置时使用系统滤镜",
                                   configuredDetail: "仅现代文档、重度模糊预设尝试运行"))

        switch scheme {
        case .vl, .dotsOCR, .nuqta, .suryaOCR:
            result.append(vlLayoutStep)
            if scheme.supportsRemote && store.mode == .remote {
                result.append(Step(id: "vlm", title: "OCR 识别", model: store.remoteBaseURL,
                                   state: .ready, detail: "远程服务"))
            } else {
                let hasVlm = store.vlmURL != nil
                let hasMmproj = store.mmprojURL != nil
                result.append(Step(id: "vlm", title: "OCR 识别",
                                   model: store.vlmName ?? "\(scheme.title) 模型",
                                   state: hasVlm ? .ready : .requiredMissing,
                                   detail: hasVlm ? "" : "缺少 OCR 模型，无法开始识别"))
                result.append(Step(id: "mmproj", title: "视觉投影器",
                                   model: store.mmprojName ?? "*-mmproj.gguf",
                                   state: hasMmproj ? .ready : .requiredMissing,
                                   detail: hasMmproj ? "与 OCR 模型成对使用" : "缺投影器无法加载视觉模型"))
            }
        case .ocr:
            result.append(ocrLayoutStep)
            result.append(requiredStep(.ocrDet, title: "文本检测", detail: "缺少时无法开始识别"))
            result.append(requiredStep(.ocrRec, title: "文本识别", detail: "缺少时无法开始识别"))
            result.append(requiredStep(.ocrRecDict, title: "识别字符表", detail: "识别模型必须配套字符表"))
            result.append(ocrModuleStep(.ocrTable, title: "表格结构识别", enabled: store.ocrPreset.useTableRecognition))
            result.append(ocrModuleStep(.ocrFormula, title: "公式识别", enabled: store.ocrPreset.useFormulaRecognition))
            result.append(ocrModuleStep(.ocrSeal, title: "印章文本检测", enabled: store.ocrPreset.useSealRecognition))
            result.append(ocrModuleStep(.ocrChart, title: "图表解析", enabled: store.ocrPreset.useChartRecognition))
        }

        // 翻译（第三阶段；与阶段二互斥驻留）
        let hasTranslation = store.hasFile(for: .translation)
        result.append(Step(id: ModelSlot.translation.rawValue, title: "翻译",
                           model: store.fileName(for: .translation) ?? "无",
                           state: hasTranslation ? .ready : .optionalMissing,
                           detail: hasTranslation
                               ? "目标语言：\(store.translationTargetLanguage.name)；识别与翻译不会同时驻留"
                               : "未选择翻译模型，仅输出原文"))

        return result
    }

    /// 去摩尔纹：可选步骤，开关关闭 / 未选模型都按「跳过」展示。
    private var demoireStep: Step {
        let has = store.hasFile(for: .demoire)
        if !store.demoireEnabled {
            return Step(id: ModelSlot.demoire.rawValue, title: "去除摩尔纹",
                        model: has ? (store.fileName(for: .demoire) ?? ModelSlot.demoire.title) : "未启用",
                        state: .skipped, detail: "开关未开启")
        }
        return Step(id: ModelSlot.demoire.rawValue, title: "去除摩尔纹",
                    model: store.fileName(for: .demoire) ?? ModelSlot.demoire.title,
                    state: has ? .ready : .optionalMissing,
                    detail: has
                        ? "\(store.demoireScheme.shortTitle) · 翻拍屏幕 / 印刷网点的高频条纹，在方向分类之前清掉"
                        : "未选择模型文件，本次跳过")
    }

    /// 方向分类 / 曲面展平：开关关闭时按「跳过」展示，与去摩尔纹同一口径。
    private func geometryStep(_ slot: ModelSlot, title: String, enabled: Bool,
                              detail: String, configuredDetail: String = "") -> Step {
        let has = store.hasFile(for: slot)
        if !enabled {
            return Step(id: slot.rawValue, title: title,
                        model: has ? (store.fileName(for: slot) ?? slot.title) : "未启用",
                        state: .skipped, detail: "开关未开启")
        }
        return Step(id: slot.rawValue, title: title,
                    model: store.fileName(for: slot) ?? slot.title,
                    state: has ? .ready : .optionalMissing,
                    detail: has ? configuredDetail : detail)
    }

    /// VL 方案的版面步骤：Paddle VL 必需；新增三族可跳过 / 不配（整页一次生成）。
    private var vlLayoutStep: Step {
        if scheme.supportsSkipLayout && store.skipLayout {
            return Step(id: "layout", title: "版面分析", model: "已跳过", state: .skipped,
                        detail: "整页一次生成；坐标由模型给出（nuqta 只有纯文本）")
        }
        let has = store.layoutURL != nil
        if !has && !scheme.layoutRequired {
            return Step(id: "layout", title: "版面分析", model: "未配置", state: .skipped,
                        detail: "整页一次生成；不占版面模型内存")
        }
        return Step(id: "layout", title: "版面分析",
                    model: store.layoutName ?? "PP-DocLayoutV4.onnx",
                    state: has ? .ready : .requiredMissing,
                    detail: has ? "逐块识别，坐标来自版面模型" : "缺少时无法开始识别")
    }

    private var vlLayoutSummary: String {
        if store.skipLayout { return "已跳过（整页一次生成）" }
        return store.layoutURL == nil ? "未配置（整页一次生成）" : "已配置（逐块识别）"
    }

    private var ocrLayoutStep: Step {
        guard store.ocrPreset.useLayoutDetection else {
            return Step(id: ModelSlot.ocrLayout.rawValue, title: "版面区域检测",
                        model: "已关闭", state: .skipped,
                        detail: "按整页文本行识别，文本行不带区域标签")
        }
        return optionalStep(.ocrLayout, title: "版面区域检测",
                            detail: "未配置时按整页文本行识别",
                            configuredDetail: "给文本行贴区域标签并决定阅读顺序")
    }

    private func ocrModuleStep(_ slot: ModelSlot, title: String, enabled: Bool) -> Step {
        let has = store.hasFile(for: slot)
        if !enabled {
            return Step(id: slot.rawValue, title: title,
                        model: has ? (store.fileName(for: slot) ?? slot.title) : "未启用",
                        state: .skipped, detail: "开关未开启")
        }
        if !has {
            return Step(id: slot.rawValue, title: title, model: slot.title,
                        state: .optionalMissing, detail: "已开启但未选择模型，本次跳过")
        }
        let note: String
        switch slot {
        case .ocrTable, .ocrFormula, .ocrChart:
            note = "子产线尚未实装：本页仍按文本行输出"
        default:
            note = ""
        }
        return Step(id: slot.rawValue, title: title,
                    model: store.fileName(for: slot) ?? slot.title,
                    state: .ready, detail: note)
    }

    private func optionalStep(_ slot: ModelSlot, title: String, detail: String,
                              configuredDetail: String = "") -> Step {
        let has = store.hasFile(for: slot)
        return Step(id: slot.rawValue, title: title,
                    model: store.fileName(for: slot) ?? slot.title,
                    state: has ? .ready : .optionalMissing,
                    detail: has ? configuredDetail : detail)
    }

    private func requiredStep(_ slot: ModelSlot, title: String, detail: String) -> Step {
        let has = store.hasFile(for: slot)
        return Step(id: slot.rawValue, title: title,
                    model: store.fileName(for: slot) ?? slot.title,
                    state: has ? .ready : .requiredMissing,
                    detail: has ? "" : detail)
    }

    // MARK: - 阶段与模型列表

    private struct StageRow: Identifiable {
        let id: String
        let title: String
        let load: String
        let unload: String
    }

    private var stages: [StageRow] {
        let vlCurrent = scheme.isVLLine
        return [
            StageRow(id: "scan", title: "阶段一 · 拍摄与图像处理",
                     load: "打开 App 时预热；进入扫描流程时按需装载（文档边缘检测 → 去摩尔纹 → 方向/展平 → 增强）",
                     unload: "采纳增强结果、切到识别或翻译、配置变更后按单元释放"),
            StageRow(id: "recognize",
                     title: "阶段二 · 版面与文字识别（VL 线 · \(scheme.isVLLine ? scheme.title : "未选中")）"
                         + (vlCurrent ? " · 当前方案" : ""),
                     load: vlCurrent
                         ? "识别队列开始时装载；队列中途恢复识别也走这里"
                         : "不会装载：当前方案是传统 OCR，本线已释放",
                     unload: "切到扫描 / 翻译 / 传统 OCR 线、改模型或参数、内存警告时释放"),
            StageRow(id: "ocrRecognize",
                     title: "阶段二 · 版面与文字识别（传统 OCR 识别）" + (vlCurrent ? "" : " · 当前方案"),
                     load: vlCurrent
                         ? "不会装载：当前方案是 VL 线，本线已释放"
                         : "识别队列开始时装载；队列中途恢复识别也走这里",
                     unload: "切到扫描 / 翻译 / VL 线、改模型或参数、内存警告时释放"),
            StageRow(id: "translate", title: "阶段三 · 翻译",
                     load: "翻译队列开始时装载",
                     unload: "切回识别 / 扫描、配置变更后自动释放"),
        ]
    }

    private struct ModelRow: Identifiable {
        let id: String
        let title: String
        let file: String
        let stage: String
        let state: StepState
        let timing: String
    }

    private var modelRows: [ModelRow] {
        var rows: [ModelRow] = []

        let stageOne = ModelSlot.allCases.filter { $0.stage == .scan }
        for slot in stageOne {
            let rowState: StepState
            if slot == .demoire && !store.demoireEnabled {
                rowState = .skipped
            } else if slot == .orientation && !store.orientationEnabled {
                rowState = .skipped
            } else if slot == .uvdoc && !store.uvdocEnabled {
                rowState = .skipped
            } else {
                rowState = store.hasFile(for: slot) ? .ready : .optionalMissing
            }
            rows.append(ModelRow(id: slot.rawValue,
                                 title: slot.title,
                                 file: store.fileName(for: slot) ?? "未选择",
                                 stage: "阶段一",
                                 state: rowState,
                                 timing: "扫描流程中按需装载；采纳后释放"))
        }

        if scheme == .ocr {
            for slot in ModelSlot.allCases where slot.line == .ocr {
                rows.append(ModelRow(id: slot.rawValue,
                                     title: slot.title,
                                     file: store.fileName(for: slot) ?? "未选择",
                                     stage: "阶段二",
                                     state: state(for: slot),
                                     timing: "识别队列开始时装载；切换方案或改配置后释放"))
            }
        } else {
            for role in RecognizeModelRole.allCases {
                rows.append(ModelRow(id: role.rawValue,
                                     title: role.title,
                                     file: store.fileName(scheme: scheme, role: role) ?? "未选择",
                                     stage: "阶段二 · \(scheme.title)",
                                     state: recognizeState(role),
                                     timing: "识别队列开始时装载；切换方案或改配置后释放"))
            }
        }

        rows.append(ModelRow(id: ModelSlot.translation.rawValue,
                             title: ModelSlot.translation.title,
                             file: store.fileName(for: .translation) ?? "未选择",
                             stage: "阶段三",
                             state: store.hasFile(for: .translation) ? .ready : .optionalMissing,
                             timing: "翻译队列开始时装载；与识别模型互斥"))
        return rows
    }

    private func state(for slot: ModelSlot) -> StepState {
        if store.hasFile(for: slot) { return .ready }
        return slot.isRequired ? .requiredMissing : .optionalMissing
    }

    private func recognizeState(_ role: RecognizeModelRole) -> StepState {
        if role == .layout {
            if scheme.supportsSkipLayout && store.skipLayout { return .skipped }
            if !scheme.layoutRequired && store.layoutURL == nil { return .skipped }
        }
        if store.hasFile(scheme: scheme, role: role) { return .ready }
        if role == .layout { return scheme.layoutRequired ? .requiredMissing : .optionalMissing }
        return .requiredMissing
    }
}

#Preview {
    NavigationStack {
        PresetView()
            .environmentObject(ModelStore())
    }
}
