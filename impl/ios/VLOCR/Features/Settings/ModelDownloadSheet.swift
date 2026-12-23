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
            Color.black.opacity(0.35).ignoresSafeArea()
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
    var color: Color = .primary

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
                .foregroundStyle(color)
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

private enum DownloadManagerAlert: Identifiable {
    case terminate(ModelDownloadJob)
    case clear
    case installing

    var id: String {
        switch self {
        case .terminate(let job): return job.id.uuidString
        case .clear: return "clear"
        case .installing: return "installing"
        }
    }
}

/// 下载管理页面：每个下载任务独立暂停 / 恢复 / 终止；右上角清空列表与下载缓存。
struct ModelDownloadManagerView: View {
    @ObservedObject var center: ModelDownloadCenter
    @Environment(\.dismiss) private var dismiss
    @State private var alert: DownloadManagerAlert?

    var body: some View {
        NavigationStack {
            Group {
                if center.jobs.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 36))
                            .foregroundStyle(.secondary)
                        Text("暂无下载任务")
                            .font(.headline)
                        Text("在模型文件页选择模型下载后，进度会显示在这里。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(32)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            ForEach(center.jobs) { job in
                                jobCard(job)
                            }
                        }
                        .padding(16)
                    }
                }
            }
            .navigationTitle("下载管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        requestClear()
                    } label: {
                        Image(systemName: "trash")
                    }
                    .disabled(center.jobs.isEmpty)
                    .accessibilityLabel("清空下载列表")
                }
            }
            .alert(item: $alert) { item in
                switch item {
                case .terminate(let job):
                    return Alert(
                        title: Text("终止下载"),
                        message: Text("确定终止「\(job.title)」的下载吗？已下载的临时文件会被删除。"),
                        primaryButton: .destructive(Text("终止")) {
                            center.terminate(job)
                        },
                        secondaryButton: .cancel(Text("取消"))
                    )
                case .clear:
                    let hasUnfinished = center.jobs.contains { $0.canPause || $0.canResume }
                    return Alert(
                        title: Text("清空下载列表"),
                        message: Text(hasUnfinished
                            ? "将终止所有未完成的下载，清空列表并删除下载缓存。已安装到模型文件的模型不会被删除。"
                            : "将清空下载列表并删除下载缓存。已安装到模型文件的模型不会被删除。"),
                        primaryButton: .destructive(Text("清空")) {
                            center.clearAll()
                        },
                        secondaryButton: .cancel(Text("取消"))
                    )
                case .installing:
                    return Alert(
                        title: Text("正在安装模型"),
                        message: Text("请等待安装完成后再清空列表。"),
                        dismissButton: .cancel(Text("知道了"))
                    )
                }
            }
        }
    }

    private func requestClear() {
        if center.hasInstallingJob {
            alert = .installing
        } else {
            alert = .clear
        }
    }

    private func jobCard(_ job: ModelDownloadJob) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.title)
                        .font(.headline)
                    Text("\(job.branchName) · \(job.sourceTitle)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                Text(phaseText(job.phase))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(phaseColor(job.phase))
            }

            if job.files.count > 1 {
                Text("共 \(job.files.count) 个文件，按顺序下载；每个文件独立显示进度。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ForEach(job.files) { state in
                fileCard(state)
            }

            if job.isInstalling {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在安装模型并设为该槽位选中模型...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if job.phase == .completed {
                Text("已完成，已设为该槽位选中模型。")
                    .font(.caption)
                    .foregroundStyle(.green)
            }

            if let message = job.errorMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if job.canPause || job.canResume {
                HStack(spacing: 10) {
                    if job.canPause {
                        Button {
                            center.pause(job)
                        } label: {
                            Label("暂停", systemImage: "pause.circle")
                        }
                        .buttonStyle(.bordered)
                    }
                    if job.canResume {
                        Button {
                            center.resume(job)
                        } label: {
                            Label("恢复", systemImage: "play.circle")
                        }
                        .buttonStyle(.borderedProminent)
                        Button(role: .destructive) {
                            alert = .terminate(job)
                        } label: {
                            Label("终止", systemImage: "stop.circle")
                        }
                        .buttonStyle(.bordered)
                    }
                    Spacer()
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
    }

    private func fileCard(_ state: ModelDownloadFileState) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(state.file.fileName)
                    .font(.caption.monospaced())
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
            case .paused:
                Text("已暂停")
                    .font(.caption)
                    .foregroundStyle(.orange)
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
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
    }

    private func phaseText(_ phase: ModelDownloadJob.Phase) -> String {
        switch phase {
        case .idle: return "等待中"
        case .preparing: return "准备中"
        case .downloading: return "下载中"
        case .paused: return "已暂停"
        case .installing: return "安装中"
        case .completed: return "已完成"
        case .failed: return "下载失败"
        case .cancelled: return "已终止"
        }
    }

    private func phaseColor(_ phase: ModelDownloadJob.Phase) -> Color {
        switch phase {
        case .completed: return .green
        case .failed: return .red
        case .paused, .cancelled: return .orange
        case .downloading, .installing, .preparing: return .accentColor
        case .idle: return .secondary
        }
    }

    private func percentText(_ state: ModelDownloadFileState) -> String {
        switch state.status {
        case .completed: return "100%"
        case .cancelled: return "已终止"
        case .failed: return "失败"
        case .waiting: return "0%"
        case .paused, .downloading: return "\(Int((state.progress * 100).rounded()))%"
        }
    }

    private func statusColor(_ state: ModelDownloadFileState) -> Color {
        switch state.status {
        case .completed: return .green
        case .cancelled, .paused: return .orange
        case .failed: return .red
        case .waiting: return .secondary
        case .downloading: return .accentColor
        }
    }
}
