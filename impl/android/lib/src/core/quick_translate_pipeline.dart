import 'dart:async';
import 'dart:io';

import 'package:image/image.dart' as img;

import 'image_tools.dart';
import 'log_store.dart';
import 'model_stages.dart';
import 'model_store.dart';
import 'models.dart';
import 'ocr_recognize_pipeline.dart';
import 'presets.dart';
import 'project_library.dart';
import 'quick_translate_bridge.dart';
import 'recognize_pipeline.dart';
import 'translation_language.dart';
import 'translation_runner.dart';

/// 一键屏幕翻译的 Dart 侧编排：
///   截图事件 → 解码 / 框选裁剪 → 暂停项目队列 → 阶段二识别 → 卸载识别模型 →
///   阶段三翻译 → 逐块容错 → 把译文项回传原生绘制原位覆盖层。
///
/// 模型生命周期完全沿用 [ModelStageDirector] 的四槽位互斥，不引入第二套加载逻辑。
class QuickTranslatePipeline {
  QuickTranslatePipeline({
    required this.store,
    required this.stages,
    required this.library,
  });

  final ModelStore store;
  final ModelStageDirector stages;
  final ProjectLibrary library;

  static const _rtlCodes = <String>{
    'ar', 'fa', 'ps', 'ur', 'he', 'yi', 'sd', 'ckb', 'kk', 'ug',
  };

  bool _started = false;
  bool _busy = false;
  String _latestRequestId = '';
  Map<String, dynamic>? _pendingCapture;
  StreamSubscription<Map<String, dynamic>>? _subscription;

  void start() {
    if (_started || !Platform.isAndroid) return;
    _started = true;
    _subscription = QuickTranslateBridge.events.listen((event) {
      unawaited(_handleEvent(event));
    });
  }

  Future<void> dispose() async {
    await _subscription?.cancel();
    _subscription = null;
    _started = false;
  }

  Future<void> _handleEvent(Map<String, dynamic> event) async {
    final type = event['type'];
    switch (type) {
      case 'capture':
        final requestId = event['requestId'] as String? ?? '';
        _latestRequestId = requestId;
        _pendingCapture = event;
        if (_busy) return;
        await _drain();
      case 'config':
        await _applyConfig(event);
      case 'error':
        final code = event['code'] as String? ?? '';
        final message = event['message'] as String? ?? '';
        LogStore.instance.note('屏幕翻译：原生事件 $code $message', level: LogLevel.warn);
      default:
        break;
    }
  }

  Future<void> _applyConfig(Map<String, dynamic> event) async {
    final code = event['code'] as String?;
    if (code != null && code.isNotEmpty) {
      final language = TranslationLanguage.byCode(code) ?? TranslationLanguage.fallback();
      if (store.translationTargetCode != language.code) {
        await store.setTranslationTarget(language);
      }
    }
    final continuous = event['continuousEnabled'];
    if (continuous is bool) {
      await QuickTranslateBridge.saveContinuous(continuous);
    }
  }

  Future<void> _drain() async {
    if (_busy) return;
    _busy = true;
    try {
      while (_pendingCapture != null) {
        final event = _pendingCapture!;
        _pendingCapture = null;
        await _processCapture(event);
      }
    } finally {
      _busy = false;
    }
  }

  bool _isStale(String requestId) => _latestRequestId != requestId;

