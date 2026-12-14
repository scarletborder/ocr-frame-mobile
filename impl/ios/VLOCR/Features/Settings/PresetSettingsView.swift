//
//  PresetSettingsView.swift
//  「模型预设」二级页。自上而下固定为：
//    文档边缘检测 → 去除摩尔纹 → 文本方向分类 / 曲面展平 → 图像增强 → 识别方案 → 当前方案的预设参数 → 查看预设流程
//
//  「识别方案」是下拉框（Paddle VL / dots ocr / nuqta / surya ocr / 传统 OCR）：
//  只有被选中的方案会显示参数，其余方案的参数**仍然持久化**，切回来即恢复。
//

import SwiftUI

struct PresetSettingsView: View {

    @EnvironmentObject private var store: ModelStore
    @State private var showCoreMLUnavailable = false
    /// 点开「缺少必需模型」红行时展示的原因。
    @State private var activeIssue: SchemeIssue?

    var body: some View {
        List {
            captureSection
            moireSection
            geometrySection
            enhanceSection
            schemeSection
            presetSection
            flowSection
        }
        .navigationTitle("模型预设")
        .navigationBarTitleDisplayMode(.inline)
        .alert("设备不支持 Core ML 硬件加速", isPresented: $showCoreMLUnavailable) {
            Button("好", role: .cancel) {}
        }
        .alert(activeIssue?.title ?? "方案不可用",
               isPresented: Binding(get: { activeIssue != nil },
                                    set: { if !$0 { activeIssue = nil } }),
               presenting: activeIssue) { _ in
            Button("好", role: .cancel) { activeIssue = nil }
        } message: { issue in
            Text(issue.message)
        }
    }

    // MARK: - 文档边缘检测

