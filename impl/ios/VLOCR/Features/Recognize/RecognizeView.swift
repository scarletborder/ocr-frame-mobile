import SwiftUI

struct RecognizeView: View {
    @EnvironmentObject private var store: ModelStore
    @EnvironmentObject private var library: ProjectLibrary

    let takePhoto: () -> Void
    let selectPhotos: () -> Void
    let selectFiles: () -> Void
    let openProject: (UUID) -> Void

    var body: some View {
        List {
            Section {
                Button(action: takePhoto) {
                    Label("拍照识别", systemImage: "camera.fill")
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.borderedProminent)
                .listRowSeparator(.hidden)

                Button(action: selectPhotos) { Label("选择图片", systemImage: "photo.on.rectangle.angled") }
                Button(action: selectFiles) { Label("从文件选择", systemImage: "folder") }
                if !store.isReady {
                    Label("识别前请在设置中配置识别模型。", systemImage: "exclamationmark.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            if !library.projects.isEmpty {
                Section("最近项目") {
                    ForEach(library.recentProjects.prefix(5)) { project in
                        Button { openProject(project.id) } label: {
                            ProjectRow(project: project,
                                       target: store.translationTargetCode,
                                       activeTask: library.activeTask)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .navigationTitle("识别")
    }
}
