import SwiftUI

/// 列表排序口径。默认「更新时间」= 原「最近项目」顺序。
enum ProjectSort: String, CaseIterable, Identifiable {
    case name, created, updated

    var id: String { rawValue }

    var title: String {
        switch self {
        case .name: return "名称"
        case .created: return "创建时间"
        case .updated: return "更新时间"
        }
    }

    var systemImage: String {
        switch self {
        case .name: return "textformat"
        case .created: return "calendar"
        case .updated: return "clock"
        }
    }
}

struct ProjectsView: View {
    @EnvironmentObject private var library: ProjectLibrary
    @EnvironmentObject private var store: ModelStore

    let focusedProject: UUID?
    let openProject: (UUID) -> Void
    let addProject: () -> Void

    @State private var selecting = false
    @State private var selection: Set<UUID> = []
    @State private var showRemove = false
    @State private var showRename = false
    @State private var newName = ""
    @State private var searchText = ""
    @State private var showCreateBlank = false
    @State private var blankName = ""
    @State private var sort: ProjectSort = .updated

    var body: some View {
        ScrollViewReader { proxy in
            List(sortedProjects) { project in
                Button {
                    if selecting {
                        if !selection.insert(project.id).inserted { selection.remove(project.id) }
                    } else {
                        openProject(project.id)
                    }
                } label: {
                    HStack(spacing: 12) {
                        if selecting {
                            Image(systemName: selection.contains(project.id) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selection.contains(project.id) ? Color.accentColor : Color.secondary)
                                .accessibilityHidden(true)
                        }
                        ProjectRow(project: project,
                                   target: store.translationTargetCode,
                                   activeTask: library.activeTask)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection.contains(project.id) ? .isSelected : [])
                .id(project.id)
            }
            .task(id: focusedProject) {
                guard let focusedProject else { return }
                await Task.yield()
                if !Task.isCancelled { proxy.scrollTo(focusedProject, anchor: .center) }
            }
        }
        .overlay {
            if library.projects.isEmpty {
                ContentUnavailableView("还没有项目", systemImage: "folder")
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // 选择状态下把管理动作平铺到底部：重命名 / 删除（可用性同原「管理」菜单）。
            if selecting {
                ProjectSelectionToolbar(canRename: selection.count == 1,
                                        canRemove: !selection.isEmpty,
                                        rename: { beginRename() },
                                        remove: { showRemove = true })
            } else {
                ProjectAddButton(action: addProject, createBlank: { showCreateBlank = true })
            }
        }
        .navigationTitle("项目")
        // inline：标题与右上角的入口落在同一水平面上。
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "搜索项目名称")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if selecting {
                    Button("完成") { finishSelection() }
                } else {
                    Menu {
                        Button { startSelecting() } label: {
                            Label("选择", systemImage: "checkmark.circle")
                        }
                        Divider()
                        ForEach(ProjectSort.allCases) { option in
                            Button { sort = option } label: {
                                Label(option.title,
                                      systemImage: option == sort ? "checkmark" : option.systemImage)
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("更多")
                    .disabled(library.projects.isEmpty)
                }
            }
        }
        .alert("重命名项目", isPresented: $showRename) {
            TextField("项目名称", text: $newName)
            Button("保存") {
                if let id = selection.first, library.rename(id, to: newName) { finishSelection() }
            }
            .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("取消", role: .cancel) {}
        }
        .alert("新建空白项目", isPresented: $showCreateBlank) {
            TextField("项目名称", text: $blankName)
            Button("创建") {
                guard library.createEmpty(named: blankName) else { return }
                blankName = ""
            }
            .disabled(blankName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("取消", role: .cancel) { blankName = "" }
        }
        .confirmationDialog("移除所选的 \(selection.count) 个项目？", isPresented: $showRemove, titleVisibility: .visible) {
            Button("移除", role: .destructive) {
                library.remove(selection)
                finishSelection()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("项目会退出识别队列，材料和识别结果也会从设备上删除。")
        }
    }

    private var sortedProjects: [LocalProject] {
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = keyword.isEmpty
            ? library.projects
            : library.projects.filter { $0.name.localizedCaseInsensitiveContains(keyword) }
        switch sort {
        case .updated:
            return base.sorted {
                if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
                return $0.id.uuidString < $1.id.uuidString
            }
        case .created:
            return base.sorted {
                if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
                return $0.id.uuidString < $1.id.uuidString
            }
        case .name:
            return base.sorted {
                let order = $0.name.localizedStandardCompare($1.name)
                if order != .orderedSame { return order == .orderedAscending }
                return $0.id.uuidString < $1.id.uuidString
            }
        }
    }

    private func startSelecting() {
        selection.removeAll()
        selecting = true
    }

    private func beginRename() {
        guard selection.count == 1, let id = selection.first, let project = library.project(id) else { return }
        newName = project.name
        showRename = true
    }

    private func finishSelection() {
        selecting = false
        selection.removeAll()
    }
}

/// 选择状态下的底部气泡工具条：靠左悬浮的胶囊，只包住按钮本身，不占满宽度
/// （与「文件」App 选择态的工具条一致）。
struct ProjectSelectionToolbar: View {
    /// 与原「管理」菜单一致：只勾选一个项目时才能重命名。
    let canRename: Bool
    let canRemove: Bool
    let rename: () -> Void
    let remove: () -> Void

    /// 单个图标按钮的边长：胶囊高度 = 边长，圆角即全圆角。
    private static let itemSize: CGFloat = 52

    var body: some View {
        HStack(spacing: 0) {
            item(systemImage: "pencil",
                 label: "重命名",
                 enabled: canRename,
                 tint: .accentColor,
                 action: rename)
            separator
            item(systemImage: "trash",
                 label: "删除",
                 enabled: canRemove,
                 tint: .red,
                 action: remove)
        }
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.06)))
        .shadow(color: .black.opacity(0.14), radius: 12, x: 0, y: 4)
        // 胶囊靠左停靠，右侧留空：不把工具条拉成全宽。
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 16)
        .padding(.vertical, 8)
    }

