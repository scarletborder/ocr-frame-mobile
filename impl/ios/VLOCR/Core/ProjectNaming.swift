//
//  ProjectNaming.swift
//  默认项目名：不同来源的原始材料使用不同前缀（iOS / Android 同一口径）。
//
//   本软件拍照            → 相机{date}
//   本软件上传图片        → 图片上传{date}
//   本软件上传 PDF        → 文件{原始名}-{date}
//   图片分享进入          → {起始软件名}图片分享{date}
//   PDF 分享进入          → {起始软件名}文件分享{date}
//
//  date 统一为 yyyy-MM-dd HH:mm（本地时区），两端保持一致。
//

import Foundation

enum ProjectOrigin: Equatable {
    case camera
    case imageUpload
    case pdfUpload(originalName: String)
    case sharedImage(sourceApp: String)
    case sharedPDF(sourceApp: String)

    func defaultProjectName(at date: Date = Date()) -> String {
        let stamp = ProjectNaming.dateString(date)
        switch self {
        case .camera:
            return "相机\(stamp)"
        case .imageUpload:
            return "图片上传\(stamp)"
        case .pdfUpload(let originalName):
            return "文件\(ProjectNaming.baseName(originalName))-\(stamp)"
        case .sharedImage(let sourceApp):
            return "\(ProjectNaming.sourceLabel(sourceApp))图片分享\(stamp)"
        case .sharedPDF(let sourceApp):
            return "\(ProjectNaming.sourceLabel(sourceApp))文件分享\(stamp)"
        }
    }
}

enum ProjectNaming {
    static func dateString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    /// 原始文件名 → 项目名里使用的基础名（去掉路径与扩展名）。
    static func baseName(_ originalName: String) -> String {
        let trimmed = originalName.trimmingCharacters(in: .whitespacesAndNewlines)
        let last = (trimmed as NSString).lastPathComponent
        let base = (last as NSString).deletingPathExtension
        return base.isEmpty ? "PDF" : base
    }

    /// 分享来源 App 名：取不到时统一回落到「系统」，避免出现空前缀。
    static func sourceLabel(_ sourceApp: String) -> String {
        let trimmed = sourceApp.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "系统" : trimmed
    }
}
