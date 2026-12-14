import 'dart:async';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;

import '../../core/log_store.dart';
import '../../core/model_stages.dart';
import '../../core/presets.dart';
import '../../core/scan_frame_detector.dart';
import '../../core/scan_frame_geometry.dart';
import '../../core/scan_processor.dart';
import '../../ui/common.dart';
import 'camera_capture_page.dart';
import 'enhance_page.dart';
import 'quad_crop_page.dart';
import 'scan_image.dart';
import 'scan_live_frame.dart';

/// 扫描流程容器：
/// 拍摄/选图 → 框图四角（命中即无感采纳）→ 去摩尔纹（可选）
/// → 方向纠正 + 曲面展平 → 图像增强 → 采纳。
///
/// 框图模型没给出可靠四角时才退回手动四角编辑；相机「整张照片」不裁切。
class ScanFlowPage extends StatefulWidget {
  const ScanFlowPage({
    super.key,
    required this.initialImage,
    required this.captureFrameMode,
    required this.models,
    required this.paths,
    required this.onCancel,
    required this.onFinish,
  });

  /// 来自相册/文件的初始图；为 null 时从相机开始。
  final img.Image? initialImage;
  final CaptureFrameMode captureFrameMode;
  final ScanModelHost models;
  final ScanModelPaths paths;
  final VoidCallback onCancel;
  final void Function(img.Image image) onFinish;

  @override
  State<ScanFlowPage> createState() => _ScanFlowPageState();
}

enum _Phase { camera, preparing, crop, processing, enhance }

class _ScanFlowPageState extends State<ScanFlowPage> {
  final ScanProcessor _processor = ScanProcessor();
  late _Phase _phase =
      widget.initialImage == null ? _Phase.camera : _Phase.preparing;
  late ScanProcessingAdjustment _processingAdjustment =
      ScanProcessingAdjustment.fromPaths(widget.paths);

