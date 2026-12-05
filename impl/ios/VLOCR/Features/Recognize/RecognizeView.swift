import SwiftUI

/// 「识别」tab 首页：圆形摄像机主按钮 + 等宽并列的相册 / 文件入口 + 固定数量的最近项目。
///
/// 页面停在顶部时向下滑动，会像幻灯片一样滑入完整的最近项目列表（`RecentProjectsPage`）。
/// 那一页由 `RootView` 呈现 —— 它必须盖住首页导航栏与底部导航。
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
    /// 触发进入完整列表的最小下滑距离（pt）。
    static let swipeThreshold: CGFloat = 80

    /// 首页是否停在顶部：只有停在顶部时下滑才算「进入完整列表」，
    /// 否则会和「向下滚回顶部」混淆。
    @State private var atTop = true

    var body: some View {
        GeometryReader { outer in
            ScrollView {
                VStack(spacing: 20) {
                    ScrollTopSentinel()
                        .onPreferenceChange(ScrollTopKey.self) { sentinelTop in
                            atTop = sentinelTop >= outer.frame(in: .global).minY - 1
                        }
                    cameraButton
                    entryRow
                    if !store.isReady { modelHint }
                    if !library.projects.isEmpty { recentSection }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .simultaneousGesture(pullDown)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("识别")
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
                Text("下滑查看全部 \(library.projects.count) 个项目")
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

    // MARK: - 下滑进入完整列表

    private var pullDown: some Gesture {
        DragGesture(minimumDistance: 24)
            .onEnded { value in
                let height = value.translation.height
                guard atTop, height > Self.swipeThreshold,
                      abs(height) > abs(value.translation.width) else { return }
                withAnimation(.snappy) { showingAllProjects = true }
            }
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

/// 列表顶部哨兵的全局 minY：宿主拿它与自身顶边比较，判断列表是否停在顶部。
struct ScrollTopKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct ScrollTopSentinel: View {
    var body: some View {
        Color.clear
            .frame(height: 0)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: ScrollTopKey.self,
                                           value: proxy.frame(in: .global).minY)
                }
            }
    }
}
