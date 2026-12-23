import SwiftUI

/// 「识别」tab 首页：圆形摄像机主按钮 + 等宽并列的相册 / 文件入口 + 固定数量的最近项目 +
/// 底部「进入项目查看更多」按钮（切到「项目」tab，不再有滑动翻页交互）。
struct RecognizeView: View {
    @EnvironmentObject private var store: ModelStore
    @EnvironmentObject private var library: ProjectLibrary

    let takePhoto: () -> Void
    let selectPhotos: () -> Void
    let selectFiles: () -> Void
    let selectPDF: () -> Void
    let openProject: (UUID) -> Void

    /// 首页固定最多显示的最近项目数；其余在「项目」tab 里看。
    static let recentLimit = 5

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                cameraButton
                entryRow
                if !store.isReady { modelHint }
                if !library.projects.isEmpty { recentSection }
                allProjectsButton
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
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
        }
    }

    /// 首页最下方的固定入口：切到「项目」tab 查看全部项目。
    private var allProjectsButton: some View {
        Button {
            openProjectButton()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "folder")
                    .font(.system(size: 16))
                Text("进入项目查看更多")
                    .font(.system(size: 15, weight: .medium))
            }
            .foregroundStyle(Color.accentColor)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityHint("进入项目列表查看全部项目")
    }

    private func openProjectButton() {
        NotificationCenter.default.post(name: .vlocrShowProjectsTab, object: nil)
    }
}

extension Notification.Name {
    static let vlocrShowProjectsTab = Notification.Name("vlocr.showProjectsTab")
}
