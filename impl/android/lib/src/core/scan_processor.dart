import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import 'engine_service.dart';
import 'image_tools.dart';
import 'log_store.dart';
import 'model_stages.dart';
import 'presets.dart';
import 'scan_frame_detector.dart';
import 'scan_frame_geometry.dart';

img.Image? _decodeBytes(Uint8List bytes) => ImageTools.decode(bytes);

/// 增强页「调整」面板的单图开关。默认值来自「模型预设」的识别默认值，
/// 改动只作用于当前这张图片，不写回全局设置。
class ScanProcessingAdjustment {
  ScanProcessingAdjustment({
    required this.removeMoire,
    required this.textDirection,
    required this.flattenCurve,
  });

  factory ScanProcessingAdjustment.fromPaths(ScanModelPaths paths) =>
      ScanProcessingAdjustment(
        removeMoire: paths.demoireEnabled,
        textDirection: paths.orientationEnabled,
        flattenCurve: paths.uvdocEnabled,
      );

  bool removeMoire;
  bool textDirection;
  bool flattenCurve;

  ScanProcessingAdjustment copyWith({
    bool? removeMoire,
    bool? textDirection,
    bool? flattenCurve,
  }) =>
      ScanProcessingAdjustment(
        removeMoire: removeMoire ?? this.removeMoire,
        textDirection: textDirection ?? this.textDirection,
        flattenCurve: flattenCurve ?? this.flattenCurve,
      );
}

/// 阶段一执行面：只取用 `ScanModelHost` 已经装好的引擎，不负责装载 / 卸载。
///
/// 与 iOS `ScanProcessor` 的分工一致：图像解码、四角裁剪、方向旋转、
/// 去摩尔纹、曲面展平、增强缓存都在这里；模型生命周期由 `ModelStageDirector` 管。
class ScanProcessor {
  Directory? _enhancementDirectory;

  Future<img.Image?> normalized(Uint8List bytes) => compute(_decodeBytes, bytes);

  Future<ScanFrameDetector?> makeDetector(CaptureFrameMode mode) async {
    LogStore.instance.note('扫描：开始检查前置引擎，文档边缘检测方案 ${mode.title}');
    switch (mode) {
      case CaptureFrameMode.none:
        return null;
      case CaptureFrameMode.vision:
        // Android 没有 Vision；保留检测器只为日志与兜底口径一致。
        return ScanFrameDetector(mode, hasFrameEngine: false);
      case CaptureFrameMode.docaligner:
      case CaptureFrameMode.mlsd:
        if (EngineService.instance.capabilities['scan'] == true) {
          return ScanFrameDetector(mode);
        }
        LogStore.instance.note('扫描：文档边缘检测模型未就绪，退回系统框图（Android 不可用）',
            level: LogLevel.warn);
        return ScanFrameDetector(CaptureFrameMode.vision, hasFrameEngine: false);
    }
  }

  Future<List<Offset>?> detectCorners(img.Image image, ScanFrameDetector detector) async {
    final started = DateTime.now();
    try {
      final points = await detector.detect(image, stillPhoto: true);
      final millis = DateTime.now().difference(started).inMilliseconds;
      LogStore.instance.note(
        '扫描：照片框图 ${detector.source.title}，$millis ms，${points == null ? "无有效四角" : "已找到四角"}',
      );
      return points;
    } catch (error) {
      LogStore.instance.note('扫描：照片框图 ${detector.source.title} 未采用：$error',
          level: LogLevel.warn);
      return null;
    }
  }

  Future<img.Image?> rectify(img.Image image, List<Offset> quad) async {
    if (!ScanFrameGeometry.isValid(quad)) return null;
    final points = quad
        .map((point) => math.Point<double>(point.dx * image.width, point.dy * image.height))
        .toList(growable: false);
    return ImageTools.perspectiveCrop(image, points);
  }

  /// 只返回逆时针角度（0/90/180/270），不碰像素。
  Future<int> orientationDegrees(img.Image image) async {
    if (EngineService.instance.capabilities['orientation'] != true) {
      LogStore.instance.note('扫描：方向模型未就绪（未配置或加载失败），跳过方向分类',
          level: LogLevel.warn);
      return 0;
    }
    try {
      final angle = await EngineService.instance.orient(
        'geometry',
        ImageTools.toRgb(image),
        image.width,
        image.height,
      );
      if (angle <= 0) return 0;
      LogStore.instance.note('扫描：采用方向模型，原图逆时针旋转 $angle°');
      return angle;
    } catch (error) {
      LogStore.instance.note('扫描：方向分类未采用：$error', level: LogLevel.warn);
      return 0;
    }
  }

  Future<img.Image> rotated(img.Image image, double degrees) async {
    if (degrees.abs() < 0.0001) return image;
    return ImageTools.rotateCcw(image, degrees);
  }

