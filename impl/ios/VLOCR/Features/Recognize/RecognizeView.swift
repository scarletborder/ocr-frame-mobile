import SwiftUI

/// 「识别」tab 首页：圆形摄像机主按钮 + 等宽并列的相册 / 文件入口 + 固定数量的最近项目。
///
/// 在顶部**向下拉**会露出引导「继续下拉查看全部最近项目」，拉过阈值后完整最近项目列表
/// （`RecentProjectsPage`）像幻灯片一样从上方滑入。那一页由 `RootView` 呈现 ——
/// 它必须盖住首页导航栏与底部导航。
struct RecognizeView: View {
    @EnvironmentObject private var store: ModelStore
    @EnvironmentObject private var library: ProjectLibrary

    let takePhoto: () -> Void
    let selectPhotos: () -> Void
    let selectFiles: () -> Void
    let openProject: (UUID) -> Void
    @Binding var showingAllProjects: Bool

    /// 首页固定最多显示的最近项目数；其余在完整列表里看。
    static let recentLimit = 5
    /// 触发滑入完整列表所需的最小**下拉位移**（pt）。
    ///
    /// 位移取自列表实际被拉出的距离（滚动视图的橡皮筋回弹），不取手势 translation：
    /// 挂在外层的手势在滚动视图里方向会跟着内容一起变，上拉也会被算成正位移。
    static let pullThreshold: CGFloat = 80
    /// 内容区顶部内边距：哨兵静止时相对容器顶边的偏移。
    private static let topPadding: CGFloat = 12

    /// 当前被下拉出的距离（列表停在顶部并向下拉时 > 0）。
    @State private var pull: CGFloat = 0
    /// 本次下拉是否已经触发过：动画期间不再重复触发。
    @State private var didTrigger = false

    var body: some View {
        GeometryReader { outer in
            ScrollView {
                VStack(spacing: 20) {
                    ScrollTopSentinel()
                        .onPreferenceChange(ScrollTopKey.self) { sentinelTop in
                            updatePull(sentinelTop, containerTop: outer.frame(in: .global).minY)
                        }
                    cameraButton
                    entryRow
                    if !store.isReady { modelHint }
                    if !library.projects.isEmpty { recentSection }
                }
                .padding(.horizontal, 16)
                .padding(.top, Self.topPadding)
                .padding(.bottom, 24)
            }
            // 内容不足一屏时也要能下拉：否则短列表下根本没有位移可测。
            .scrollBounceBehavior(.always)
            .overlay(alignment: .top) { pullGuide }
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("识别")
        .onChange(of: showingAllProjects) { _, shown in
            guard !shown else { return }
            didTrigger = false
            pull = 0
        }
    }

    /// 下拉距离 = 哨兵被拉出静止位置多少；超过阈值就滑入完整列表。
    private func updatePull(_ sentinelTop: CGFloat, containerTop: CGFloat) {
        let distance = max(0, sentinelTop - (containerTop + Self.topPadding))
        guard distance != pull else { return }
        pull = distance
        guard distance > Self.pullThreshold, !didTrigger, !showingAllProjects else { return }
        didTrigger = true
        withAnimation(.snappy) { showingAllProjects = true }
    }

    /// 下拉时露出的引导：随下拉距离渐显，继续下拉即进入完整最近项目列表。
    private var pullGuide: some View {
        HStack(spacing: 6) {
            Image(systemName: "chevron.down")
            Text("继续下拉查看全部最近项目")
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.top, 10)
        .opacity(min(1, max(0, (pull - 12) / 24)))
        .allowsHitTesting(false)
        .accessibilityHidden(pull <= 12)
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
            entryButton("选择图片", systemImage: "photo.on.rectangle.angled", action: selectPhotos)
            entryButton("从文件选择", systemImage: "folder", action: selectFiles)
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
        Label("识别前请在设置中配置识别模型。", systemImage: "exclamationmark.circle")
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
            withAnimation(.snappy) { showingAllProjects = true }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.down")
                Text("下拉查看全部 \(library.projects.count) 个项目")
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
}

/// 首页向下滑动后滑入的完整最近项目列表（按更新时间倒序）。
///
/// 只做浏览与进入项目：多选 / 移除 / 重命名仍在「项目」tab。
struct RecentProjectsPage: View {
    @EnvironmentObject private var store: ModelStore
    @EnvironmentObject private var library: ProjectLibrary

    let openProject: (UUID) -> Void
    let close: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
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
    }
}

// MARK: - 滚动位置哨兵

/// 列表顶部哨兵的全局 minY：宿主拿它减去「静止位置」得到当前被下拉出的距离。
struct ScrollTopKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct ScrollTopSentinel: View {
    var body: some View {
        // 留 1pt：零高度视图在个别布局路径下拿不到几何信息，位移就测不出来。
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