  /// 方向分类旋转后的原图：四角裁剪与重裁的唯一基准。
  img.Image? _base;
  List<Offset>? _baseQuad;
  double _userDegrees = 0;
  img.Image? _working;
  img.Image? _geometryImage;
  ScanFrameDetector? _detector;
  String _cropMessage = '';
  String? _stageNote;
  bool _moireInProgress = false;
  bool _skipMoireRequested = false;
  Completer<img.Image?>? _moireSkip;
  bool _cropReturnsToEnhance = false;
  EnhancePreset _enhanceSelection = EnhancePreset.original;
  img.Image? _original;
  double _modelDegrees = 0;
  int _pipelineToken = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_bootstrap());
  }

  Future<void> _bootstrap() async {
    widget.models.warmUp(widget.paths);
    final mode = widget.initialImage == null
        ? widget.captureFrameMode
        : (widget.captureFrameMode.showsLiveFrame
            ? widget.captureFrameMode
            : CaptureFrameMode.vision);
    await widget.models.load([ScanModelUnit.frame], widget.paths);
    if (!mounted) return;
    final detector = await _processor.makeDetector(mode);
    if (!mounted) return;
    setState(() => _detector = detector);
    final initial = widget.initialImage;
    if (initial != null) {
      await _prepare(initial, useFrame: true);
    }
  }

  String get _preparingText {
    final note = _stageNote;
    if (note != null) return note;
    if (widget.captureFrameMode.requiresModelFile &&
        !widget.models.loaded.contains(ScanModelUnit.frame)) {
      return '正在加载文档边缘检测模型…';
    }
    return '正在准备图片…';
  }

  // MARK: - 准备 / 预处理

  Future<void> _prepare(
    img.Image image, {
    required bool useFrame,
    ScanLiveFrame? liveFrame,
  }) async {
    _original = image;

    List<Offset>? quad;
    var needsManualCrop = false;
    final detector = _detector;
    if (useFrame && detector != null) {
      final detected = await _processor.detectCorners(image, detector);
      if (!mounted) return;
      final photoQuad =
          (detected != null && ScanFrameGeometry.isValid(detected)) ? detected : null;
      final liveQuad = liveFrame == null
          ? null
          : ScanFrameGeometry.mapLiveQuad(
              liveFrame.quad,
              liveFrame.size,
              Size(image.width.toDouble(), image.height.toDouble()),
            );
      final chosen = _chooseQuad(photoQuad, liveQuad);
      if (chosen != null) {
        quad = chosen;
      } else {
        needsManualCrop = true;
        if (widget.captureFrameMode.requiresModelFile &&
            detector.source == ScanFrameSource.vision) {
          _cropMessage = '文档边缘检测模型不可用，已使用系统框图；未找到可靠边框，请拖动四角。';
        } else {
          _cropMessage = '未找到可靠边框，请拖动四角，或送入全图。';
        }
      }
    }

    final page = await _removeMoire(image);
    if (!mounted) return;
    _working = page;

    if (needsManualCrop) {
      _prepareManualCrop(page, quad: null);
    } else {
      _startGeometry(page, quad: quad);
    }
  }

  Future<img.Image> _removeMoire(img.Image image) async {
    if (widget.paths.moireSignature == null) return image;
    _moireInProgress = true;
    _skipMoireRequested = false;
    _stageNote = '正在去除摩尔纹…';
    if (mounted) setState(() {});
    try {
      await widget.models.load([ScanModelUnit.moire], widget.paths);
      if (!mounted || _skipMoireRequested) return image;
      final skip = Completer<img.Image?>();
      _moireSkip = skip;
      final future = _processor.removeMoire(image);
      final cleaned = await Future.any<img.Image?>([future, skip.future]);
      if (!mounted || _skipMoireRequested) return image;
      return cleaned ?? image;
    } finally {
      _moireSkip = null;
      _moireInProgress = false;
      _skipMoireRequested = false;
      _stageNote = null;
      if (mounted) setState(() {});
    }
  }

  void _skipMoire() {
    LogStore.instance.note('扫描：用户跳过去摩尔纹，继续后续处理');
    _skipMoireRequested = true;
    final skip = _moireSkip;
    if (skip != null && !skip.isCompleted) skip.complete(null);
  }

  void _cancelWork() {
    LogStore.instance.note('扫描：用户取消当前处理');
    _skipMoireRequested = true;
    final skip = _moireSkip;
    if (skip != null && !skip.isCompleted) skip.complete(null);
    _pipelineToken++;
    widget.onCancel();
  }

  void _prepareManualCrop(img.Image image, {List<Offset>? quad}) {
    _base = null;
    _baseQuad = null;
    _userDegrees = 0;
    _cropReturnsToEnhance = false;
    setState(() => _phase = _Phase.processing);
    final token = ++_pipelineToken;
    unawaited(() async {
      final result = await _rotatedBase(image, quad: quad, forClassify: image);
      if (!mounted || token != _pipelineToken) return;
      setState(() {
        _base = result.image;
        _baseQuad = result.quad;
        _phase = _Phase.crop;
      });
    }());
  }

  /// 方向分类 → 把原图与四角一起按分类角度旋转。
  Future<({img.Image image, List<Offset>? quad})> _rotatedBase(
    img.Image image, {
    List<Offset>? quad,
    required img.Image forClassify,
  }) async {
    await widget.models.load([ScanModelUnit.geometry], widget.paths);
    _modelDegrees = 0;
    if (!widget.paths.orientationEnabled || widget.paths.orientation == null) {
      return (image: image, quad: quad);
    }
    final degrees = (await _processor.orientationDegrees(forClassify)).toDouble();
    if (degrees == 0) return (image: image, quad: quad);
    _modelDegrees = degrees;
    final rotated = await _processor.rotated(image, degrees);
    final mapped = quad == null
        ? null
        : ScanFrameGeometry.rotatedQuad(
            quad,
            degrees,
            Size(image.width.toDouble(), image.height.toDouble()),
          );
    LogStore.instance.note('扫描：原图与四角已按方向模型同步旋转 ${degrees.round()}°');
    return (image: rotated, quad: mapped);
  }

  List<Offset>? _chooseQuad(List<Offset>? photoQuad, List<Offset>? liveQuad) {
    if (photoQuad != null && liveQuad != null) {
      final photoArea = ScanFrameGeometry.areaRatio(photoQuad);
      final liveArea = ScanFrameGeometry.areaRatio(liveQuad);
      final iou = ScanFrameGeometry.intersectionOverUnion(photoQuad, liveQuad);
      final liveUsable = liveArea > 0.1;
      if (liveUsable && photoArea > 0.9 && liveArea < photoArea - 0.08) {
        return liveQuad;
      }
      if (liveUsable && iou < 0.35) return liveQuad;
      return photoQuad;
    }
    return photoQuad ?? liveQuad;
  }

  // MARK: - 相机

  void _handleCapture(img.Image image, bool useFrame, ScanLiveFrame? liveFrame) {
    setState(() => _phase = _Phase.preparing);
    ++_pipelineToken;
    unawaited(() async {
      await _prepare(image, useFrame: useFrame, liveFrame: liveFrame);
    }());
  }

  // MARK: - 几何归一化

  void _startGeometry(img.Image image, {List<Offset>? quad}) {
    _working = image;
    _detector = null;
    setState(() => _phase = _Phase.processing);
    final token = ++_pipelineToken;
    unawaited(() async {
      var forClassify = image;
      if (quad != null) {
        final cropped = await _processor.rectify(image, quad);
        if (!mounted || token != _pipelineToken) return;
        if (cropped == null) {
          LogStore.instance.note('扫描：四角裁剪失败，未提交 OCR', level: LogLevel.warn);
          _cropMessage = '无法应用选区，请调整四角，或送入全图。';
          final result = await _rotatedBase(image, quad: quad, forClassify: image);
          if (!mounted || token != _pipelineToken) return;
          setState(() {
            _base = result.image;
            _baseQuad = result.quad;
            _userDegrees = 0;
            _cropReturnsToEnhance = false;
            _phase = _Phase.crop;
          });
          return;
        }
        forClassify = cropped;
      }
      final result = await _rotatedBase(image, quad: quad, forClassify: forClassify);
      if (!mounted || token != _pipelineToken) return;
      setState(() {
        _base = result.image;
        _baseQuad = result.quad;
        _userDegrees = 0;
      });
      await _applyGeometry(token);
    }());
  }

  void _commitCrop(List<Offset>? quad, double degrees) {
    if (_base == null) return;
    _baseQuad = quad;
    _userDegrees = degrees;
    final token = ++_pipelineToken;
    setState(() => _phase = _Phase.processing);
    unawaited(_applyGeometry(token));
  }

  Future<void> _applyGeometry(int token) async {
    final base = _base;
    if (base == null) return;
    final degrees = _userDegrees;
    var input = degrees == 0 ? base : await _processor.rotated(base, degrees);
    if (!mounted || token != _pipelineToken) return;
    final quad = _baseQuad;
    if (quad != null) {
      final mapped = degrees == 0
          ? quad
          : ScanFrameGeometry.rotatedQuad(
              quad,
              degrees,
              Size(base.width.toDouble(), base.height.toDouble()),
            );
      final cropped = await _processor.rectify(input, mapped);
      if (!mounted || token != _pipelineToken) return;
      if (cropped == null) {
        LogStore.instance.note('扫描：四角裁剪失败，未提交 OCR', level: LogLevel.warn);
        _cropMessage = '无法应用选区，请调整四角，或送入全图。';
        _cropReturnsToEnhance = _geometryImage != null;
        setState(() => _phase = _Phase.crop);
        return;
      }
      input = cropped;
    }
    setState(() => _working = input);
    await widget.models.load([ScanModelUnit.geometry], widget.paths);
    if (!mounted || token != _pipelineToken) return;
    var flattened = input;
    if (widget.paths.uvdocEnabled && widget.paths.uvdoc != null) {
      flattened = await _processor.unwarp(input);
    }
    if (!mounted || token != _pipelineToken) return;
    _processor.resetEnhancementCache();
    setState(() {
      _working = flattened;
      _geometryImage = flattened;
      _enhanceSelection = EnhancePreset.original;
      _cropReturnsToEnhance = false;
      _phase = _Phase.enhance;
    });
  }

  // MARK: - 增强页回调

  Future<img.Image?> _reprocess(ScanProcessingAdjustment adjustment) async {
    final original = _original;
    if (original == null) return null;
    final adjusted = widget.paths.withAdjustment(
      removeMoire: adjustment.removeMoire,
      textDirection: adjustment.textDirection,
      flattenCurve: adjustment.flattenCurve,
    );
    LogStore.instance.note(
      '扫描：单图调整重跑 —— 去摩尔纹 ${adjustment.removeMoire}，'
      '方向分类 ${adjustment.textDirection}，曲面展平 ${adjustment.flattenCurve}',
    );

    var input = original;
    if (adjusted.moireSignature != null) {
      await widget.models.load([ScanModelUnit.moire], adjusted);
      if (!mounted) return null;
      final cleaned = await _processor.removeMoire(input);
      if (cleaned != null) input = cleaned;
    }

    var quad = _baseQuad;
    if (quad != null && _modelDegrees != 0) {
      quad = ScanFrameGeometry.inverseRotatedQuad(
        quad,
        _modelDegrees,
        Size(original.width.toDouble(), original.height.toDouble()),
      );
    }

    if (adjusted.orientationEnabled && adjusted.orientation != null) {
      await widget.models.load([ScanModelUnit.geometry], adjusted);
      if (!mounted) return null;
      final degrees = (await _processor.orientationDegrees(input)).toDouble();
      if (degrees != 0) {
        final size = Size(input.width.toDouble(), input.height.toDouble());
        input = await _processor.rotated(input, degrees);
        if (quad != null) {
          quad = ScanFrameGeometry.rotatedQuad(quad, degrees, size);
        }
      }
    }

    if (_userDegrees != 0) {
      final size = Size(input.width.toDouble(), input.height.toDouble());
      input = await _processor.rotated(input, _userDegrees);
      if (quad != null) {
        quad = ScanFrameGeometry.rotatedQuad(quad, _userDegrees, size);
      }
    }

    if (quad != null && ScanFrameGeometry.isValid(quad)) {
      final cropped = await _processor.rectify(input, quad);
      if (cropped == null) {
        LogStore.instance.note('扫描：单图调整后四角裁剪失败，保留调整前结果',
            level: LogLevel.warn);
        return null;
      }
      input = cropped;
    }

    if (adjusted.uvdocEnabled && adjusted.uvdoc != null) {
      await widget.models.load([ScanModelUnit.geometry], adjusted);
      if (!mounted) return null;
      input = await _processor.unwarp(input);
    }

    _processor.resetEnhancementCache();
    if (mounted) setState(() => _geometryImage = input);
    return input;
  }

  void _recrop() {
    if (_base == null) return;
    _cropMessage = '可重新拖动四角，或送入全图。';
    _cropReturnsToEnhance = true;
    setState(() => _phase = _Phase.crop);
  }

  void _cancelCrop() {
    if (_cropReturnsToEnhance && _geometryImage != null) {
      _cropReturnsToEnhance = false;
      setState(() => _phase = _Phase.enhance);
    } else {
      widget.onCancel();
    }
  }

  // MARK: - build

  Widget _stageButton() {
    return FilledButton(
      onPressed: _moireInProgress ? _skipMoire : _cancelWork,
      style: FilledButton.styleFrom(
        backgroundColor: Colors.white.withOpacity(0.12),
        foregroundColor: Colors.white,
        shape: const StadiumBorder(),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
      ),
      child: Text(_moireInProgress ? '跳过' : '取消'),
    );
  }

  @override
  Widget build(BuildContext context) {
    switch (_phase) {
      case _Phase.camera:
        return CameraCapturePage(
          frameMode: widget.captureFrameMode,
          detector: _detector,
          onCapture: _handleCapture,
          onCancel: _cancelWork,
        );
      case _Phase.preparing:
        return FullScreenStage(
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const CircularProgressIndicator(color: Colors.white),
                const SizedBox(height: 16),
                Text(
                  _preparingText,
                  style: const TextStyle(color: Colors.white),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 16),
                _stageButton(),
              ],
            ),
          ),
        );
      case _Phase.crop:
        final base = _base;
        if (base == null) {
          return const FullScreenStage(
            child: Center(child: CircularProgressIndicator(color: Colors.white)),
          );
        }
        return QuadCropPage(
          image: base,
          processor: _processor,
          initialQuad: _baseQuad ?? ScanFrameGeometry.manualQuad,
          initialDegrees: _userDegrees,
          message: _cropMessage,
          onCancel: _cancelCrop,
          onFull: (degrees) => _commitCrop(null, degrees),
          onApply: (quad, degrees) => _commitCrop(quad, degrees),
        );
      case _Phase.processing:
        return FullScreenStage(
          child: Stack(
            children: [
              if (_working != null)
                Positioned.fill(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: ScanImage(image: _working!),
                  ),
                ),
              const Positioned.fill(child: ScanSweepOverlay()),
              Positioned.fill(
                child: ColoredBox(
                  color: Colors.black.withOpacity(0.28),
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const CircularProgressIndicator(color: Colors.white),
                        const SizedBox(height: 12),
                        const Text('正在处理页面…',
                            style: TextStyle(color: Colors.white)),
                        const SizedBox(height: 12),
                        _stageButton(),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      case _Phase.enhance:
        final image = _geometryImage;
        if (image == null) {
          return const FullScreenStage(
            child: Center(child: CircularProgressIndicator(color: Colors.white)),
          );
        }
        return EnhancePage(
          image: image,
          processor: _processor,
          models: widget.models,
          paths: widget.paths,
          initialSelection: _enhanceSelection,
          onSelectionChange: (preset) => _enhanceSelection = preset,
          initialAdjustment: _processingAdjustment,
          onAdjustmentChange: (adjustment) => _processingAdjustment = adjustment,
          onAdjust: _reprocess,
          onCancel: _cancelWork,
          onCrop: _recrop,
          onApply: widget.onFinish,
        );
    }
  }
}
