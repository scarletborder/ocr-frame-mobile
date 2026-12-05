//
//  QuadCropView.swift
//  四顶点矫正页：拖动四个角点微调纸张边界，可先用旋转条把页面摆正。
//  左上 Cancel，右上「送入全图」，底部「旋转拖拽条（-180°…180°）+ 采纳」。
//
//  本页展示的图是**方向分类旋转后的原图**（`ScanFlowView.base`）：四角与手动角度都记在
//  这张图的坐标系里，旋转只是叠加在它之上的仿射变换，采纳后裁剪的也是旋转后的图。
//

import SwiftUI

struct QuadCropView: View {

    /// 方向分类旋转后的原图：四角与旋转角度的坐标系基准。
    let image: UIImage
    let processor: ScanProcessor
    let message: String
    /// `image` 坐标系下的四角（唯一真相；旋转不改它，只在显示时映射）。
    @State private var quad: [CGPoint]
    /// 手动旋转角度（逆时针，与方向模型同一语义）。
    @State private var degrees: CGFloat
    /// 旋转后的预览图；角度为 0 时就是 `image`，不必额外生成。
    @State private var displayImage: UIImage?
    /// `image` 的降采样副本：旋转预览只在它上面做重采样，拖动才跟手。
    @State private var smallImage: UIImage?
    @State private var rotationTask: Task<Void, Never>?

    let onCancel: () -> Void
    /// 送入全图：带上当前手动旋转角度，角度不能因为不裁剪而丢。
    let onFull: (CGFloat) -> Void
    /// 采纳：`quad` 为 `image` 坐标系下的四角，`degrees` 为手动旋转角度。
    let onApply: ([CGPoint], CGFloat) -> Void

    init(image: UIImage, processor: ScanProcessor, initialQuad: [CGPoint], initialDegrees: CGFloat,
         message: String,
         onCancel: @escaping () -> Void,
         onFull: @escaping (CGFloat) -> Void,
         onApply: @escaping ([CGPoint], CGFloat) -> Void) {
        self.image = image
        self.processor = processor
        self.message = message
        self._quad = State(initialValue: ScanFrameGeometry.isValid(initialQuad) ? initialQuad : ScanFrameGeometry.manualQuad)
        self._degrees = State(initialValue: initialDegrees)
        self.onCancel = onCancel
        self.onFull = onFull
        self.onApply = onApply
    }

    /// 旋转后画布上的四角：显示与拖拽都用它，`quad` 只在拖拽结束时反映射回去。
    private var displayQuad: [CGPoint] {
        degrees == 0 ? quad : ScanFrameGeometry.rotatedQuad(quad, degrees: degrees, size: image.size)
    }

    /// 拖拽条取值：**顺时针为正**（向右拖页面顺时针转），内部换算成逆时针角度。
    private var sliderValue: Binding<Double> {
        Binding(get: { -Double(degrees) }, set: { degrees = CGFloat(-$0) })
    }

    var body: some View {
        // 背景出血、内容留安全区，统一交给 FullScreenStage（见 Core/FullScreenStage.swift），
        // 不再手算 inset：✕ 与「送入全图」永远不会压到状态栏 / 灵动岛。
        FullScreenStage {
            VStack(spacing: 0) {
                topBar
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
                Spacer(minLength: 0)
                editor
                Spacer(minLength: 0)
                bottomBar
            }
        }
        .task {
            smallImage = await processor.downsampled(image)
            refreshPreview()
        }
        .onChange(of: degrees) { _, _ in refreshPreview() }
        .onDisappear { rotationTask?.cancel() }
    }

    private var topBar: some View {
        HStack {
            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.headline)
                    .padding(10)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("取消")

            Spacer()

            Button { onFull(degrees) } label: {
                Text("送入全图")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var editor: some View {
        Image(uiImage: displayImage ?? image)
            .resizable()
            .scaledToFit()
            .overlay {
                GeometryReader { geo in
                    let pts = displayQuad.map { CGPoint(x: $0.x * geo.size.width, y: $0.y * geo.size.height) }
                    ZStack {
                        Path { path in
                            guard pts.count == 4 else { return }
                            path.move(to: pts[0])
                            path.addLine(to: pts[1])
                            path.addLine(to: pts[2])
                            path.addLine(to: pts[3])
                            path.closeSubpath()
                        }
                        .stroke(.green, lineWidth: 2)

                        ForEach(0..<4, id: \.self) { index in
                            Circle()
                                .fill(.green)
                                .frame(width: 22, height: 22)
                                .overlay(Circle().stroke(.white, lineWidth: 2))
                                .position(pts[index])
                                .gesture(
                                    DragGesture(coordinateSpace: .named("crop-image"))
                                        .onChanged { value in
                                            guard geo.size.width > 0, geo.size.height > 0 else { return }
                                            let x = min(max(value.location.x / geo.size.width, 0), 1)
                                            let y = min(max(value.location.y / geo.size.height, 0), 1)
                                            var adjusted = displayQuad
                                            adjusted[index] = CGPoint(x: x, y: y)
                                            // 合法性按原图坐标系判定：旋转会放大画布，
                                            // 在放大后的画布上判面积会把小页面误杀。
                                            let mapped = degrees == 0
                                                ? adjusted
                                                : ScanFrameGeometry.inverseRotatedQuad(adjusted, degrees: degrees, size: image.size)
                                            if ScanFrameGeometry.isValid(mapped) { quad = mapped }
                                        }
                                )
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .coordinateSpace(name: "crop-image")
                }
            }
            .padding(.horizontal, 12)
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Slider(value: sliderValue, in: -180...180, step: 1)
                .tint(.green)
                .accessibilityLabel("旋转角度")
                .accessibilityValue("\(Int(sliderValue.wrappedValue))°")

            Text("\(Int(sliderValue.wrappedValue))°")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.white)
                .frame(minWidth: 48, alignment: .trailing)
                .contentShape(Rectangle())
                .onTapGesture { sliderValue.wrappedValue = 0 }
                .accessibilityHidden(true)

            Button {
                onApply(quad, degrees)
            } label: {
                Label("采纳", systemImage: "checkmark")
                    .font(.headline)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 12)
                    .background(Color.green, in: Capsule())
                    .foregroundStyle(.white)
            }
            .accessibilityLabel("采纳当前选区")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    /// 旋转预览只跑在降采样副本上；采纳后由 `ScanFlowView` 用全分辨率重新旋转并裁剪，
    /// 归一化坐标两边一致。
    private func refreshPreview() {
        rotationTask?.cancel()
        guard degrees != 0 else {
            displayImage = nil
            return
        }
        let target = degrees
        let source = smallImage ?? image
        rotationTask = Task { @MainActor in
            let rotated = await processor.rotated(source, degrees: target)
            guard !Task.isCancelled, degrees == target else { return }
            displayImage = rotated
        }
    }
}
