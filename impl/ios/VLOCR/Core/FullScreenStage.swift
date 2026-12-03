//
//  FullScreenStage.swift
//  全屏页面容器：整屏铺满的只有背景，内容永远留在安全区内。
//
//  为什么要有这个文件：全屏页面（相机 / 四角裁剪 / 处理中 / 增强 / 加载遮罩）如果各自
//  手写「容器 .ignoresSafeArea() + 手算 safeAreaInsets」，在部分机型与呈现方式下顶部
//  inset 会读到 0，顶部按钮直接压到状态栏 / 灵动岛下面（见 docs/bugfix 与 03-ui-ux §安全区）。
//  统一用 FullScreenStage 包一层，新页面不会重犯：漏写安全区反而变得「更麻烦」。
//

import SwiftUI

/// 全屏深色舞台：`background` 出血铺满整屏，`content` 由 SwiftUI 正常留出安全区。
///
/// 使用约定（`scripts/check-safe-area.sh` 会静态检查前两条）：
/// 1. 内容层**不得**再 `.ignoresSafeArea()`；确实需要出血的视图（取景预览、与预览同坐标系的框线）
///    必须在该行写 `// safe-area: allow <理由>`；
/// 2. 页面**不得**手算 `safeAreaInsets`（不要 `GeometryReader` + `proxy.safeAreaInsets`）；
/// 3. 背景色差异用参数表达：全屏页面 `.black`，加载遮罩 `.black.opacity(0.35)`。
struct FullScreenStage<Content: View>: View {

    private let background: Color
    private let content: Content

    init(background: Color = .black, @ViewBuilder content: () -> Content) {
        self.background = background
        self.content = content()
    }

    var body: some View {
        ZStack {
            background.ignoresSafeArea()
            content
        }
    }
}
