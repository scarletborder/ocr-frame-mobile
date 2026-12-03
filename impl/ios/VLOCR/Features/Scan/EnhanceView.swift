//
//  EnhanceView.swift
//  图像增强页：选择预设 → 显式加载处理 → 查看效果 → 采纳。
//  右上角采纳后送入版面 + OCR。
//

import SwiftUI

struct EnhanceView: View {

    let image: UIImage
    let processor: ScanProcessor
    let docresPath: String?
    let onPrepareDocRes: () -> Void
    let onCancel: () -> Void
    let onApply: (UIImage) -> Void

    @State private var selected: EnhancePreset = .original
    @State private var preview: UIImage
    @State private var processing: Task<Void, Never>?
    @State private var notice: String?

    init(image: UIImage, processor: ScanProcessor, docresPath: String?,
         onPrepareDocRes: @escaping () -> Void, onCancel: @escaping () -> Void,
         onApply: @escaping (UIImage) -> Void) {
        self.image = image
        self.processor = processor
        self.docresPath = docresPath
        self.onPrepareDocRes = onPrepareDocRes
        self.onCancel = onCancel
        self.onApply = onApply
        self._preview = State(initialValue: image)
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            previewArea
            if let notice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.yellow)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
            }
            presetBar
        }
        .background(Color.black.ignoresSafeArea())
        .onDisappear { processing?.cancel() }
    }

    private var topBar: some View {
        HStack {
            Button {
                processing?.cancel()
                VLOCRLogging.note("扫描：取消图像增强")
                onCancel()
            } label: {
                Text("取消")
                    .frame(minWidth: 44, minHeight: 44)
            }
            Spacer()
            Button {
                VLOCRLogging.note("扫描：采纳\(selected.title)，送入版面与 OCR：\(Int(preview.size.width))×\(Int(preview.size.height))")
                onApply(preview)
            } label: {
                Text("采纳")
                    .font(.headline)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .background(.green, in: Capsule())
            }
            .disabled(processing != nil)
            .opacity(processing == nil ? 1 : 0.5)
        }
        .overlay {
            Text("图像增强")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .allowsHitTesting(false)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var previewArea: some View {
        ZStack {
            Image(uiImage: preview)
                .resizable()
                .scaledToFit()
                .padding(.horizontal, 12)

            if processing != nil {
                ScanSweepOverlay()
                VStack(spacing: 8) {
                    ProgressView().tint(.white)
                    Text("正在处理…").font(.caption).foregroundStyle(.white)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var presetBar: some View {
        GeometryReader { geometry in
            let inset: CGFloat = 16
            let spacing: CGFloat = 8
            let width = max(0, (geometry.size.width - 2 * inset - 3 * spacing) / 4)
            ScrollView(.horizontal) {
                HStack(spacing: spacing) {
                    ForEach(EnhancePreset.allCases) { preset in
                        Button {
                            select(preset)
                        } label: {
                            VStack(spacing: 4) {
                                Image(preset.thumbnail)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: max(0, width - 8), height: 48)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                    .accessibilityHidden(true)
                                Text(preset.title)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                            }
                            .padding(.vertical, 4)
                            .frame(width: width, height: 76)
                            .foregroundStyle(.white)
                            .background(
                                selected == preset ? Color.green.opacity(0.25) : Color.white.opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 10)
                            )
                            .overlay(RoundedRectangle(cornerRadius: 10)
                                .strokeBorder(selected == preset ? Color.green : Color.clear, lineWidth: 1.5))
                        }
                        .buttonStyle(.plain)
                        .disabled(!preset.isEnabled || processing != nil)
                        .opacity(preset.isEnabled ? 1 : 0.45)
                        .accessibilityHint(preset.subtitle)
                        .accessibilityAddTraits(selected == preset ? .isSelected : [])
                    }
                }
                .padding(.horizontal, inset)
                .padding(.vertical, 8)
            }
            .scrollIndicators(.hidden)
        }
        .frame(height: 92)
    }

    private func select(_ preset: EnhancePreset) {
        guard preset.isEnabled, processing == nil, selected != preset else { return }
        VLOCRLogging.note("扫描：选择增强预设\(preset.title)")
        selected = preset
        notice = nil
        guard preset != .original else {
            preview = image
            return
        }
        if let cached = processor.cachedEnhancement(for: preset) {
            preview = cached
            VLOCRLogging.note("扫描：恢复增强缓存（\(preset.title)）")
            return
        }
        preview = image
        if preset.docResTask != nil, docresPath != nil { onPrepareDocRes() }
        processing = Task { @MainActor in
            let result = await processor.enhance(image, preset: preset, path: docresPath)
            guard !Task.isCancelled else { return }
            preview = result.image
            notice = result.notice
            processing = nil
        }
    }
}

/// 白色高亮光波横扫，减少等待焦虑。
struct ScanSweepOverlay: View {
    @State private var phase: CGFloat = -0.6

    var body: some View {
        GeometryReader { geo in
            LinearGradient(
                colors: [.clear, .white.opacity(0.75), .clear],
                startPoint: .leading, endPoint: .trailing
            )
            .frame(width: geo.size.width * 0.35, height: geo.size.height)
            .offset(x: phase * geo.size.width)
            .blendMode(.plusLighter)
            .onAppear {
                withAnimation(.linear(duration: 1.2).repeatForever(autoreverses: false)) {
                    phase = 1.1
                }
            }
        }
        .allowsHitTesting(false)
    }
}
