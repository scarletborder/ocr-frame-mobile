//
//  QuickTranslateView.swift
//  全屏无边框原位翻译页（iOS 无法画全局透明悬浮窗，用整屏截图 + 原位译文层实现）。
//
//  体验：先把原截图 0 延迟铺满屏幕，再显示轻量加载态；识别/翻译完成后
//  把透明译文层淡入。支持长按对比原文、双指缩放、点击译文复制、关闭清理。
//

import SwiftUI
import UIKit

struct QuickTranslateView: View {

    @EnvironmentObject private var store: ModelStore
    @EnvironmentObject private var stages: ModelStageDirector
    @EnvironmentObject private var library: ProjectLibrary

    let request: QuickTranslateRequest
    let onClose: () -> Void

    @State private var items: [QuickOverlayItem] = []
    @State private var overlayImage: UIImage?
    @State private var resultTargetName: String?
    @State private var statusText = "正在识别…"
    @State private var errorMessage: String?
    @State private var isLoading = true
    @State private var overlayOpacity: Double = 0
    @State private var showOriginal = false
    @State private var scale: CGFloat = 1
    @State private var baseScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var baseOffset: CGSize = .zero
    @State private var toastText: String?
    @State private var didStart = false

    private let minScale: CGFloat = 1
    private let maxScale: CGFloat = 6

    var body: some View {
        FullScreenStage(background: .black) {
            ZStack {
                GeometryReader { geo in
                    let fitted = fittedSize(in: geo.size)
                    content(size: fitted)
                        .scaleEffect(scale)
                        .offset(offset)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .simultaneousGesture(magnifyGesture)
                        .simultaneousGesture(panGesture)
                }
                .ignoresSafeArea() // safe-area: allow 截图需与屏幕 1:1 铺满，交互控件留在安全区

                VStack(spacing: 0) {
                    topBar
                    Spacer()
                    bottomBar
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .interactiveDismissDisabled(true)
        .onAppear {
            guard !didStart else { return }
            didStart = true
            if let preloaded = request.preloaded {
                items = preloaded.items
                overlayImage = preloaded.overlayImage
                resultTargetName = preloaded.targetName
                isLoading = false
                overlayOpacity = 1
            } else {
                Task { await runPipeline() }
            }
        }
        .overlay(alignment: .bottom) {
            if let toastText {
                Text(toastText)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.72), in: Capsule())
                    .padding(.bottom, 86)
                    .transition(.opacity)
            }
        }
    }

    // MARK: - 内容

    private func fittedSize(in container: CGSize) -> CGSize {
        let imageSize = request.image.size
        guard imageSize.width > 0, imageSize.height > 0, container.width > 0, container.height > 0 else {
            return container
        }
        let ratio = min(container.width / imageSize.width, container.height / imageSize.height)
        return CGSize(width: imageSize.width * ratio, height: imageSize.height * ratio)
    }

    private func content(size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            Image(uiImage: request.image)
                .resizable()
                .interpolation(.high)
                .frame(width: size.width, height: size.height)
            if let overlayImage {
                Image(uiImage: overlayImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: size.width, height: size.height)
                    .opacity(showOriginal ? 0 : overlayOpacity)
            }
        }
        .frame(width: size.width, height: size.height)
        .contentShape(Rectangle())
        .gesture(
            SpatialTapGesture()
                .onEnded { value in
                    handleTap(at: value.location, size: size)
                }
        )
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.25, maximumDistance: 60)
                .onChanged { pressing in
                    guard overlayImage != nil else { return }
                    withAnimation(.easeOut(duration: 0.12)) { showOriginal = pressing }
                }
                .onEnded { _ in
                    withAnimation(.easeOut(duration: 0.16)) { showOriginal = false }
                }
        )
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(.black.opacity(0.58), in: Circle())
            }
            .accessibilityLabel("关闭")
            Spacer()
            Text("\(request.preloaded == nil ? "屏幕翻译" : "屏幕翻译预览") · \(resultTargetName ?? store.translationTargetLanguage.name)")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.black.opacity(0.58), in: Capsule())
            Spacer()
            Color.clear.frame(width: 40, height: 40)
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 8) {
            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 12))
            } else if isLoading {
                HStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text(statusText)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.black.opacity(0.68), in: Capsule())
            } else {
                Text("长按对比原文 · 双指缩放 · 点击译文复制")
                    .font(.caption)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.58), in: Capsule())
            }
        }
    }

    // MARK: - 手势

    private var magnifyGesture: some Gesture {
        MagnificationGesture()
            .onChanged { value in
                scale = min(maxScale, max(minScale, baseScale * value))
            }
            .onEnded { _ in
                baseScale = scale
                if scale <= minScale + 0.001 {
                    scale = 1
                    baseScale = 1
                    offset = .zero
                    baseOffset = .zero
                }
            }
    }

    private var panGesture: some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { value in
                guard scale > 1.001 else { return }
                offset = CGSize(width: baseOffset.width + value.translation.width,
                                height: baseOffset.height + value.translation.height)
            }
            .onEnded { _ in
                baseOffset = offset
            }
    }

    private func handleTap(at point: CGPoint, size: CGSize) {
        guard !items.isEmpty, size.width > 0, size.height > 0 else { return }
        let imageScaleX = request.image.size.width / size.width
        let imageScaleY = request.image.size.height / size.height
        let imagePoint = CGPoint(x: point.x * imageScaleX, y: point.y * imageScaleY)
        guard let item = items.first(where: { $0.bbox.insetBy(dx: -4, dy: -4).contains(imagePoint) }) else {
            return
        }
        UIPasteboard.general.string = item.translatedText
        showToast("已复制译文")
    }

    private func showToast(_ text: String) {
        toastText = text
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            if toastText == text { toastText = nil }
        }
    }

    // MARK: - 管线

    private func runPipeline() async {
        do {
            let target = store.translationTargetLanguage
            let output = try await QuickTranslatePipeline.run(image: request.image,
                                                              target: target,
                                                              stages: stages,
                                                              library: library) { text in
                statusText = text
            }
            items = output.items
            guard !output.items.isEmpty else {
                isLoading = false
                errorMessage = "画面中没有可翻译的文字。"
                return
            }
            statusText = "正在绘制译文…"
            let rendered = await Task.detached(priority: .userInitiated) {
                QuickTranslateRenderer.renderOverlay(image: request.image, items: output.items)
            }.value
            guard let rendered else {
                isLoading = false
                errorMessage = "无法生成译文覆盖层，请重试。"
                return
            }
            overlayImage = rendered
            resultTargetName = target.name
            isLoading = false
            QuickTranslateCoordinator.shared.saveLastResult(original: request.image,
                                                            overlay: rendered,
                                                            items: output.items,
                                                            targetName: target.name)
            withAnimation(.easeInOut(duration: 0.35)) {
                overlayOpacity = 1
            }
            VLOCRLogging.note(String(format: "屏幕翻译：%d 块，识别 %.2fs，翻译 %.2fs",
                                     output.items.count, output.ocrSeconds, output.translateSeconds))
        } catch {
            isLoading = false
            errorMessage = error.localizedDescription
            VLOCRLogging.note("屏幕翻译失败：\(error.localizedDescription)", level: .error)
        }
    }
}
