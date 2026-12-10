//
//  EnhanceView.swift
//  图像增强页：可拖动/缩放的预览 + 横向预设选择 + 底部固定操作条（裁剪 / 调整 / 采纳）。
//  取消固定在预览左上角（允许覆盖在图片上），选项条不再占用顶部空间，预览区域最大化。
//

import SwiftUI

struct EnhanceView: View {

    let image: UIImage
    let processor: ScanProcessor
    /// 阶段一常驻宿主：增强模型（> 2 s）由它后台加载，这里只在需要时等它装完。
    let models: ScanModelHost
    /// 阶段一槽位路径：`docres` 是否配置决定「智能增强」能不能用。
    let paths: ScanModelPaths
    /// 进入本页时选中的预设（由 `ScanFlowView` 持有：裁剪往返会重建本页，`@State` 会丢）。
    let initialSelection: EnhancePreset
    let onSelectionChange: (EnhancePreset) -> Void
    /// 单图处理开关的初始值（识别默认值）与回写；放在宿主里，跨「增强 ↔ 裁剪」往返保留。
    let initialAdjustment: ScanProcessingAdjustment
    let onAdjustmentChange: (ScanProcessingAdjustment) -> Void
    /// 宿主按新开关从原图重跑三种处理，返回新的几何图；本页再套用当前增强预设。
    let onAdjust: (ScanProcessingAdjustment) async -> UIImage?
    let onCancel: () -> Void
    let onCrop: () -> Void
    let onApply: (UIImage) -> Void

    @State private var selected: EnhancePreset
    @State private var preview: UIImage
    @State private var adjustment: ScanProcessingAdjustment
    @State private var showAdjust = false
    @State private var processing: Task<Void, Never>?
    @State private var notice: String?

    @State private var scale: CGFloat = 1
    @State private var baseScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var baseOffset: CGSize = .zero

    private let minScale: CGFloat = 1
    private let maxScale: CGFloat = 6

    init(image: UIImage, processor: ScanProcessor,
         models: ScanModelHost, paths: ScanModelPaths,
         initialSelection: EnhancePreset,
         onSelectionChange: @escaping (EnhancePreset) -> Void,
         initialAdjustment: ScanProcessingAdjustment,
         onAdjustmentChange: @escaping (ScanProcessingAdjustment) -> Void,
         onAdjust: @escaping (ScanProcessingAdjustment) async -> UIImage?,
         onCancel: @escaping () -> Void,
         onCrop: @escaping () -> Void, onApply: @escaping (UIImage) -> Void) {
        self.image = image
        self.processor = processor
        self.models = models
        self.paths = paths
        self.initialSelection = initialSelection
        self.onSelectionChange = onSelectionChange
        self.initialAdjustment = initialAdjustment
        self.onAdjustmentChange = onAdjustmentChange
        self.onAdjust = onAdjust
        self.onCancel = onCancel
        self.onCrop = onCrop
        self.onApply = onApply
        self._selected = State(initialValue: initialSelection)
        self._preview = State(initialValue: image)
        self._adjustment = State(initialValue: initialAdjustment)
    }