  Future<img.Image> downsampled(img.Image image, {int maxDimension = 1400}) async {
    return ImageTools.thumbnail(image, maxDimension: maxDimension);
  }

  Future<img.Image> unwarp(img.Image image) async {
    if (EngineService.instance.capabilities['scan'] != true) return image;
    try {
      final rgb = await EngineService.instance.unwarp(
        'geometry',
        ImageTools.toRgb(image),
        image.width,
        image.height,
      );
      if (rgb == null) return image;
      LogStore.instance.note('扫描：采用 UVDoc 展平结果');
      return ImageTools.fromRgb(rgb, image.width, image.height);
    } catch (error) {
      LogStore.instance.note('扫描：曲面展平未采用：$error', level: LogLevel.warn);
      return image;
    }
  }

  /// 去摩尔纹（可选）。模型未就绪 / 开关关闭时返回 null，调用方原样使用输入图。
  Future<img.Image?> removeMoire(img.Image image) async {
    if (EngineService.instance.capabilities['moire'] != true) {
      LogStore.instance.note('扫描：去摩尔纹模型未就绪（未配置、开关关闭或加载失败），跳过',
          level: LogLevel.warn);
      return null;
    }
    try {
      final started = DateTime.now();
      final rgb = await EngineService.instance.removeMoire(
        'moire',
        ImageTools.toRgb(image),
        image.width,
        image.height,
      );
      if (rgb == null) return null;
      final millis = DateTime.now().difference(started).inMilliseconds;
      LogStore.instance.note('扫描：采用去摩尔纹结果（$millis ms）');
      return ImageTools.fromRgb(rgb, image.width, image.height);
    } catch (error) {
      LogStore.instance.note('扫描：去摩尔纹未采用：$error', level: LogLevel.warn);
      return null;
    }
  }

  img.Image? cachedEnhancement(EnhancePreset preset) {
    final directory = _enhancementDirectory;
    if (directory == null) return null;
    final file = File(p.join(directory.path, '${preset.index}.png'));
    if (!file.existsSync()) return null;
    try {
      return ImageTools.decode(file.readAsBytesSync());
    } catch (_) {
      return null;
    }
  }

  void resetEnhancementCache() {
    final directory = _enhancementDirectory;
    _enhancementDirectory = null;
    if (directory == null) return;
    try {
      if (directory.existsSync()) directory.deleteSync(recursive: true);
    } catch (_) {}
  }

  Future<({img.Image image, String? notice})> enhance(
    img.Image image,
    EnhancePreset preset,
  ) async {
    if (preset == EnhancePreset.original) return (image: image, notice: null);
    String? notice;
    final task = preset.docResTask;
    if (task != null) {
      if (EngineService.instance.capabilities['scan'] == true) {
        try {
          LogStore.instance.note('扫描：即将执行 DocRes（$task），输入 ${image.width}×${image.height}');
          final started = DateTime.now();
          final rgb = await EngineService.instance.enhance(
            'enhance',
            ImageTools.toRgb(image),
            image.width,
            image.height,
            task,
          );
          if (rgb != null) {
            final result = ImageTools.fromRgb(rgb, image.width, image.height);
            final millis = DateTime.now().difference(started).inMilliseconds;
            LogStore.instance.note('扫描：采用 DocRes 增强结果（$task，$millis ms）');
            await _cacheEnhancement(result, preset);
            return (image: result, notice: null);
          }
        } catch (error) {
          LogStore.instance.note('扫描：DocRes 增强未采用：$error', level: LogLevel.warn);
        }
      }
      notice = '智能增强不可用（未配置或加载失败），当前使用基础增强。';
      LogStore.instance.note('扫描：$notice', level: LogLevel.warn);
    }

    final result = ImageTools.enhance(image, preset.name);
    LogStore.instance.note('扫描：增强使用端上滤镜（${preset.displayTitle}）');
    await _cacheEnhancement(result, preset);
    return (image: result, notice: notice);
  }

  Future<void> _cacheEnhancement(img.Image image, EnhancePreset preset) async {
    try {
      final directory = _enhancementDirectory ??=
          Directory(p.join(Directory.systemTemp.path, 'VLOCR-enhance-${_token()}'));
      if (!directory.existsSync()) directory.createSync(recursive: true);
      final file = File(p.join(directory.path, '${preset.index}.png'));
      await file.writeAsBytes(ImageTools.encodePng(image), flush: true);
    } catch (error) {
      LogStore.instance.note('扫描：无法保存增强缓存（${preset.displayTitle}）：$error',
          level: LogLevel.warn);
    }
  }

  static String _token() {
    final now = DateTime.now().microsecondsSinceEpoch;
    final random = math.Random().nextInt(1 << 32);
    return '${now.toRadixString(16)}-${random.toRadixString(16)}';
  }
}