    private var separator: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.12))
            .frame(width: 1, height: Self.itemSize * 0.44)
            .accessibilityHidden(true)
    }

    private func item(systemImage: String,
                      label: String,
                      enabled: Bool,
                      tint: Color,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(enabled ? tint : Color.secondary.opacity(0.45))
                .frame(width: Self.itemSize, height: Self.itemSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }
}

struct ProjectRow: View {
    let project: LocalProject
    /// 当前翻译目标语言 code（决定「已翻译」与 x/y 的口径）。
    let target: String
    /// 队列实际在跑的任务；nil 表示没有任何任务在跑（排队页即「已暂停」）。
    let activeTask: ProjectQueueTask?

    /// 副标题行的固定高度：单行 `.subheadline` 的行高。
    /// 页数文案与「进度条 + x/y 页」共用这一行，切换时 item 高度不变。
    private static let detailHeight: CGFloat = 20

    /// 本项目正在被队列处理的那条任务；nil = 没在跑（无任务 / 排队等待 / 已暂停）。
    private var recognizing: Bool { project.hasQueuedPages && activeTask == .recognize }
    private var translating: Bool { !recognizing && project.hasQueuedTranslations && activeTask == .translate }
    private var translationSummary: TranslationSummary { project.translationSummary(target: target) }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(project.name)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    // 最多两行，超出在第二行末尾省略。
                    .lineLimit(2)
                detailLine
                    .frame(height: Self.detailHeight, alignment: .center)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            ProjectStatusLabel(project: project, target: target, activeTask: activeTask)
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
    }

    /// 识别中 / 翻译中：页数换成「进度条 + x/y 页」（比例 = 已处理页 / 总页数）；其余状态沿用页数文案。
    @ViewBuilder
    private var detailLine: some View {
        if recognizing {
            progressLine(done: project.donePageCount, total: project.pageCount)
        } else if translating {
            progressLine(done: translationSummary.translated, total: translationSummary.translatable)
        } else {
            Text(project.pageCountLabel(translationTarget: target))
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func progressLine(done: Int, total: Int) -> some View {
        HStack(spacing: 8) {
            ProgressView(value: Double(done), total: Double(max(total, 1)))
                .progressViewStyle(.linear)
                .tint(.blue)
            Text("\(done)/\(total) 页")
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                // x/y 不参与压缩：宽度不够时让进度条缩短，而不是把数字截掉。
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

struct ProjectStatusLabel: View {
    let project: LocalProject
    let target: String
    let activeTask: ProjectQueueTask?

    private var status: (String, Color) {
        // 有排队页但队列没在跑 = 被另一条任务挤下或被导入让位，必须如实标「已暂停」。
        if project.hasQueuedPages {
            return activeTask == .recognize ? ("识别中", .blue) : ("识别已暂停", .orange)
        }
        if project.hasQueuedTranslations {
            return activeTask == .translate ? ("翻译中", .blue) : ("翻译已暂停", .orange)
        }
        if project.translationSummary(target: target).isComplete { return ("已翻译", .green) }
        if project.donePageCount == project.pageCount, project.pageCount > 0 { return ("已识别", .green) }
        return ("待识别", .yellow)
    }

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(status.1).frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(status.0).font(.subheadline.weight(.medium))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .foregroundStyle(.primary)
        .background(status.1.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
        .fixedSize(horizontal: true, vertical: false)
    }
}

struct ProjectAddButton: View {
    let action: () -> Void
    let createBlank: (() -> Void)?

    init(action: @escaping () -> Void, createBlank: (() -> Void)? = nil) {
        self.action = action
        self.createBlank = createBlank
    }

    var body: some View {
        Menu {
            Button("拍照识别") { action() }
            if let createBlank {
                Button("新建空白项目") { createBlank() }
            }
        } label: {
            Image(systemName: "plus")
                .font(.title2.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 52, height: 52)
                .background(Color.accentColor, in: Circle())
        }
        .accessibilityLabel("添加材料")
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.trailing, 16)
        .padding(.vertical, 8)
    }
}

extension LocalProject {
    /// 队列在跑（或暂停）时显示进度 x/y；翻译进度按**当前目标语言**统计。
    func pageCountLabel(translationTarget: String) -> String {
        if hasQueuedTranslations {
            let summary = translationSummary(target: translationTarget)
            return "\(summary.translated)/\(summary.translatable) 页"
        }
        if hasQueuedPages { return "\(donePageCount)/\(pageCount) 页" }
        return "\(pageCount) 页"
    }
}
