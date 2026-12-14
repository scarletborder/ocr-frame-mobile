import SwiftUI

/// 「识别」tab 首页：圆形摄像机主按钮 + 等宽并列的相册 / 文件入口 + 固定数量的最近项目。
///
/// 手势口径按**屏幕坐标**判定（与 Windows 侧体验对齐）：
/// - 首页「下滑」进入完整最近项目列表 = 指针从屏幕**底部往 y 减小方向**滑（自下而上）；
/// - 列表页「上滑」回首页 = 指针从屏幕**顶部往 y 增大方向**滑（自上而下）。
///
/// 因此列表从下方滑入（首页在上、完整列表在下的幻灯片顺序）；那一页由 `RootView` 呈现 ——
/// 它必须盖住首页导航栏与底部导航。
struct RecognizeView: View {
    @EnvironmentObject private var store: ModelStore
    @EnvironmentObject private var library: ProjectLibrary

    let takePhoto: () -> Void
    let selectPhotos: () -> Void
    let selectFiles: () -> Void
    let selectPDF: () -> Void
    let openProject: (UUID) -> Void
    @Binding var showingAllProjects: Bool

    /// 首页固定最多显示的最近项目数；其余在完整列表里看。
    static let recentLimit = 5
    /// 触发翻页所需的最小滑动距离（pt，屏幕坐标）。
    static let slideThreshold: CGFloat = 80
    /// 引导开始显现的滑动距离（pt）：低于它视为没在翻页。
    static let guideVisible: CGFloat = 12

    /// 正在进行中的翻页滑动距离（pt），驱动引导文案与显隐。
    @State private var drag: CGFloat = 0