    private var captureSection: some View {
        let issue = captureIssue
        return Section {
            // 方案与增强参数一改，阶段一对应单元的签名就对不上，
            // `ModelStageDirector` 会自动摘掉那一个单元，这里不需要通知任何人。
            Picker(selection: Binding(
                get: { store.captureFrameMode },
                set: { store.setCaptureFrameMode($0) }
            )) {
                ForEach(CaptureFrameMode.allCases) { Text($0.title).tag($0) }
            } label: {
                schemeLabel("检测方案", issue: issue)
            }
            if let issue {
                warningRow(issue)
            }
            if let slot = store.captureFrameMode.requiredSlot {
                LabeledContent("模型文件",
                               value: store.fileName(for: slot) ?? "未选择")
            }
            Text(store.captureFrameMode.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
        } header: {
            Text("文档边缘检测")
        } footer: {
            Text(captureFooter)
        }
    }

    private var captureFooter: String {
        var lines = [
            "预览和拍下的照片使用同一种检测器；选择「无」时跳过检测。",
            "任何方案在连续 2 秒给不出有效边框后都会启用传统 OpenCV LSD 兜底；原方案一旦恢复有效边框，立即以原方案为准。",
        ]
        if let slot = store.captureFrameMode.requiredSlot, store.fileName(for: slot) == nil {
            lines.append("当前方案还没有选模型文件，会退回系统框图。")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - 去除摩尔纹（阶段一 · 可选）

    private var moireSection: some View {
        Section {
            // 开关与模型文件都进 `ScanModelPaths` 的签名：改动后导演会自动摘掉这个单元。
            Toggle("去除摩尔纹", isOn: Binding(
                get: { store.demoireEnabled },
                set: { store.setDemoireEnabled($0) }
            ))
            Picker("检测方案", selection: Binding(
                get: { store.demoireScheme },
                set: { store.setDemoireScheme($0) }
            )) {
                ForEach(MoireScheme.allCases) { scheme in
                    Text(scheme.title).tag(scheme)
                }
            }
            LabeledContent("模型文件", value: store.activeDemoireName ?? "未选择")
            Text(moireNote)
                .font(.caption)
                .foregroundStyle(.secondary)
        } header: {
            Text("去除摩尔纹")
        } footer: {
            Text("清掉翻拍屏幕、印刷网点产生的高频条纹。开启后位于「文档边缘检测」之后、「方向分类」之前；未选择模型文件时这一步自动跳过。检测方案可选 MZNet Core ML（.mlpackage）或 MZNet ONNX（.onnx），模型文件在「模型文件 → 去除摩尔纹」里按同一方案选择。")
        }
    }

    private var moireNote: String {
        guard let name = store.activeDemoireName else {
            return "当前方案（\(store.demoireScheme.shortTitle)）还没有选择模型文件，开启也会跳过这一步。"
        }
        let state = store.demoireEnabled
            ? "已开启：每次拍照 / 选图后先清条纹，再做方向分类与展平。"
            : "已关闭：本步骤跳过，图像原样进入方向分类。"
        return "当前方案 \(store.demoireScheme.shortTitle)：\(name)\n" + state
    }

    // MARK: - 文本方向分类 / 曲面展平（阶段一 · 可选，位于去摩尔纹之后、增强之前）

    private var geometrySection: some View {
        Section {
            Toggle("文本方向分类", isOn: Binding(
                get: { store.orientationEnabled },
                set: { store.setOrientationEnabled($0) }
            ))
            LabeledContent("模型文件", value: store.orientationName ?? "未选择")
            Toggle("曲面展平", isOn: Binding(
                get: { store.uvdocEnabled },
                set: { store.setUvdocEnabled($0) }
            ))
            LabeledContent("模型文件", value: store.uvdocName ?? "未选择")
            Text(geometryNote)
                .font(.caption)
                .foregroundStyle(.secondary)
        } header: {
            Text("文本方向分类与曲面展平")
        } footer: {
            Text("两步位于「去除摩尔纹」之后、「图像增强」之前，共用同一个常驻几何单元；关闭时整步跳过。模型文件在「模型文件 → 拍摄与图像处理」里选择。增强页「调整」里的默认值取自这里，且只作用于当前那张图片。")
        }
    }

    private var geometryNote: String {
        let hasOrientation = store.orientationName != nil
        let hasUvdoc = store.uvdocName != nil
        var lines: [String] = []
        lines.append(store.orientationEnabled
            ? (hasOrientation ? "文本方向分类已开启：整页按 0/90/180/270 纠正。" : "已开启但还没选模型文件，会跳过这一步。")
            : "已关闭：不旋转原图与四角。")
        lines.append(store.uvdocEnabled
            ? (hasUvdoc ? "曲面展平已开启：把弯曲、褶皱的扫描页拉平。" : "已开启但还没选模型文件，会跳过这一步。")
            : "已关闭：图像原样进入增强。")
        return lines.joined(separator: "\n")
    }

    // MARK: - 图像增强

    private var enhanceSection: some View {
        Section {
            Picker("处理策略", selection: Binding(
                get: { store.docresTile },
                set: { store.setDocResTile($0) }
            )) {
                ForEach(DocResTile.allCases) { Text($0.title).tag($0) }
            }
            if store.docresTile == .automatic {
                Stepper("内存余量下限 \(store.docresMemoryMB) MB",
                        value: Binding(
                            get: { store.docresMemoryMB },
                            set: { store.setDocResMemoryMB($0) }
                        ),
                        in: 512...4096, step: 256)
            }
            Picker("推理线程", selection: Binding(
                get: { store.docresThreads },
                set: { store.setDocResThreads($0) }
            )) {
                ForEach([2, 4, 6, 8], id: \.self) { Text("\($0) 线程").tag($0) }
            }
            Toggle("使用 Core ML 加速", isOn: Binding(
                get: { store.docresUseCoreML },
                set: {
                    guard store.setDocResUseCoreML($0) else {
                        showCoreMLUnavailable = true
                        return
                    }
                }
            ))
        } header: {
            Text("图像增强（DocRes）")
        } footer: {
            Text("Core ML 默认关闭，首次开启时检查设备支持情况。")
        }
    }

    // MARK: - 识别方案（下拉：五个方案，只显示被选中的那一组参数）

    private var schemeSection: some View {
        let issue = recognizeIssue
        return Section {
            Picker(selection: Binding(
                get: { store.recognizeScheme },
                set: { store.setRecognizeScheme($0) }
            )) {
                ForEach(RecognizeScheme.allCases) { scheme in
                    Text(scheme.title).tag(scheme)
                }
            } label: {
                schemeLabel("识别方案", issue: issue)
            }
            .pickerStyle(.menu)

            if let issue {
                warningRow(issue)
            }

            Text(store.recognizeScheme.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        } header: {
            Text("识别方案")
        } footer: {
            Text("五个方案各自独立配置、互斥驻留：只有被选中的方案会进入识别阶段，其余方案的模型与参数保留，但不显示、不占内存。")
        }
    }

    // MARK: - 当前方案的预设参数

    @ViewBuilder
    private var presetSection: some View {
        switch store.recognizeScheme {
        case .vl: paddleSection
        case .ocr: ocrSection
        case .dotsOCR, .nuqta, .suryaOCR: familySection
        }
    }

    /// Paddle VL（原 VL 识别预设）。
    private var paddleSection: some View {
        Section {
            LabeledContent("预设", value: "\(VLPreset.name) \(VLPreset.version)")
            LabeledContent("产线版本", value: VLPreset.pipelineVersion)

            Picker("生成长度上限", selection: Binding(
                get: { store.maxNewTokens },
                set: { store.setMaxNewTokens($0) }
            )) {
                ForEach(OcrMaxNewTokens.allCases) { Text($0.title).tag($0) }
            }

            Picker("运行方式", selection: Binding(
                get: { store.mode },
                set: { store.setMode($0) }
            )) {
                ForEach(VLMEngineMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }

            if store.mode == .remote {
                TextField("http://主机:8118/v1", text: $store.remoteBaseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                Button("保存地址") {
                    store.saveRemoteURL()
                }
            }
        } header: {
            Text("Paddle VL 识别预设")
        } footer: {
            Text("官方两阶段产线：版面分析 + 视觉语言模型逐块生成；生成长度上限影响单块 OCR 的最大输出。")
        }
    }

    /// dots ocr / nuqta / surya ocr：版面可选 + 可跳过版面（整页一次生成）。
    private var familySection: some View {
        let scheme = store.recognizeScheme
        return Section {
            LabeledContent("预设", value: scheme.title)

            Picker("生成长度上限", selection: Binding(
                get: { store.maxNewTokens },
                set: { store.setMaxNewTokens($0) }
            )) {
                ForEach(OcrMaxNewTokens.allCases) { Text($0.title).tag($0) }
            }

            if scheme.supportsSkipLayout {
                Toggle("跳过版面识别", isOn: Binding(
                    get: { store.skipLayout },
                    set: { store.skipLayout = $0 }
                ))
            }

            LabeledContent("版面分析", value: layoutSummary(for: scheme))
        } header: {
            Text("\(scheme.title) 识别预设")
        } footer: {
            Text(familyFooter(for: scheme))
        }
    }

    private func layoutSummary(for scheme: RecognizeScheme) -> String {
        guard scheme.supportsSkipLayout else { return "必需" }
        if store.skipLayout { return "已跳过（整页一次生成）" }
        return store.layoutURL == nil ? "未配置（整页一次生成）" : "已配置（逐块识别）"
    }

    private func familyFooter(for scheme: RecognizeScheme) -> String {
        switch scheme {
        case .nuqta:
            return "nuqta 只输出纯文本（没有坐标）：配置版面模型时逐块转写；跳过版面则整页一次转写，结果是一个覆盖整页的文本块。0.8B 与 4B 的调用方式相同，只是精度与内存不同。"
        default:
            return "版面分析可选：配置后逐块识别（坐标来自版面模型）；开启「跳过版面识别」则整页一次生成，坐标由模型自己给出。表格输出 HTML、公式输出 LaTeX。"
        }
    }

    // MARK: - OCR 识别预设

    /// 传统 OCR 预设分四段：版面区域检测 / 文本检测 / 文本识别 / 可选模块。
    @ViewBuilder
    private var ocrSection: some View {
        Section {
            LabeledContent("预设", value: "\(OcrPresetInfo.name) \(OcrPresetInfo.version)")
            LabeledContent("产线版本", value: OcrPresetInfo.pipelineVersion)

            Toggle("启用版面区域检测", isOn: ocrBinding(\.useLayoutDetection))
            if store.ocrPreset.useLayoutDetection {
                Picker("区域框合并", selection: ocrBinding(\.layoutMergeMode)) {
                    ForEach(LayoutMergeMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                presetSlider(title: "区域置信度阈值",
                             value: store.ocrPreset.layoutThreshold,
                             range: 0.1...0.9, step: 0.05,
                             note: "越低检出的区域越多（噪声也多）；扫描件一般 0.3 左右。",
                             keyPath: \.layoutThreshold)
            }
        } header: {
            Text("OCR 识别预设 · 版面区域检测（可选）")
        } footer: {
            Text("区域只用于给文本行贴标签与排阅读顺序；不装模型或关闭时按整页文本行识别。")
        }

        Section {
            Picker("限长策略", selection: ocrBinding(\.detLimitType)) {
                ForEach(TextDetLimitType.allCases) { type in
                    Text(type.title).tag(type)
                }
            }
            Picker("限长边长", selection: ocrBinding(\.detLimitSideLen)) {
                ForEach(OcrPreset.detSideLengths, id: \.self) { Text("\($0) px").tag($0) }
            }
            presetSlider(title: "二值化阈值",
                         value: store.ocrPreset.detThresh,
                         range: 0.1...0.9, step: 0.05,
                         note: "判断「这里是不是文字」的门槛；字迹淡时可适当调低。",
                         keyPath: \.detThresh)
            presetSlider(title: "框置信度阈值",
                         value: store.ocrPreset.detBoxThresh,
                         range: 0.3...0.95, step: 0.05,
                         note: "整行成立所需的最低置信度；调高可减少误检。",
                         keyPath: \.detBoxThresh)
            presetSlider(title: "框外扩比例",
                         value: store.ocrPreset.detUnclipRatio,
                         range: 1.0...2.5, step: 0.1,
                         note: "外扩越大越不容易切掉字形边缘，过大则会带进邻行。",
                         keyPath: \.detUnclipRatio)
            Toggle("膨胀粘连笔画", isOn: ocrBinding(\.detUseDilation))
        } header: {
            Text("OCR 识别预设 · 文本检测（必需）")
        } footer: {
            Text(store.ocrPreset.detLimitType.detail)
        }

        Section {
            // 端上逐行串行推理（批大小恒为 1）：不做一个不起作用的「批大小」控件。
            LabeledContent("识别方式", value: "逐行串行")
            presetSlider(title: "行置信度下限",
                         value: store.ocrPreset.recScoreThresh,
                         range: 0.0...0.9, step: 0.05,
                         note: "低于该值的行仍会保留，只用于标记「需要校对」。",
                         keyPath: \.recScoreThresh)
        } header: {
            Text("OCR 识别预设 · 文本识别（必需）")
        } footer: {
            Text("识别模型与字符表必须配套（同一套权重的 ppocr_keys_v1.txt / ppocrv5_dict.txt），在「模型文件」里选择。端上逐行推理，不做批处理。")
        }

        Section {
            Toggle("表格结构识别", isOn: ocrBinding(\.useTableRecognition))
            Toggle("公式识别", isOn: ocrBinding(\.useFormulaRecognition))
            Toggle("图表解析", isOn: ocrBinding(\.useChartRecognition))
            Toggle("印章文本检测", isOn: ocrBinding(\.useSealRecognition))
                .disabled(store.ocrSealURL == nil)
        } header: {
            Text("OCR 识别预设 · 可选模块")
        } footer: {
            Text(optionalModulesNote)
        }
    }

    private var optionalModulesNote: String {
        var lines: [String] = []
        if store.ocrSealURL == nil {
            lines.append("印章文本检测需要先在「模型文件 → 传统 OCR 识别」里选择印章检测模型。")
        }
        lines.append("表格结构识别 / 公式识别 / 图表解析三个子产线尚未实装：开关会记入日志，本页仍按文本行输出。")
        return lines.joined(separator: "\n")
    }

    // MARK: - 预设流程

    private var flowSection: some View {
        Section {
            NavigationLink {
                PresetView()
            } label: {
                HStack {
                    Label("查看预设流程", systemImage: "list.bullet.rectangle")
                    Spacer()
                    if store.hasMissingRequiredModels {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
        } footer: {
            Text("按当前识别方案展示整条流水线：参与的模型、缺失状态与装载 / 卸载时机。")
        }
    }

    // MARK: - 方案不满足要求时的红行

    /// 文档边缘检测：选中的方案需要模型文件，但没选或文件损坏。
    private var captureIssue: SchemeIssue? {
        let mode = store.captureFrameMode
        guard let slot = mode.requiredSlot else { return nil }
        var reasons: [String] = []
        if !store.hasFile(for: slot) {
            reasons.append("缺少「\(slot.title)」模型文件（.\(slot.fileExtension)）")
        } else if let problem = store.validationProblem(for: slot) {
            reasons.append("「\(slot.title)」模型文件不可用：\(problem)")
        }
        guard !reasons.isEmpty else { return nil }
        return SchemeIssue(
            id: "capture",
            title: "检测方案缺少模型文件",
            reasons: reasons,
            hint: "请到「设置 → 模型文件 → 拍摄与图像处理」为「\(mode.title)」选择模型文件；补齐前会退回系统框图。"
        )
    }

    /// 识别方案：当前方案缺必需模型（或文件损坏）。
    private var recognizeIssue: SchemeIssue? {
        let scheme = store.recognizeScheme
        let reasons = store.requiredModelIssues(for: scheme)
        guard !reasons.isEmpty else { return nil }
        return SchemeIssue(
            id: "recognize",
            title: "识别方案缺少必需模型",
            reasons: reasons,
            hint: "请到「设置 → 模型文件 → 版面与文字识别 · 阶段2」的「\(scheme.lineTitle)」分组补齐；缺必需模型时该方案无法开始识别。"
        )
    }

    /// 方案行标题：不满足要求时整行变红并带感叹号。
    private func schemeLabel(_ title: String, issue: SchemeIssue?) -> some View {
        HStack(spacing: 6) {
            Text(title)
            if issue != nil {
                Image(systemName: "exclamationmark.triangle.fill")
                    .imageScale(.small)
            }
        }
        .foregroundStyle(issue == nil ? Color.primary : Color.red)
    }

    /// 方案行下的红色警告行：整行可点，点开用系统 alert 逐条列出原因。
    private func warningRow(_ issue: SchemeIssue) -> some View {
        Button {
            activeIssue = issue
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                VStack(alignment: .leading, spacing: 2) {
                    Text(issue.title).font(.subheadline)
                    Text("轻点查看原因").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "info.circle")
            }
            .foregroundStyle(.red)
            .contentShape(Rectangle())
        }
    }

    // MARK: - 辅助


    /// 传统 OCR 预设某一项的读写绑定（所有控件都经 `updateOcrPreset` 落盘）。
    private func ocrBinding<T>(_ keyPath: WritableKeyPath<OcrPreset, T>) -> Binding<T> {
        Binding(get: { store.ocrPreset[keyPath: keyPath] },
                set: { newValue in
                    store.updateOcrPreset { preset in
                        preset[keyPath: keyPath] = newValue
                    }
                })
    }

    private func presetSlider(title: String,
                              value: Double,
                              range: ClosedRange<Double>,
                              step: Double,
                              note: String,
                              keyPath: WritableKeyPath<OcrPreset, Double>) -> some View {
        PresetSliderRow(title: title,
                        value: value,
                        range: range,
                        step: step,
                        note: note,
                        onChange: { newValue in
                            store.updateOcrPreset { preset in
                                preset[keyPath: keyPath] = newValue
                            }
                        })
    }
}

/// 方案不满足要求时的红行内容：`title` 给列表行，`message` 给点开后的 alert（逐条原因 + 去哪里补）。
private struct SchemeIssue: Identifiable {
    let id: String
    let title: String
    let reasons: [String]
    let hint: String

    var message: String { (reasons + [hint]).joined(separator: "\n") }
}

/// 带数值与说明的阈值滑杆。预设页里所有阈值都长这样，避免每处重复排版。
private struct PresetSliderRow: View {
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    let step: Double
    let note: String
    let onChange: (Double) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: "%.2f", value))
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { value }, set: onChange), in: range, step: step)
            Text(note)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

#Preview {
    NavigationStack {
        PresetSettingsView()
            .environmentObject(ModelStore())
    }
}
