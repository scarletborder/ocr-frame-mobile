//
//  EnhanceView.swift
//  图像增强页：选择预设 → 显式加载处理 → 查看效果 → 采纳。
//  处理结果按预设缓存，来回切换不重复计算；右上角绿色 Apply 送入版面 + OCR。
//

import SwiftUI

struct EnhanceView: View {

    let image: UIImage
    let processor: ScanProcessor
    let docresPath: String?
    let onApply: (UIImage) -> Void

    @State private var selected: EnhancePreset = .original
    @State private var preview: UIImage
    @State private var cache: [EnhancePreset: UIImage] = [:]
    @State private var loading = false

    init(image: UIImage, processor: ScanProcessor, docresPath: String?, onApply: @escaping (UIImage) -> Void) {
        self.image = image
        self.processor = processor
        self.docresPath = docresPath
        self.onApply = onApply
        self._preview = State(initialValue: image)
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            previewArea
            presetBar
        }
        .background(Color.black.ignoresSafeArea())
    }

    private var topBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("图像增强").font(.headline).foregroundStyle(.white)
                Text(selected.title).font(.caption).foregroundStyle(.white.opacity(0.7))
            }
            Spacer()
            Button {
                VLOCRLogging.note("扫描：采纳\(selected.title)，送入版面与 OCR：\(Int(preview.size.width))×\(Int(preview.size.height))")
                onApply(preview)
            } label: {
                Label("采纳", systemImage: "checkmark")
                    .font(.headline)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(.green, in: Capsule())
                    .foregroundStyle(.white)
            }
            .disabled(loading)
            .opacity(loading ? 0.5 : 1)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var previewArea: some View {
        ZStack {
            Image(uiImage: preview)
                .resizable()
                .scaledToFit()
                .padding(.horizontal, 12)

            if loading {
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
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(EnhancePreset.allCases) { preset in
                    Button {
                        select(preset)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(preset.title)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Text(preset.isEnabled ? preset.subtitle : "暂未启用")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .frame(width: 190, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 12)
                                .fill(selected == preset ? Color.green.opacity(0.25) : Color.white.opacity(0.08))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(selected == preset ? Color.green : Color.clear, lineWidth: 1.5)
                        )
                    }
                    .disabled(!preset.isEnabled || loading)
                    .opacity(preset.isEnabled ? 1 : 0.45)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .background(Color.black.opacity(0.6))
    }

    private func select(_ preset: EnhancePreset) {
        guard preset.isEnabled, !loading else { return }
        selected = preset
        if let cached = cache[preset] {
            preview = cached
            return
        }
        loading = true
        Task { @MainActor in
            await Task.yield()  // 先让 loading 动画出现一帧
            let result = await processor.enhance(image, preset: preset, path: docresPath)
            cache[preset] = result
            if selected == preset {
                preview = result
                loading = false
            }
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
