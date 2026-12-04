import PhotosUI
import SwiftUI
import UIKit

struct ProjectImport: Identifiable {
    enum Source {
        case camera
        case photos([PhotosPickerItem])
        case files([URL])

        var count: Int {
            switch self {
            case .camera: return 1
            case .photos(let items): return items.count
            case .files(let urls): return urls.count
            }
        }
    }

    let id = UUID()
    let projectID: UUID?
    let enqueue: Bool
    let source: Source
}

struct ProjectImportView: View {
    @EnvironmentObject private var library: ProjectLibrary
    @EnvironmentObject private var models: ScanModelHost

    let request: ProjectImport
    let paths: ScanModelPaths
    let finish: (UUID?, UUID?) -> Void

    @State private var index = 0
    @State private var image: UIImage?
    @State private var projectID: UUID?
    @State private var lastPage: UUID?
    @State private var saving = false
    @State private var error: String?
    @State private var unreadable = false

    private var isCamera: Bool {
        if case .camera = request.source { return true }
        return false
    }

    var body: some View {
        Group {
            if isCamera || image != nil {
                ScanFlowView(initialImage: image, captureFrameMode: paths.frameMode, models: models,
                             paths: paths, onCancel: close, onFinish: save)
                    .id(index)
            } else {
                FullScreenStage {
                    VStack(spacing: 16) {
                        if !unreadable { ProgressView().tint(.white) }
                        Text("第 \(index + 1) / \(request.source.count) 张图片")
                        Button("取消", action: close)
                    }
                    .foregroundStyle(.white)
                }
            }
        }
        .disabled(saving)
        .overlay {
            if saving { FullScreenStage(background: .black.opacity(0.4)) { ProgressView().tint(.white) } }
        }
        .task(id: index) { await loadImage() }
        .alert("无法导入图片", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            if unreadable { Button("跳过此图", action: advance) }
            Button(unreadable ? "结束导入" : "返回", role: .cancel) {
                if unreadable { close() }
            }
        } message: {
            Text(error ?? "")
        }
    }

    private func loadImage() async {
        guard !isCamera else { return }
        if index == 0, case .photos = request.source {
            VLOCRLogging.note("扫描：开始读取相册图片（\(request.source.count) 张）")
        }
        do {
            let data: Data?
            switch request.source {
            case .camera: return
            case .photos(let items): data = try await items[index].loadTransferable(type: Data.self)
            case .files(let urls):
                let url = urls[index]
                data = try await Task.detached(priority: .userInitiated) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    return try Data(contentsOf: url)
                }.value
            }
            guard !Task.isCancelled else { return }
            guard let data, let loaded = UIImage(data: data) else { throw CocoaError(.fileReadCorruptFile) }
            image = loaded
        } catch {
            guard !Task.isCancelled else { return }
            unreadable = true
            self.error = "第 \(index + 1) 张图片无法读取。"
            VLOCRLogging.note("扫描：图片读取失败，\(error.localizedDescription)", level: .warn)
        }
    }

    private func save(_ image: UIImage) {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                (projectID, lastPage) = try await library.append(image, to: projectID ?? request.projectID,
                                                                enqueue: request.enqueue)
                advance()
            } catch {
                self.error = "无法保存材料，请检查设备存储后重试。"
                VLOCRLogging.note("扫描：保存材料失败，\(error.localizedDescription)", level: .error)
            }
        }
    }

    private func advance() {
        guard index + 1 < request.source.count else { close(); return }
        image = nil
        unreadable = false
        index += 1
    }

    private func close() {
        finish(projectID, lastPage)
    }
}
