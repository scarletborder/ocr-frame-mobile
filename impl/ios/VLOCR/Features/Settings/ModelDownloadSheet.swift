//
//  ModelDownloadSheet.swift
//  「设置 → 模型文件」的下载进度面板。
//
//  单文件模型只有一条进度条；多文件模型（如 UVDoc 的 .onnx + .onnx.data）
//  每个文件各占一张卡片、各有一条进度条，纵向排列，分别显示速度 / ETA / 已下载大小。
//

import SwiftUI

/// 居中对话框容器：分支选择 / 下载源选择共用。
struct ModelDownloadChoiceOverlay<Content: View>: View {
    let title: String
    let subtitle: String?
    let onCancel: () -> Void
    let content: Content

    init(title: String,
         subtitle: String? = nil,
         onCancel: @escaping () -> Void,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.onCancel = onCancel
        self.content = content()
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture { onCancel() }

            VStack(alignment: .leading, spacing: 12) {
                Text(title)
                    .font(.headline)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                ScrollView {
                    VStack(spacing: 8) {
                        content
                    }
                }
                .frame(maxHeight: 320)

                Button("取消", role: .cancel) {
                    onCancel()
                }
                .frame(maxWidth: .infinity)
                .buttonStyle(.bordered)
            }
            .padding(16)
            .frame(maxWidth: 340)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .shadow(radius: 24)
            .padding(24)
        }
        .transition(.opacity)
    }
}

/// 单行文本：宽度超出容器时自动左右往返滚动，用于分支名称。
struct MarqueeText: View {
    let text: String
    var font: Font = .subheadline

    @State private var textWidth: CGFloat = 0
    @State private var containerWidth: CGFloat = 0
    @State private var offset: CGFloat = 0
    @State private var isAnimating = false

    private struct TextWidthKey: PreferenceKey {
        static var defaultValue: CGFloat = 0
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
            value = max(value, nextValue())
        }
    }

    var body: some View {
        GeometryReader { geo in
            Text(text)
                .font(font)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .background(
                    GeometryReader { inner in
                        Color.clear.preference(key: TextWidthKey.self, value: inner.size.width)
                    }
                )
                .offset(x: offset)
                .frame(width: geo.size.width, alignment: .leading)
                .onAppear {
                    containerWidth = geo.size.width
                    updateAnimation()
                }
                .onChange(of: geo.size.width) { _, newValue in
                    containerWidth = newValue
                    updateAnimation()
                }
        }
        .frame(height: 22)
        .clipped()
        .onPreferenceChange(TextWidthKey.self) { width in
            textWidth = width
            updateAnimation()
        }
    }

    private func updateAnimation() {
        let overflow = textWidth - containerWidth
        guard overflow > 1 else {
            if isAnimating {
                withAnimation(.linear(duration: 0.01)) { offset = 0 }
                isAnimating = false
            }
            return
        }
        guard !isAnimating else { return }
        isAnimating = true
        offset = 0
        let duration = max(1.2, min(12, Double(overflow) / 30))
        withAnimation(.linear(duration: duration).repeatForever(autoreverses: true)) {
            offset = -overflow
        }
    }
}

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
