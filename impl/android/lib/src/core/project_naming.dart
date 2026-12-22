/// 默认项目名：不同来源的原始材料使用不同前缀（iOS / Android 同一口径）。
///
///   本软件拍照            → 相机{date}
///   本软件上传图片        → 图片上传{date}
///   本软件上传 PDF        → 文件{原始名}-{date}
///   图片分享进入          → {起始软件名}图片分享{date}
///   PDF 分享进入          → {起始软件名}文件分享{date}
///
/// date 统一为 yyyy-MM-dd HH:mm（本地时区），与 iOS 保持一致。
class ProjectNaming {
  static String date(DateTime now) {
    String two(int value) => value.toString().padLeft(2, '0');
    return '${now.year.toString().padLeft(4, '0')}-${two(now.month)}-${two(now.day)} '
        '${two(now.hour)}:${two(now.minute)}';
  }

  static String camera([DateTime? now]) => '相机${date(now ?? DateTime.now())}';

  static String imageUpload([DateTime? now]) => '图片上传${date(now ?? DateTime.now())}';

  static String pdfUpload(String originalName, [DateTime? now]) =>
      '文件${baseName(originalName)}-${date(now ?? DateTime.now())}';

  static String sharedImage(String sourceApp, [DateTime? now]) =>
      '${sourceLabel(sourceApp)}图片分享${date(now ?? DateTime.now())}';

  static String sharedFile(String sourceApp, [DateTime? now]) =>
      '${sourceLabel(sourceApp)}文件分享${date(now ?? DateTime.now())}';

  /// 原始文件名 → 项目名里使用的基础名（去掉路径与扩展名）。
  static String baseName(String originalName) {
    var name = originalName.trim().replaceAll('\\', '/');
    final slash = name.lastIndexOf('/');
    if (slash >= 0) name = name.substring(slash + 1);
    final dot = name.lastIndexOf('.');
    if (dot > 0) name = name.substring(0, dot);
    name = name.trim();
    return name.isEmpty ? 'PDF' : name;
  }

  /// 分享来源 App 名：取不到时统一回落到「系统」，避免出现空前缀。
  static String sourceLabel(String? sourceApp) {
    final trimmed = (sourceApp ?? '').trim();
    return trimmed.isEmpty ? '系统' : trimmed;
  }
}
