//
//  ShareViewController.swift
//  iOS 分享扩展：把系统分享菜单里分享进来的图片 / PDF 写入 App Group 容器，
//  再通过 `vlocr://share?id=…` 打开主 App 的导入流程。
//
//  说明：iOS 分享扩展没有公开 API 读取「来源 App」名称，因此这里统一记为「系统」，
//  主 App 会生成「系统图片分享{date}」/「系统文件分享{date}」；Android 侧可解析
//  Intent referrer 得到真实来源 App 名。
//

import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {

    private static let appGroupID = "group.ai.ocrframe.vlocr"
    private static let inboxFolder = "ShareInbox"

    private let statusLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let closeButton = UIButton(type: .system)
    private var didStart = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        statusLabel.text = "正在发送到 VL 识别…"
        statusLabel.font = .preferredFont(forTextStyle: .body)
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0

        closeButton.setTitle("关闭", for: .normal)
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        closeButton.isHidden = true

        let stack = UIStackView(arrangedSubviews: [spinner, statusLabel, closeButton])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        spinner.startAnimating()
        preferredContentSize = CGSize(width: 320, height: 180)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didStart else { return }
        didStart = true
        startImport()
    }

    private func startImport() {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else {
            fail("没有可分享的内容。")
            return
        }
        let attachments = items.flatMap { $0.attachments ?? [] }
        guard !attachments.isEmpty else {
            fail("没有可分享的内容。")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let id = try self.savePayload(attachments: attachments)
                DispatchQueue.main.async {
                    self.openContainingApp(id: id)
                }
            } catch {
                DispatchQueue.main.async {
                    self.fail("无法导入分享内容：\(error.localizedDescription)")
                }
            }
        }
    }

    private enum ShareKind {
        case image
        case pdf
    }

    private struct Manifest: Codable {
        let id: String
        let kind: String
        let sourceApp: String
        let originalName: String?
        let files: [String]
        let createdAt: Date

        enum CodingKeys: String, CodingKey {
            case id, kind, files
            case sourceApp = "source_app"
            case originalName = "original_name"
            case createdAt = "created_at"
        }
    }

    private func savePayload(attachments: [NSItemProvider]) throws -> String {
        let pdfProviders = attachments.filter { isPDF($0) }
        let kind: ShareKind = pdfProviders.isEmpty ? .image : .pdf
        let providers = pdfProviders.isEmpty
            ? attachments.filter { isImage($0) }
            : pdfProviders
        guard !providers.isEmpty else {
            throw VLError("仅支持导入图片或 PDF 文件。")
        }

        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupID) else {
            throw VLError("无法访问共享存储，请确认 App Group 配置正确。")
        }
        let id = UUID().uuidString
        let directory = container
            .appendingPathComponent(Self.inboxFolder, isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        var savedFiles: [String] = []
        var originalName: String?
        for (index, provider) in providers.enumerated() {
            let typeID = preferredTypeIdentifier(for: provider, kind: kind)
            let data = try loadData(provider: provider, typeID: typeID)
            let suggested = provider.suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fileName: String
            if kind == .pdf {
                let name = sanitizeFileName(suggested ?? "document.pdf")
                let pdfName = name.lowercased().hasSuffix(".pdf") ? name : "\(name).pdf"
                originalName = pdfName
                fileName = "\(index)-\(pdfName)"
            } else {
                let ext = fileExtension(for: typeID)
                fileName = "\(index).\(ext)"
            }
            let target = directory.appendingPathComponent(fileName)
            try data.write(to: target, options: .atomic)
            savedFiles.append(fileName)
        }

        let manifest = Manifest(id: id,
                                kind: kind == .pdf ? "pdf" : "image",
                                sourceApp: "系统",
                                originalName: originalName,
                                files: savedFiles,
                                createdAt: Date())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(manifest).write(to: directory.appendingPathComponent("manifest.json"), options: .atomic)
        return id
    }

    private func isPDF(_ provider: NSItemProvider) -> Bool {
        provider.hasItemConformingToTypeIdentifier(UTType.pdf.identifier)
            || provider.registeredTypeIdentifiers.contains { UTType($0)?.conforms(to: .pdf) == true }
    }

    private func isImage(_ provider: NSItemProvider) -> Bool {
        provider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
            || provider.registeredTypeIdentifiers.contains { UTType($0)?.conforms(to: .image) == true }
    }

    private func preferredTypeIdentifier(for provider: NSItemProvider, kind: ShareKind) -> String {
        let target: UTType = kind == .pdf ? .pdf : .image
        if let match = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: target) == true }) {
            return match
        }
        return target.identifier
    }

    private func loadData(provider: NSItemProvider, typeID: String) throws -> Data {
        let semaphore = DispatchSemaphore(value: 0)
        var data: Data?
        var error: Error?
        provider.loadDataRepresentation(forTypeIdentifier: typeID) { loaded, failure in
            data = loaded
            error = failure
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 30)
        if let data, !data.isEmpty { return data }

        // 某些来源只提供文件表示（例如「文件」App）；再从临时文件读一次。
        let fileSemaphore = DispatchSemaphore(value: 0)
        var fileData: Data?
        var fileError: Error?
        provider.loadFileRepresentation(forTypeIdentifier: typeID) { url, failure in
            if let url {
                fileData = try? Data(contentsOf: url)
            }
            fileError = failure
            fileSemaphore.signal()
        }
        _ = fileSemaphore.wait(timeout: .now() + 30)
        if let fileData, !fileData.isEmpty { return fileData }
        throw error ?? fileError ?? VLError("分享的文件无法读取。")
    }

    private func fileExtension(for typeID: String) -> String {
        if let type = UTType(typeID), let ext = type.preferredFilenameExtension, !ext.isEmpty {
            return ext
        }
        return "jpg"
    }

    private func sanitizeFileName(_ name: String) -> String {
        let last = (name as NSString).lastPathComponent
        let cleaned = last.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "document.pdf" : cleaned
    }

    private func openContainingApp(id: String) {
        guard let url = URL(string: "vlocr://share?id=\(id)") else {
            fail("无法生成打开链接。")
            return
        }
        extensionContext?.open(url) { [weak self] success in
            DispatchQueue.main.async {
                guard let self else { return }
                if success {
                    self.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
                } else {
                    self.fail("已准备好导入内容，请手动打开「VL 识别」完成导入。")
                }
            }
        }
    }

    private func fail(_ message: String) {
        spinner.stopAnimating()
        statusLabel.text = message
        closeButton.isHidden = false
    }

    @objc private func closeTapped() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}

private struct VLError: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    init(_ message: String) {
        self.message = message
    }
}