    var body: some View {
        GeometryReader { _ in
            ScrollView {
                VStack(spacing: 20) {
                    cameraButton
                    entryRow
                    if !store.isReady { modelHint }
                    if !library.projects.isEmpty { recentSection }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .overlay(alignment: .bottom) { slideGuide }
        }
        // 挂在视口级容器上并用屏幕坐标：手势挂在 ScrollView 上时坐标系跟着内容走，方向会被反转。
        .simultaneousGesture(slideDown)
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("识别")
        .onChange(of: showingAllProjects) { _, shown in
            guard !shown else { return }
            drag = 0
        }
    }

    /// 首页「下滑」：屏幕坐标 y 减小（自下而上）超过阈值 → 松手翻到完整最近项目列表。
    ///
    /// **不**用「列表是否停在顶部」做门槛：拉得远时列表自己会滚动，一旦滚过顶部哨兵，
    /// 门槛就会翻转，把引导清掉、让松手也进不去。
    private var slideDown: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .onChanged { value in
                guard !showingAllProjects else { drag = 0; return }
                drag = max(0, value.startLocation.y - value.location.y)
            }
            .onEnded { value in
                let up = value.startLocation.y - value.location.y
                let sideways = abs(value.location.x - value.startLocation.x)
                drag = 0
                guard up > Self.slideThreshold, up > sideways, !showingAllProjects else { return }
                withAnimation(.snappy) { showingAllProjects = true }
            }
    }

    /// 滑动过程中露出的引导（文案随当前滑动距离切换，手往回退就退回上一档、再退即消失）：
    /// 未过阈值「继续向下查看全部最近项目」，过阈值「松开进入全部最新项目列表」。
    private var slideGuide: some View {
        let ready = drag > Self.slideThreshold
        return HStack(spacing: 6) {
            Image(systemName: ready ? "arrow.down.circle.fill" : "chevron.down")
            Text(ready ? "松开进入全部最新项目列表" : "继续向下查看全部最近项目")
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(ready ? Color.accentColor : Color.secondary)
        .padding(.bottom, 10)
        .opacity(min(1, max(0, (drag - Self.guideVisible) / 24)))
        .allowsHitTesting(false)
        .accessibilityHidden(drag <= Self.guideVisible)
    }

    // MARK: - 入口

    /// 主按钮：圆形 200，渐变 + 阴影（docs/03-ui-ux.md §4）。
    private var cameraButton: some View {
        Button(action: takePhoto) {
            VStack(spacing: 12) {
                Image(systemName: "camera.fill")
                    .font(.system(size: 42, weight: .semibold))
                Text("拍照识别")
                    .font(.system(size: 17, weight: .semibold))
            }
            .foregroundStyle(.white)
            .frame(width: 200, height: 200)
            .background(
                LinearGradient(colors: [Color.accentColor, Color.accentColor.opacity(0.72)],
                               startPoint: .topLeading,
                               endPoint: .bottomTrailing),
                in: Circle()
            )
            .shadow(color: Color.accentColor.opacity(0.3), radius: 16, y: 8)
        }
        .buttonStyle(.plain)
        .padding(.top, 8)
    }

    /// 次入口：两列等宽、间距 12，内容各自居中。
    private var entryRow: some View {
        HStack(spacing: 12) {
            imageSourceMenu
            entryButton("选择pdf", systemImage: "doc.text", action: selectPDF)
        }
    }

    private var imageSourceMenu: some View {
        Menu {
            Button("从相册选择", action: selectPhotos)
            Button("从文件选择", action: selectFiles)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 18))
                Text("选择图片")
                    .font(.system(size: 15, weight: .medium))
            }
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private func entryButton(_ title: String, systemImage: String,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 18))
                Text(title)
                    .font(.system(size: 15, weight: .medium))
            }
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
    }

    private var modelHint: some View {
        // 提示按当前识别方案给出：两条线缺的东西不同，别让用户去猜。
        Label(store.recognizeScheme == .ocr
              ? "传统 OCR 识别缺少文本检测 / 文本识别 / 字符表，请在设置中补齐。"
              : "识别前请在设置中配置识别模型。",
              systemImage: "exclamationmark.circle")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 最近项目

    private var recentSection: some View {
        let recent = Array(library.recentProjects.prefix(Self.recentLimit))
        return VStack(alignment: .leading, spacing: 12) {
            Text("最近项目")
                .font(.headline)
            VStack(spacing: 0) {
                ForEach(Array(recent.enumerated()), id: \.element.id) { index, project in
                    Button { openProject(project.id) } label: {
                        ProjectRow(project: project,
                                   target: store.translationTargetCode,
                                   activeTask: library.activeTask)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if index < recent.count - 1 {
                        Divider().padding(.leading, 16)
                    }
                }
            }
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
            if library.projects.count > recent.count { allProjectsHint }
        }
    }

    private var allProjectsHint: some View {
        Button {
            openProjectButton()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "folder")
                Text("进入项目，查看全部 \(library.projects.count) 个项目")
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("进入完整的最近项目列表")
    }

    /// 首页底部按钮直接切到「项目」tab；不再滑入覆盖层。
    private func openProjectButton() {
        NotificationCenter.default.post(name: .vlocrShowProjectsTab, object: nil)
    }
}

extension Notification.Name {
    static let vlocrShowProjectsTab = Notification.Name("vlocr.showProjectsTab")
}

/// 首页「下滑」后滑入的完整最近项目列表（按更新时间倒序）。
///
/// 「上滑」回首页 = 指针从屏幕**顶部往 y 增大方向**滑（自上而下），且列表必须停在顶部：
/// 已经往下滚过时的向下拖动只是普通滚动。
///
/// 只做浏览与进入项目：多选 / 移除 / 重命名仍在「项目」tab。
struct RecentProjectsPage: View {
    @EnvironmentObject private var store: ModelStore
    @EnvironmentObject private var library: ProjectLibrary

    let openProject: (UUID) -> Void
    let close: () -> Void

    @State private var atTop = true
    /// 正在进行中的返回滑动距离（pt），驱动引导文案与显隐。
    @State private var drag: CGFloat = 0

    var body: some View {
        NavigationStack {
            GeometryReader { outer in
                ScrollView {
                    VStack(spacing: 12) {
                        ScrollTopSentinel()
                            .onPreferenceChange(ScrollTopKey.self) { sentinelTop in
                                atTop = sentinelTop >= outer.frame(in: .global).minY - 1
                            }
                        ForEach(library.recentProjects) { project in
                            Button { openProject(project.id) } label: {
                                ProjectRow(project: project,
                                           target: store.translationTargetCode,
                                           activeTask: library.activeTask)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color(.secondarySystemGroupedBackground),
                                                in: RoundedRectangle(cornerRadius: 16))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 24)
                }
                .overlay(alignment: .top) { slideGuide }
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("最近项目")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: close) {
                        Label("收起", systemImage: "chevron.up")
                    }
                }
            }
        }
        .simultaneousGesture(slideUp)
    }

    /// 列表页「上滑」：屏幕坐标 y 增大（自上而下）超过阈值 → 松手回到首页。
    ///
    /// 仍要求列表停在顶部：已经往下滚过时，向下拖动只是普通滚动。
    private var slideUp: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .onChanged { value in
                guard atTop else { drag = 0; return }
                drag = max(0, value.location.y - value.startLocation.y)
            }
            .onEnded { value in
                let down = value.location.y - value.startLocation.y
                let sideways = abs(value.location.x - value.startLocation.x)
                drag = 0
                guard atTop, down > RecognizeView.slideThreshold, down > sideways else { return }
                close()
            }
    }

    /// 滑动过程中露出的引导（文案随当前滑动距离切换，手往回退就退回上一档、再退即消失）：
    /// 未过阈值「继续向上滑返回首页」，过阈值「松开返回首页」。
    private var slideGuide: some View {
        let ready = drag > RecognizeView.slideThreshold
        return HStack(spacing: 6) {
            Image(systemName: ready ? "arrow.up.circle.fill" : "chevron.up")
            Text(ready ? "松开返回首页" : "继续向上滑返回首页")
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(ready ? Color.accentColor : Color.secondary)
        .padding(.top, 10)
        .opacity(min(1, max(0, (drag - RecognizeView.guideVisible) / 24)))
        .allowsHitTesting(false)
        .accessibilityHidden(drag <= RecognizeView.guideVisible)
    }
}

// MARK: - 滚动位置哨兵

/// 列表顶部哨兵的全局 minY：宿主拿它与自身顶边比较，判断列表是否停在顶部。
struct ScrollTopKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct ScrollTopSentinel: View {
    var body: some View {
        // 留 1pt：零高度视图在个别布局路径下拿不到几何信息，位置就测不出来。
        Color.clear
            .frame(height: 1)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: ScrollTopKey.self,
                                           value: proxy.frame(in: .global).minY)
                }
            }
    }
}
