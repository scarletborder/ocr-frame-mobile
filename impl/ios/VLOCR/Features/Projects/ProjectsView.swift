import SwiftUI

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

    var body: some View {
        ScrollViewReader { proxy in
            List(library.recentProjects) { project in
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
            if !selecting { ProjectAddButton(action: addProject) }
        }
        .navigationTitle("项目")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(selecting ? "完成" : "选择") {
                    selecting.toggle()
                    selection.removeAll()
                }
                .disabled(library.projects.isEmpty && !selecting)
            }
            if selecting && !selection.isEmpty {
                ToolbarItem(placement: .topBarLeading) {
                    Menu("管理") {
                        if selection.count == 1, let id = selection.first, let project = library.project(id) {
                            Button("重命名", systemImage: "pencil") {
                                newName = project.name
                                showRename = true
                            }
                        }
                        Button(role: .destructive) { showRemove = true } label: {
                            Label("移除", systemImage: "trash")
                        }
                    }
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

    private func finishSelection() {
        selecting = false
        selection.removeAll()
    }
}

struct ProjectRow: View {
    let project: LocalProject
    /// 当前翻译目标语言 code（决定「已翻译」与 x/y 的口径）。
    let target: String
    /// 队列实际在跑的任务；nil 表示没有任何任务在跑（排队页即「已暂停」）。
    let activeTask: ProjectQueueTask?

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(project.name)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                Text(project.pageCountLabel(translationTarget: target))
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            ProjectStatusLabel(project: project, target: target, activeTask: activeTask)
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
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

    var body: some View {
        Button(action: action) {
            Image(systemName: "plus")
                .font(.title2.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 52, height: 52)
                .background(Color.accentColor, in: Circle())
        }
        .buttonStyle(.plain)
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
