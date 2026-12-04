//
//  PresetView.swift
//  「预设流程」：把当前预设参与的模型按流水线顺序摊开，
//  缺失的必需模型标红，可选模型未配置标橙，拍摄框图模式按设置动态显示。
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

    private var steps: [Step] {
        var result: [Step] = []

        // 1. 拍摄 / 选图
        switch store.captureFrameMode {
        case .none:
            result.append(Step(id: "capture", title: "拍摄 / 选图", model: "整张照片",
                               state: .skipped, detail: "未启用实时框图"))
        case .vision:
            result.append(Step(id: "capture", title: "拍摄 / 选图",
                               model: "VNDetectDocumentSegmentationRequest",
                               state: .ready, detail: "系统原生，无需模型文件"))
        case .docaligner:
            let has = store.hasFile(for: .docaligner)
            result.append(Step(id: "capture", title: "拍摄 / 选图",
                               model: store.fileName(for: .docaligner) ?? "docaligner-lcnet100.onnx",
                               state: has ? .ready : .optionalMissing,
                               detail: has ? "运行时校验，不可用时退回 Vision" : "未选择模型文件，将退回 Vision"))
        }

        // 2-4. 几何与增强（可选）
        result.append(optionalStep(.orientation, title: "方向纠正", detail: "未配置时跳过转正"))
        result.append(optionalStep(.uvdoc, title: "曲面展平", detail: "未配置时跳过展平"))
        result.append(optionalStep(.docres, title: "图像增强", detail: "未配置时使用系统滤镜",
                                   configuredDetail: "仅现代文档、重度模糊预设尝试运行"))

        // 5. 版面（必需）
        result.append(requiredStep(.layout, title: "版面分析", detail: "缺少时无法开始识别"))

        // 6. OCR（必需；远程模式不需要本地模型）
        if store.mode == .remote {
            result.append(Step(id: "vlm", title: "OCR 识别", model: store.remoteBaseURL,
                               state: .ready, detail: "远程服务"))
        } else {
            let ok = store.vlmURL != nil && store.mmprojURL != nil
            result.append(Step(id: "vlm", title: "OCR 识别",
                               model: store.fileName(for: .vlm) ?? "PaddleOCR-VL-1.6.gguf",
                               state: ok ? .ready : .requiredMissing,
                               detail: ok ? "" : "OCR 模型与视觉投影器需成对配置"))
        }

        // 7. 翻译（可选，第三阶段；与阶段二互斥驻留）
        let hasTranslation = store.hasFile(for: .translation)
        result.append(Step(id: ModelSlot.translation.rawValue, title: "翻译",
                           model: store.fileName(for: .translation) ?? "无",
                           state: hasTranslation ? .ready : .optionalMissing,
                           detail: hasTranslation
                               ? "目标语言：\(store.translationTargetLanguage.name)；识别与翻译不会同时驻留"
                               : "未选择翻译模型，仅输出原文"))

        return result
    }

    private func optionalStep(_ slot: ModelSlot, title: String, detail: String, configuredDetail: String = "") -> Step {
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

    private var missingRequired: [ModelSlot] { store.missingRequiredSlots }

    var body: some View {
        List {
            if !missingRequired.isEmpty {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("缺少必需模型").font(.subheadline.bold())
                            Text(missingRequired.map(\.title).joined(separator: "、")
                                 + "。请回到「设置 → 模型文件」手动选择。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section("预设") {
                LabeledContent("名称", value: "\(VLPreset.name) \(VLPreset.version)")
                LabeledContent("产线版本", value: VLPreset.pipelineVersion)
                LabeledContent("生成长度上限", value: store.maxNewTokens.title)
                LabeledContent("拍摄框图", value: store.captureFrameMode.title)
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
        }
        .navigationTitle("预设流程")
        .navigationBarTitleDisplayMode(.inline)
    }
}

#Preview {
    NavigationStack {
        PresetView()
            .environmentObject(ModelStore())
    }
}
