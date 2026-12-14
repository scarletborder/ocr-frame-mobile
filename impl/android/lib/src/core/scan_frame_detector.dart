import 'dart:ui';

import 'package:image/image.dart' as img;

import 'engine_service.dart';
import 'image_tools.dart';
import 'log_store.dart';
import 'presets.dart';
import 'scan_frame_geometry.dart';

/// 一次框图结果的来源。Android 没有 Vision：`.vision` 只作为「不可用」占位。
enum ScanFrameSource {
  vision('系统框图'),
  docaligner('docaligner'),
  mlsd('M-LSD'),
  lsd('传统 LSD 兜底');

  const ScanFrameSource(this.title);
  final String title;

  bool get isExternalModel => this == ScanFrameSource.docaligner || this == ScanFrameSource.mlsd;
  bool get isFallback => this == ScanFrameSource.lsd;
}

/// 文档边缘检测器：原方案优先，2 秒拿不到有效边框后用传统 LSD 兜底。
///
/// Android 版没有 iOS Vision，也没有 OpenCV（`VLCORE_WITHOUT_OPENCV`），
/// 因此 `.vision` 与 `.lsd` 在当前构建里通常不可用；可用的原方案是
/// docaligner / M-LSD 两个 ONNX 模型。静图不等 2 秒，失败即尝试兜底。
class ScanFrameDetector {
  ScanFrameDetector(this.mode, {this.hasFrameEngine = true});

  final CaptureFrameMode mode;
  final bool hasFrameEngine;
  final Object identity = Object();

  static const fallbackDelay = 2.0;

  ScanFrameSource _source = ScanFrameSource.vision;
  double _lastPrimarySuccess = double.negativeInfinity;
  final double _startedAt = _now();
  bool _fallbackEngaged = false;

  ScanFrameSource get source => _source;
  bool get isUsingFallback => _source.isFallback;

  ScanFrameSource get _primarySource {
    if (hasFrameEngine && (mode == CaptureFrameMode.mlsd || mode == CaptureFrameMode.docaligner)) {
      return mode == CaptureFrameMode.mlsd ? ScanFrameSource.mlsd : ScanFrameSource.docaligner;
    }
    return ScanFrameSource.vision;
  }

  /// 返回归一化四角（tl/tr/br/bl）；没有可靠结果时返回 null。
  Future<List<Offset>?> detect(img.Image image, {bool stillPhoto = false}) async {
    final limit = stillPhoto ? 960 : 640;
    final resized = ImageTools.resizeLongest(image, limit);
    final rgb = ImageTools.toRgb(resized);

    if (mode != CaptureFrameMode.none && mode != CaptureFrameMode.vision) {
      try {
        final raw = await EngineService.instance
            .detect('frame', rgb, resized.width, resized.height);
        final quad = _toQuad(raw);
        if (quad != null && ScanFrameGeometry.isValid(quad)) {
          _record(primary: true);
          return quad;
        }
      } catch (_) {
        // 模型未加载 / 本帧无结果：走兜底判断。
      }
    }

    if (!_shouldRunFallback(stillPhoto)) return null;
    try {
      final raw = await EngineService.instance.detectLsd(rgb, resized.width, resized.height);
      final quad = _toQuad(raw);
      if (quad != null && ScanFrameGeometry.isValid(quad)) {
        _record(primary: false);
        return quad;
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  List<Offset>? _toQuad(List<double>? raw) {
    if (raw == null || raw.length < 8) return null;
    return [
      Offset(raw[0], raw[1]),
      Offset(raw[2], raw[3]),
      Offset(raw[4], raw[5]),
      Offset(raw[6], raw[7]),
    ];
  }

  bool _shouldRunFallback(bool stillPhoto) {
    if (EngineService.instance.capabilities['lsd'] != true) return false;
    if (stillPhoto) return true;
    final since = _lastPrimarySuccess > _startedAt ? _lastPrimarySuccess : _startedAt;
    return _now() - since >= fallbackDelay;
  }

  void _record({required bool primary}) {
    final now = _now();
    final previous = _source;
    if (primary) {
      _lastPrimarySuccess = now;
      _source = _primarySource;
      if (_fallbackEngaged) {
        _fallbackEngaged = false;
        LogStore.instance.note('扫描：${_primarySource.title} 恢复有效框图，停用传统 LSD 兜底');
      }
    } else {
      _source = ScanFrameSource.lsd;
      if (!_fallbackEngaged) {
        _fallbackEngaged = true;
        LogStore.instance.note(
          '扫描：${_primarySource.title} 连续 ${fallbackDelay.toInt()} 秒无有效框图，启用传统 LSD 兜底',
          level: LogLevel.warn,
        );
      }
    }
    if (previous != _source) {
      LogStore.instance.note('扫描：框图来源切换为 ${_source.title}');
    }
  }

  static double _now() => DateTime.now().microsecondsSinceEpoch / 1000000.0;
}
