import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class SharedFile {
  const SharedFile({required this.path, required this.name, required this.mime});

  final String path;
  final String name;
  final String mime;

  bool get isPdf =>
      mime.toLowerCase() == 'application/pdf' || name.toLowerCase().endsWith('.pdf');
}

class SharePayload {
  const SharePayload({required this.sourceApp, required this.files});

  final String sourceApp;
  final List<SharedFile> files;
}

/// 原生平台桥接（Android）：系统分享菜单入口 + PDF 逐页渲染。
///
/// iOS 原生 App（impl/ios）的分享扩展在主工程内直接处理；
/// Flutter 版 iOS 外壳暂未注入分享扩展，这里在非 Android 平台返回空结果。
class PlatformBridge {
  static const MethodChannel _channel = MethodChannel('ai.ocrframe.vlocr/platform');
  static VoidCallback? onShareIntent;
  static VoidCallback? onQuickControlOpen;
  static bool _handlerInstalled = false;

  static void installShareHandler() {
    if (_handlerInstalled || !Platform.isAndroid) return;
    _handlerInstalled = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onShareIntent') {
        onShareIntent?.call();
      } else if (call.method == 'onQuickControlOpen') {
        onQuickControlOpen?.call();
      }
      return null;
    });
  }

  /// 冷启动时由磁贴 / 通知带 `quick_control_open` 拉起 App，启动后消费一次。
  static Future<bool> consumeQuickControlOpen() async {
    if (!Platform.isAndroid) return false;
    installShareHandler();
    try {
      return await _channel.invokeMethod<bool>('consumeQuickControlOpen') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<SharePayload?> consumeShareIntent() async {
    if (!Platform.isAndroid) return null;
    installShareHandler();
    final result = await _channel.invokeMethod<Map<Object?, Object?>>('consumeShareIntent');
    if (result == null) return null;
    final rawFiles = result['files'];
    final files = <SharedFile>[];
    if (rawFiles is List) {
      for (final raw in rawFiles) {
        if (raw is Map) {
          final path = raw['path'] as String?;
          final name = raw['name'] as String? ?? '';
          final mime = raw['mime'] as String? ?? '';
          if (path != null && path.isNotEmpty) {
            files.add(SharedFile(path: path, name: name, mime: mime));
          }
        }
      }
    }
    final sourceApp = result['sourceApp'] as String? ?? '系统';
    if (files.isEmpty) return null;
    return SharePayload(sourceApp: sourceApp, files: files);
  }

  static Future<List<String>> renderPdf(String path) async {
    if (!Platform.isAndroid) {
      throw UnsupportedError('当前平台暂不支持 PDF 导入。');
    }
    final result = await _channel.invokeMethod<List<Object?>>('renderPdf', {'path': path});
    if (result == null) return const [];
    return result.whereType<String>().toList(growable: false);
  }

  /// 用系统浏览器打开外部链接（模型许可证受限时跳转转换脚本仓库）。
  static Future<bool> openUrl(String url) async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('openUrl', {'url': url}) ?? false;
    } catch (_) {
      return false;
    }
  }
}
