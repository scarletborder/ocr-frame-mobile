//
//  ModelDownloadSheet.swift
//  「设置 → 模型文件」的下载进度面板。
//
//  单文件模型只有一条进度条；多文件模型（如 UVDoc 的 .onnx + .onnx.data）
//  每个文件各占一张卡片、各有一条进度条，纵向排列，分别显示速度 / ETA / 已下载大小。
//

import SwiftUI

struct ModelDownloadSheet: View {
    @ObservedObject var downloader: ModelDownloadManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if downloader.files.count > 1 {
                            Text("共 \(downloader.files.count) 个文件，按顺序下载；每个文件独立显示进度。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        ForEach(downloader.files) { state in
                            fileCard(state)
                        }

                        if downloader.phase == .installing {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("正在安装模型...")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        if let message = downloader.errorMessage {
                            Text(message)
                                .font(.footnote)
                                .foregroundStyle(.red)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(16)
                }

                Divider()

                HStack {
                    if downloader.canCancel {
                        Button(role: .destructive) {
                            downloader.cancel()
                        } label: {
                            Label("终止下载", systemImage: "xmark.circle")
                        }
                        .buttonStyle(.bordered)
                    }
                    Spacer()
                    if downloader.isFinished {
                        Button(downloader.phase == .completed ? "完成" : "关闭") {
                            dismiss()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(16)
            }
            .navigationTitle("下载模型")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(downloader.isActive)
        }
    }

    private func fileCard(_ state: ModelDownloadFileState) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(state.file.fileName)
                    .font(.subheadline.monospaced())
                    .lineLimit(2)
                Spacer(minLength: 8)
                Text(percentText(state))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(statusColor(state))
            }

            ProgressView(value: state.progress)
                .progressViewStyle(.linear)
                .tint(statusColor(state))

            Text("已下载 \(ModelDownloadFormat.bytes(state.downloaded)) / \(ModelDownloadFormat.bytes(state.total))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

            switch state.status {
            case .downloading:
                Text("速度 \(ModelDownloadFormat.speed(state.speed)) · 剩余时间 \(ModelDownloadFormat.eta(state.eta))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            case .waiting:
                Text("等待中")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .completed:
                Text("已完成")
                    .font(.caption)
                    .foregroundStyle(.green)
            case .cancelled:
                Text("已终止")
                    .font(.caption)
                    .foregroundStyle(.orange)
            case .failed:
                Text("下载失败")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private func percentText(_ state: ModelDownloadFileState) -> String {
        switch state.status {
        case .completed: return "100%"
        case .cancelled: return "已终止"
        case .failed: return "失败"
        case .waiting: return "0%"
        case .downloading: return "\(Int((state.progress * 100).rounded()))%"
        }
    }

    private func statusColor(_ state: ModelDownloadFileState) -> Color {
        switch state.status {
        case .completed: return .green
        case .cancelled: return .orange
        case .failed: return .red
        case .waiting: return .secondary
        case .downloading: return .accentColor
        }
    }
}