    var body: some View {
        FullScreenStage {
            VStack(spacing: 0) {
                previewArea
                if let notice {
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(.yellow)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 4)
                }
                presetBar
                actionBar
            }
        }
        .task {
            // 本页可能被重建（增强 ↔ 裁剪往返）：按缓存把上次的增强结果恢复出来，
            // 没有缓存就老实退回「原图」，不能保留一个空壳选中态。
            guard selected != .original else { return }
            if let cached = processor.cachedEnhancement(for: selected) {
                preview = cached
                VLOCRLogging.note("扫描：恢复增强缓存（\(selected.displayTitle)）")
            } else {
                selected = .original
                onSelectionChange(.original)
            }
        }
        .onDisappear { processing?.cancel() }
        .sheet(isPresented: $showAdjust) { adjustSheet }
    }

    // MARK: - 预览

    private var previewArea: some View {
        GeometryReader { geo in
            let fitted = fittedSize(in: geo.size)
            Image(uiImage: preview)
                .resizable()
                .frame(width: fitted.width, height: fitted.height)
                .scaleEffect(scale)
                .offset(offset)
                .gesture(panGesture(image: fitted))
                .simultaneousGesture(magnifyGesture(image: fitted))
                .simultaneousGesture(doubleTapGesture)
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
                .contentShape(Rectangle())
                .overlay {
                    if processing != nil {
                        ScanSweepOverlay()
                        VStack(spacing: 8) {
                            ProgressView().tint(.white)
                            Text("正在处理…").font(.caption).foregroundStyle(.white)
                        }
                    }
                }
                .overlay(alignment: .bottom) {
                    if scale <= 1.01, processing == nil {
                        Text("双指缩放 · 拖动平移 · 双击放大")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.55))
                            .padding(.bottom, 6)
                            .allowsHitTesting(false)
                    }
                }
                // 取消固定在预览左上角，允许压在图片上；不占用底部操作条。
                .overlay(alignment: .topLeading) { cancelButton }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func fittedSize(in container: CGSize) -> CGSize {
        let size = preview.size
        guard size.width > 0, size.height > 0, container.width > 0, container.height > 0 else {
            return container
        }
        let ratio = min(container.width / size.width, container.height / size.height)
        return CGSize(width: size.width * ratio, height: size.height * ratio)
    }

    // MARK: - 手势

    private func panGesture(image size: CGSize) -> some Gesture {
        DragGesture()
            .onChanged { value in
                guard scale > 1.01 else { return }
                offset = CGSize(width: baseOffset.width + value.translation.width,
                                height: baseOffset.height + value.translation.height)
            }
            .onEnded { _ in
                offset = clamp(offset, scale: scale, image: size)
                baseOffset = offset
            }
    }

    private func magnifyGesture(image size: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                scale = min(max(baseScale * value.magnification, minScale), maxScale)
            }
            .onEnded { _ in
                baseScale = scale
                offset = clamp(offset, scale: scale, image: size)
                baseOffset = offset
            }
    }

    private var doubleTapGesture: some Gesture {
        TapGesture(count: 2).onEnded {
            withAnimation(.snappy) {
                if scale > 1.01 {
                    resetTransform()
                } else {
                    scale = min(2.5, maxScale)
                    baseScale = scale
                    offset = .zero
                    baseOffset = .zero
                }
            }
        }
    }

    private func clamp(_ value: CGSize, scale: CGFloat, image size: CGSize) -> CGSize {
        let maxX = max(0, (size.width * scale - size.width) / 2)
        let maxY = max(0, (size.height * scale - size.height) / 2)
        return CGSize(width: min(max(value.width, -maxX), maxX),
                      height: min(max(value.height, -maxY), maxY))
    }

    private func resetTransform() {
        scale = 1
        baseScale = 1
        offset = .zero
        baseOffset = .zero
    }

    // MARK: - 预设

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
                                HStack(spacing: 3) {
                                    Text(preset.title)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.7)
                                    if preset.showsPlusBadge {
                                        PlusBadge()
                                    }
                                }
                                .frame(maxWidth: .infinity)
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
                        .disabled(!isAvailable(preset) || processing != nil)
                        .opacity(isAvailable(preset) ? 1 : 0.45)
                        .accessibilityHint(accessibilityHint(for: preset))
                        .accessibilityLabel(preset.displayTitle)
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

    /// 带 Plus 徽标的预设要 DocRes 模型；没配置时置灰（去摩尔纹已移到阶段一，不在这里）。
    private func isAvailable(_ preset: EnhancePreset) -> Bool {
        !preset.requiresDocRes || paths.docres != nil
    }

    private func accessibilityHint(for preset: EnhancePreset) -> String {
        if preset.requiresDocRes, paths.docres == nil {
            return "请先在设置中配置图像增强模型"
        }
        return preset.subtitle
    }

    private func select(_ preset: EnhancePreset) {
        guard isAvailable(preset), processing == nil, selected != preset else { return }
        VLOCRLogging.note("扫描：选择增强预设\(preset.displayTitle)")
        selected = preset
        onSelectionChange(preset)
        notice = nil
        resetTransform()
        guard preset != .original else {
            preview = image
            return
        }
        if let cached = processor.cachedEnhancement(for: preset) {
            preview = cached
            VLOCRLogging.note("扫描：恢复增强缓存（\(preset.displayTitle)）")
            return
        }
        preview = image
        processing = Task { @MainActor in
            if preset.docResTask != nil {
                await models.load([.enhance], paths: paths)
            }
            guard !Task.isCancelled else { return }
            let result = await processor.enhance(image, preset: preset)
            guard !Task.isCancelled else { return }
            preview = result.image
            notice = result.notice
            processing = nil
        }
    }

    // MARK: - 单图调整

    private var adjustSheet: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("去摩尔纹", isOn: $adjustment.removeMoire)
                    Toggle("文本方向分类", isOn: $adjustment.textDirection)
                    Toggle("曲面展平", isOn: $adjustment.flattenCurve)
                } header: {
                    Text("单图处理调整")
                } footer: {
                    Text("仅作用于当前这张图片，默认值来自「设置 → 模型预设」。完成后按新开关从原图重新处理，再套用当前增强预设；未配置模型的步骤自动跳过。")
                }
            }
            .navigationTitle("调整")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showAdjust = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { applyAdjustment() }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func applyAdjustment() {
        showAdjust = false
        processing?.cancel()
        processing = Task { @MainActor in
            guard let result = await onAdjust(adjustment) else {
                notice = "未能按新开关重新处理，已保留当前结果。"
                processing = nil
                return
            }
            guard !Task.isCancelled else { return }
            onAdjustmentChange(adjustment)
            resetTransform()
            notice = nil
            if selected == .original {
                preview = result
            } else {
                let enhanced = await processor.enhance(result, preset: selected)
                guard !Task.isCancelled else { return }
                preview = enhanced.image
                notice = enhanced.notice
            }
            processing = nil
        }
    }

    /// 取消固定在预览左上角，半透明底保证压在图片上也看得清。
    private var cancelButton: some View {
        Button {
            processing?.cancel()
            VLOCRLogging.note("扫描：取消图像增强")
            onCancel()
        } label: {
            Label("取消", systemImage: "xmark.circle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(minHeight: 36)
                .background(Color.red.opacity(0.82), in: Capsule())
        }
        .buttonStyle(.plain)
        .padding(.top, 8)
        .padding(.leading, 16)
        .accessibilityLabel("取消扫描")
    }

    // MARK: - 底部操作条

    private var actionBar: some View {
        HStack(spacing: 10) {
            Button {
                processing?.cancel()
                VLOCRLogging.note("扫描：回到四角裁剪")
                onCrop()
            } label: {
                Label("裁剪", systemImage: "crop")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .background(Color.white.opacity(0.12), in: Capsule())
            }
            .accessibilityLabel("重新裁剪纸张边界")

            Button {
                VLOCRLogging.note("扫描：打开单图处理调整")
                showAdjust = true
            } label: {
                Label("调整", systemImage: "slider.horizontal.3")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .background(Color.white.opacity(0.12), in: Capsule())
            }
            .disabled(processing != nil)
            .opacity(processing == nil ? 1 : 0.5)
            .accessibilityLabel("调整本张图片的处理开关")

            Spacer(minLength: 8)

            Button {
                VLOCRLogging.note("扫描：采纳\(selected.displayTitle)，送入版面与 OCR：\(Int(preview.size.width))×\(Int(preview.size.height))")
                onApply(preview)
            } label: {
                Label("采纳", systemImage: "checkmark")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20)
                    .frame(minHeight: 44)
                    .background(.green, in: Capsule())
            }
            .disabled(processing != nil)
            .opacity(processing == nil ? 1 : 0.5)
            .accessibilityLabel("采纳当前增强结果")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}

/// DocRes 版本预设的标题徽标：黄底白字，固定在标题右侧。
private struct PlusBadge: View {
    var body: some View {
        Text("Plus")
            .font(.system(size: 9, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.35), radius: 0.5, y: 0.5)
            .padding(.horizontal, 3)
            .padding(.vertical, 1)
            .background(Color(red: 0.96, green: 0.76, blue: 0.08), in: Capsule())
            .fixedSize()
            .accessibilityHidden(true)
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
