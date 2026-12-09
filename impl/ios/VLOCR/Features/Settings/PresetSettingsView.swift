//
//  PresetSettingsView.swift
//  「模型预设」二级页。自上而下固定为：
//    文档边缘检测 → 图像增强 → 识别方案 → 当前方案的预设参数 → 查看预设流程
//
//  「识别方案」是下拉框（Paddle VL / dots ocr / nuqta / surya ocr / 传统 OCR）：
//  只有被选中的方案会显示参数，其余方案的参数**仍然持久化**，切回来即恢复。
//

import SwiftUI

struct PresetSettingsView: View {

    @EnvironmentObject private var store: ModelStore
    @State private var showCoreMLUnavailable = false

    var body: some View {
        List {
            captureSection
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
    }

    // MARK: - 文档边缘检测

    private var captureSection: some View {
        Section {
            // 方案与增强参数一改，阶段一对应单元的签名就对不上，
            // `ModelStageDirector` 会自动摘掉那一个单元，这里不需要通知任何人。
            Picker("检测方案", selection: Binding(
                get: { store.captureFrameMode },
                set: { store.setCaptureFrameMode($0) }
            )) {
                ForEach(CaptureFrameMode.allCases) { Text($0.title).tag($0) }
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
        Section {
            Picker("识别方案", selection: Binding(
                get: { store.recognizeScheme },
                set: { store.setRecognizeScheme($0) }
            )) {
                ForEach(RecognizeScheme.allCases) { scheme in
                    Text(scheme.title).tag(scheme)
                }
            }
            .pickerStyle(.menu)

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