  Future<void> _processCapture(Map<String, dynamic> event) async {
    final requestId = event['requestId'] as String? ?? '';
    if (_isStale(requestId)) return;
    final path = event['path'] as String?;
    if (path == null || path.isEmpty) {
      await _showError(requestId, '没有收到屏幕截图，请重试。');
      return;
    }

    img.Image? full;
    try {
      final bytes = await File(path).readAsBytes();
      full = ImageTools.decode(bytes);
    } catch (error) {
      LogStore.instance.note('屏幕翻译：读取截图失败 $error', level: LogLevel.error);
    } finally {
      // 截图缓存文件读取后即清理，避免连续模式堆积。
      try {
        final file = File(path);
        if (file.existsSync()) file.deleteSync();
      } catch (_) {
        // ignore
      }
    }
    if (full == null) {
      await _showError(requestId, '无法读取屏幕截图，请重试。');
      return;
    }
    if (_isStale(requestId)) return;

    var offsetX = 0;
    var offsetY = 0;
    var input = full;
    final regionRaw = event['region'];
    if (regionRaw is List && regionRaw.length >= 4) {
      final left = (regionRaw[0] as num?)?.toInt() ?? 0;
      final top = (regionRaw[1] as num?)?.toInt() ?? 0;
      final right = (regionRaw[2] as num?)?.toInt() ?? 0;
      final bottom = (regionRaw[3] as num?)?.toInt() ?? 0;
      final x = left.clamp(0, full.width - 1);
      final y = top.clamp(0, full.height - 1);
      final r = right.clamp(x + 1, full.width);
      final b = bottom.clamp(y + 1, full.height);
      final width = r - x;
      final height = b - y;
      if (width >= 8 && height >= 8 && (width < full.width || height < full.height)) {
        offsetX = x;
        offsetY = y;
        input = img.copyCrop(full, x: x, y: y, width: width, height: height);
      }
    }

    var queueBusySet = false;
    try {
      await library.pauseActiveTask();
      stages.setQueueBusy(true);
      queueBusySet = true;
      if (_isStale(requestId)) return;

      await QuickTranslateBridge.updateProgress('正在识别屏幕文字…');
      final PageOutput output;
      try {
        await stages.pipeline();
        if (_isStale(requestId)) return;
        output = await _recognize(input);
      } catch (error) {
        LogStore.instance.note('屏幕翻译：识别失败 $error', level: LogLevel.error);
        await _showError(requestId, '无法识别屏幕文字，请先在设置中检查识别模型是否就绪。');
        return;
      }
      if (_isStale(requestId)) return;

      final candidates = output.blocks
          .where((block) =>
              block.isTextLike && block.recognized && block.text.trim().isNotEmpty)
          .toList(growable: false);
      if (candidates.isEmpty) {
        await _showError(requestId, '没有识别到可翻译的文字。');
        return;
      }

      final display = img.decodeImage(output.imagePng);
      final displayWidth = (display?.width ?? input.width).toDouble();
      final displayHeight = (display?.height ?? input.height).toDouble();
      final scaleX = displayWidth <= 0 ? 1.0 : input.width / displayWidth;
      final scaleY = displayHeight <= 0 ? 1.0 : input.height / displayHeight;
      final fullWidth = full.width.toDouble();
      final fullHeight = full.height.toDouble();

      await QuickTranslateBridge.updateProgress('正在加载翻译模型…');
      try {
        await stages.translator();
      } catch (error) {
        LogStore.instance.note('屏幕翻译：加载翻译模型失败 $error', level: LogLevel.error);
        await _showError(requestId, '翻译模型不可用，请先在设置中检查翻译模型。');
        return;
      }
      if (_isStale(requestId)) return;

      final target = store.translationTargetLanguage;
      final rtl = _rtlCodes.contains(target.code);
      final runner = TranslationRunner(model: store.translationName ?? '翻译模型');
      final items = <Map<String, Object?>>[];

      for (var index = 0; index < candidates.length; index++) {
        if (_isStale(requestId)) return;
        final block = candidates[index];
        await QuickTranslateBridge.updateProgress(
          '正在翻译 ${index + 1}/${candidates.length}…',
        );
        final original = block.text.trim();
        String translated;
        try {
          final result = await runner.translate(original, target);
          translated = result.$1.trim();
        } catch (error) {
          // 单块翻译失败保留原文（不绘制覆盖块），不影响其它块。
          LogStore.instance.note('屏幕翻译：单块翻译失败 $error', level: LogLevel.warn);
          continue;
        }
        if (translated.isEmpty) continue;

        final rect = block.bbox;
        final left = (rect.left * scaleX + offsetX).clamp(0.0, fullWidth);
        final top = (rect.top * scaleY + offsetY).clamp(0.0, fullHeight);
        final right = (rect.right * scaleX + offsetX).clamp(0.0, fullWidth);
        final bottom = (rect.bottom * scaleY + offsetY).clamp(0.0, fullHeight);
        final width = right - left;
        final height = bottom - top;
        if (width < 2 || height < 2) continue;

        final centerX = (left + right) / 2;
        final relative = fullWidth <= 0 ? 0.5 : centerX / fullWidth;
        final visual = relative < 0.38
            ? 'left'
            : relative > 0.62
                ? 'right'
                : 'center';
        final alignment = visual == 'center'
            ? 'center'
            : rtl
                ? (visual == 'left' ? 'end' : 'start')
                : (visual == 'left' ? 'start' : 'end');
        items.add(<String, Object?>{
          'id': 'block-$index',
          'bbox': <double>[left, top, width, height],
          'originalText': original,
          'translatedText': translated,
          'direction': rtl ? 'rtl' : 'ltr',
          'alignment': alignment,
          'rotationRad': 0.0,
        });
      }
      if (_isStale(requestId)) return;
      if (items.isEmpty) {
        await _showError(requestId, '翻译失败，请检查翻译模型后重试。');
        return;
      }
      await QuickTranslateBridge.showOverlay(requestId, items);
      LogStore.instance.note('屏幕翻译：已显示 ${items.length} 条译文');
    } catch (error) {
      LogStore.instance.note('屏幕翻译：处理失败 $error', level: LogLevel.error);
      await _showError(requestId, '屏幕翻译失败，请重试。');
    } finally {
      if (queueBusySet) stages.setQueueBusy(false);
    }
  }

  Future<PageOutput> _recognize(img.Image image) {
    if (store.recognizeScheme == RecognizeScheme.ocr) {
      return OCRRecognizePipeline().recognize(image);
    }
    return RecognizePipeline().recognize(image);
  }

  Future<void> _showError(String requestId, String message) async {
    if (_isStale(requestId)) return;
    await QuickTranslateBridge.showOverlayError(message);
  }
}
