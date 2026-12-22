import PhotosUI
import SwiftUI
import UIKit

struct ProjectImport: Identifiable {
    enum Source {
        case camera
        case photos([PhotosPickerItem])
        case files([URL])
        /// 已由 PDF 渲染或分享扩展解出的图片（逐张走扫描流程）。
        case images([UIImage])

        var count: Int {
            switch self {
            case .camera: return 1
            case .photos(let items): return items.count
            case .files(let urls): return urls.count
            case .images(let images): return images.count
            }
        }
    }

    let id = UUID()
    let projectID: UUID?
    let enqueue: Bool
    let source: Source
    let origin: ProjectOrigin
    let defaultName: String

    init(projectID: UUID?, enqueue: Bool, source: Source, origin: ProjectOrigin) {
        self.projectID = projectID
        self.enqueue = enqueue
        self.source = source
        self.origin = origin
        self.defaultName = origin.defaultProjectName(at: Date())
    }
}

struct ProjectImportView: View {
    @EnvironmentObject private var library: ProjectLibrary
    @EnvironmentObject private var models: ScanModelHost

    let request: ProjectImport
    let paths: ScanModelPaths
    let projectSettings: ProjectScanSettings?
    /// `cancelled == true` 表示用户主动结束导入：已保存的页留在库里，但不再导航过去。
    let finish: (UUID?, UUID?, Bool) -> Void

    @State private var index = 0
    @State private var image: UIImage?
    @State private var projectID: UUID?
    @State private var lastPage: UUID?
    @State private var saving = false
    @State private var error: ImportError?
    @State private var unreadable = false
    /// 保存失败时留一张图用于「重试」。
    @State private var retryImage: UIImage?

    private struct ImportError: Identifiable {
        let id = UUID()
        let message: String
        let kind: Kind
        enum Kind: Equatable { case unreadable, saveFailed }
    }

    private var isCamera: Bool {
        if case .camera = request.source { return true }
        return false
    }

    var body: some View {
        Group {
            if isCamera || image != nil {
                ScanFlowView(initialImage: image, captureFrameMode: paths.frameMode, models: models,
                             paths: paths,
                             initialAdjustment: ScanProcessingAdjustment(paths: paths, projectSettings: projectSettings),
                             onCancel: { close(cancelled: true) }, onFinish: save)
                    .id(index)
            } else {
                FullScreenStage {
                    VStack(spacing: 16) {
                        if !unreadable { ProgressView().tint(.white) }
                        Text("第 \(index + 1) / \(request.source.count) 张图片")
                        Button("取消") { close(cancelled: true) }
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
        .alert(errorTitle, isPresented: errorPresented, presenting: error) { failure in
            switch failure.kind {
            case .unreadable:
                Button("跳过此图") { dismissError(); advance() }
                Button("结束导入", role: .cancel) { dismissError(); close(cancelled: true) }
            case .saveFailed:
                // 保存失败要给出真实原因（项目已移除 / 存储满），并给「重试」而不是空动作的「返回」。
                Button("重试") { dismissError(); retrySave() }
                Button("结束导入", role: .cancel) { dismissError(); close(cancelled: true) }
            }
        } message: { failure in
            Text(failure.message)
        }
    }

    private var errorTitle: String {
        error?.kind == .saveFailed ? "无法保存材料" : "无法导入图片"
    }

    private var errorPresented: Binding<Bool> {
        Binding(get: { error != nil }, set: { if !$0 { dismissError() } })
    }

    /// 清掉当前错误。按钮动作里先清再 advance，避免「下一张图又失败」时状态互相覆盖。
    private func dismissError() {
        error = nil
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
            case .images(let images):
                guard index < images.count else { return }
                image = images[index]
                return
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
            // 注意 `self.`：catch 里的 `error` 是捕获到的 Error，会遮蔽同名的 @State。
            self.error = ImportError(message: "第 \(index + 1) 张图片无法读取。", kind: .unreadable)
            VLOCRLogging.note("扫描：图片读取失败，\(error.localizedDescription)", level: .warn)
        }
    }

    private func save(_ image: UIImage) {
        guard !saving else { return }
        saving = true
        retryImage = image
        Task {
            defer { saving = false }
            do {
                (projectID, lastPage) = try await library.append(image, to: projectID ?? request.projectID,
                                                                enqueue: request.enqueue,
                                                                defaultName: request.defaultName)
                retryImage = nil
                advance()
            } catch {
                // 文案带上真实原因：项目被移除与存储满是两回事。
                // 注意 `self.`：catch 里的 `error` 是捕获到的 Error，会遮蔽同名的 @State。
                self.error = ImportError(message: error.localizedDescription, kind: .saveFailed)
                VLOCRLogging.note("扫描：保存材料失败，\(error.localizedDescription)", level: .error)
            }
        }
    }

    private func retrySave() {
        guard let retryImage else { return }
        save(retryImage)
    }

    private func advance() {
        guard index + 1 < request.source.count else { close(cancelled: false); return }
        image = nil
        unreadable = false
        index += 1
    }

    private func close(cancelled: Bool) {
        finish(projectID, lastPage, cancelled)
    }
}
