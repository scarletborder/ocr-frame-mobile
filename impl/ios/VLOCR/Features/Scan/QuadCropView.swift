//
//  QuadCropView.swift
//  四顶点矫正页：拖动四个角点微调纸张边界。
//  左上 Cancel，右上「送入全图」，右下绿色「送入选中」。
//

import SwiftUI

struct QuadCropView: View {

    let image: UIImage
    let message: String
    @State private var quad: [CGPoint]

    let onCancel: () -> Void
    let onFull: () -> Void
    let onSelect: ([CGPoint]) -> Void

    init(image: UIImage, initialQuad: [CGPoint], message: String,
         onCancel: @escaping () -> Void,
         onFull: @escaping () -> Void,
         onSelect: @escaping ([CGPoint]) -> Void) {
        self.image = image
        self.message = message
        self._quad = State(initialValue: ScanFrameGeometry.isValid(initialQuad) ? initialQuad : ScanFrameGeometry.manualQuad)
        self.onCancel = onCancel
        self.onFull = onFull
        self.onSelect = onSelect
    }

    var body: some View {
        // 全屏画布 + 显式安全区内边距：不再依赖父视图是否忽略安全区，
        // 顶部按钮与系统状态栏（刘海 / 灵动岛）永远留出间距。
        GeometryReader { proxy in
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
            .padding(.top, proxy.safeAreaInsets.top + 8)
            .padding(.bottom, max(proxy.safeAreaInsets.bottom, 8))
            .frame(width: proxy.size.width, height: proxy.size.height)
            .background(Color.black)
        }
        .ignoresSafeArea()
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

            Button(action: onFull) {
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
        Image(uiImage: image)
            .resizable()
            .scaledToFit()
            .overlay {
                GeometryReader { geo in
                    let pts = quad.map { CGPoint(x: $0.x * geo.size.width, y: $0.y * geo.size.height) }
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
                                            var adjusted = quad
                                            adjusted[index] = CGPoint(x: x, y: y)
                                            if ScanFrameGeometry.isValid(adjusted) { quad = adjusted }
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
        HStack {
            Spacer()
            Button {
                onSelect(quad)
            } label: {
                Label("送入选中", systemImage: "checkmark")
                    .font(.headline)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 12)
                    .background(.green, in: Capsule())
                    .foregroundStyle(.white)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }
}
