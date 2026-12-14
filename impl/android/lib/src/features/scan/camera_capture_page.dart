import 'dart:async';
import 'dart:typed_data';
import 'dart:ui';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;

import '../../core/image_tools.dart';
import '../../core/log_store.dart';
import '../../core/presets.dart';
import '../../core/scan_frame_detector.dart';
import '../../core/scan_frame_geometry.dart';
import '../../ui/common.dart';
import 'scan_live_frame.dart';

/// 相机取景页：实时框图（可选）+ 两个快门（使用框图 / 整张照片）。
///
/// Android 没有 iOS Vision，可用框图方案是 docaligner / M-LSD 两个 ONNX 模型；
/// 没有可用模型时只保留「整张照片」。
class CameraCapturePage extends StatefulWidget {
  const CameraCapturePage({
    super.key,
    required this.frameMode,
    required this.detector,
    required this.onCapture,
    required this.onCancel,
  });

  final CaptureFrameMode frameMode;
  final ScanFrameDetector? detector;
  final void Function(img.Image image, bool useFrame, ScanLiveFrame? liveFrame) onCapture;
  final VoidCallback onCancel;

  @override
  State<CameraCapturePage> createState() => _CameraCapturePageState();
}

class _CameraCapturePageState extends State<CameraCapturePage> {
  CameraController? _controller;
  bool _ready = false;
  bool _capturing = false;
  bool _active = true;
  bool _detecting = false;
  bool _grid = false;
  String? _error;
  ScanLiveFrame? _detectedFrame;
  ScanLiveFrame? _latestLiveFrame;
  double? _lastDetection;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  @override
  void dispose() {
    _active = false;
    final controller = _controller;
    _controller = null;
    if (controller != null) {
      if (controller.value.isStreamingImages) {
        unawaited(controller.stopImageStream().catchError((_) {}));
      }
      unawaited(controller.dispose());
    }
    super.dispose();
  }

  Future<void> _start() async {
    try {
      final cameras = await availableCameras();
      if (!_active) return;
      if (cameras.isEmpty) {
        setState(() => _error = '没有可用的相机。');
        return;
      }
      final back = cameras.firstWhere(
        (camera) => camera.lensDirection == CameraLensDirection.back,
        orElse: () => cameras.first,
      );
      final controller = CameraController(
        back,
        ResolutionPreset.high,
        enableAudio: false,
      );
      _controller = controller;
      await controller.initialize();
      if (!_active) {
        await controller.dispose();
        return;
      }
      setState(() => _ready = true);
      if (widget.frameMode.showsLiveFrame) {
        try {
          await controller.startImageStream(_onFrame);
        } catch (error) {
          LogStore.instance.note('扫描：无法启动实时预览框图，$error', level: LogLevel.warn);
        }
      }
    } catch (error) {
      if (!_active) return;
      setState(() => _error = '相机无法启动：$error');
      LogStore.instance.note('扫描：相机启动失败，$error', level: LogLevel.warn);
    }
  }

  double _now() => DateTime.now().microsecondsSinceEpoch / 1000000.0;

  int _displayRotation() {
    switch (_controller?.value.deviceOrientation) {
      case DeviceOrientation.portraitUp:
        return 90;
      case DeviceOrientation.portraitDown:
        return 270;
      case DeviceOrientation.landscapeLeft:
        return 0;
      case DeviceOrientation.landscapeRight:
        return 180;
      default:
        return 0;
    }
  }

  img.Image? _toImage(CameraImage frame) {
    try {
      final width = frame.width;
      final height = frame.height;
      final out = img.Image(width: width, height: height);
      final group = frame.format.group;
      if (group == ImageFormatGroup.bgra8888) {
        final plane = frame.planes.first;
        final bytes = plane.bytes;
        final rowStride = plane.bytesPerRow;
        for (var y = 0; y < height; y++) {
          final row = y * rowStride;
          for (var x = 0; x < width; x++) {
            final offset = row + x * 4;
            if (offset + 2 >= bytes.length) continue;
            out.setPixelRgb(x, y, bytes[offset + 2], bytes[offset + 1], bytes[offset]);
          }
        }
        return out;
      }
      if (group == ImageFormatGroup.yuv420) {
        final yPlane = frame.planes[0];
        final uPlane = frame.planes[1];
        final vPlane = frame.planes[2];
        final yRowStride = yPlane.bytesPerRow;
        final yPixelStride = yPlane.bytesPerPixel ?? 1;
        final uvRowStride = uPlane.bytesPerRow;
        final uvPixelStride = uPlane.bytesPerPixel ?? 1;
        final yBytes = yPlane.bytes;
        final uBytes = uPlane.bytes;
        final vBytes = vPlane.bytes;
        for (var y = 0; y < height; y++) {
          final yRow = y * yRowStride;
          final uvRow = (y ~/ 2) * uvRowStride;
          for (var x = 0; x < width; x++) {
            final yIndex = yRow + x * yPixelStride;
            final uvIndex = uvRow + (x ~/ 2) * uvPixelStride;
            if (yIndex >= yBytes.length || uvIndex >= uBytes.length || uvIndex >= vBytes.length) {
              continue;
            }
            final luminance = yBytes[yIndex];
            final u = uBytes[uvIndex] - 128;
            final v = vBytes[uvIndex] - 128;
            final r = (luminance + 1.402 * v).round().clamp(0, 255);
            final g = (luminance - 0.344136 * u - 0.714136 * v).round().clamp(0, 255);
            final b = (luminance + 1.772 * u).round().clamp(0, 255);
            out.setPixelRgb(x, y, r, g, b);
          }
        }
        return out;
      }
    } catch (error) {
      LogStore.instance.note('扫描：预览帧转换失败，$error', level: LogLevel.warn);
    }
    return null;
  }

  Future<void> _onFrame(CameraImage frame) async {
    if (!_active || _detecting) return;
    final detector = widget.detector;
    if (detector == null) return;
    final now = _now();
    final last = _lastDetection;
    if (last != null && now - last < 0.25) return;
    _lastDetection = now;
    _detecting = true;
    try {
      var image = _toImage(frame);
      if (image == null) return;
      final rotation = _displayRotation();
      if (rotation != 0) image = img.copyRotate(image, angle: rotation);
      final points = await detector.detect(image);
      if (!_active || !mounted) return;
      final live = points == null
          ? null
          : ScanLiveFrame(
              quad: points,
              size: Size(image.width.toDouble(), image.height.toDouble()),
              detectedAt: now,
            );
      setState(() {
        _detectedFrame = live;
        if (live != null) _latestLiveFrame = live;
      });
    } catch (_) {
      // 单帧失败不影响取景。
    } finally {
      _detecting = false;
    }
  }

  ScanLiveFrame? _freshLiveFrame() {
    final frame = _latestLiveFrame;
    if (frame == null) return null;
    return _now() - frame.detectedAt <= 1.2 ? frame : null;
  }

  Future<void> _capture({required bool useFrame}) async {
    final controller = _controller;
    if (controller == null || !_ready || _capturing) return;
    setState(() {
      _capturing = true;
      _error = null;
    });
    final snapshot = useFrame ? _freshLiveFrame() : null;
    try {
      final file = await controller.takePicture();
      final bytes = await file.readAsBytes();
      final decoded = ImageTools.decode(Uint8List.fromList(bytes));
      if (!mounted) return;
      if (decoded == null) {
        setState(() => _error = '无法处理这张照片，请重新拍摄。');
        return;
      }
      widget.onCapture(decoded, useFrame, snapshot);
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = '无法处理这张照片，请重新拍摄。');
      LogStore.instance.note('扫描：拍摄失败，$error', level: LogLevel.warn);
    } finally {
      if (mounted) setState(() => _capturing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    return FullScreenStage(
      background: Colors.black,
      child: Stack(
        children: [
          if (controller != null && _ready)
            Positioned.fill(
              child: CameraPreview(controller),
            ),
          if (_grid && _ready) const Positioned.fill(child: IgnorePointer(child: _GridPainter())),
          if (_detectedFrame != null)
            Positioned.fill(
              child: IgnorePointer(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final frame = _detectedFrame!;
                    final rect = ScanFrameGeometry.aspectFillRect(
                      frame.size,
                      Size(constraints.maxWidth, constraints.maxHeight),
                    );
                    return CustomPaint(
                      painter: _QuadOverlayPainter(quad: frame.quad, rect: rect),
                    );
                  },
                ),
              ),
            ),
          Positioned.fill(
            child: SafeArea(
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
                    child: Row(
                      children: [
                        _circleButton(
                          icon: Icons.close,
                          label: '取消',
                          onTap: widget.onCancel,
                        ),
                        const Spacer(),
                        _circleButton(
                          icon: _grid ? Icons.grid_on : Icons.grid_off,
                          label: _grid ? '隐藏网格' : '显示网格',
                          onTap: () => setState(() => _grid = !_grid),
                        ),
                      ],
                    ),
                  ),
                  const Spacer(),
                  if (_error != null)
                    Container(
                      margin: const EdgeInsets.symmetric(horizontal: 24),
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.black.withOpacity(0.75),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(_error!, style: const TextStyle(color: Colors.white)),
                    )
                  else if (widget.frameMode.showsLiveFrame && widget.detector == null)
                    const Text('正在准备文档边缘检测…',
                        style: TextStyle(color: Colors.white70, fontSize: 12))
                  else if (widget.detector?.source == ScanFrameSource.vision &&
                      widget.frameMode.requiresModelFile)
                    const Text('文档边缘检测模型不可用，请使用「整张照片」',
                        style: TextStyle(color: Colors.white70, fontSize: 12))
                  else if (widget.detector?.isUsingFallback == true)
                    const Text('原方案暂时没有结果，正在使用传统 LSD 兜底',
                        style: TextStyle(color: Colors.white70, fontSize: 12)),
                  const SizedBox(height: 20),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      if (widget.frameMode.showsLiveFrame) ...[
                        _shutterButton(
                          icon: Icons.crop_free,
                          title: '使用框图',
                          enabled: _ready &&
                              !_capturing &&
                              widget.detector != null &&
                              _detectedFrame != null,
                          onTap: () => _capture(useFrame: true),
                        ),
                        const SizedBox(width: 48),
                      ],
                      _shutterButton(
                        icon: Icons.camera,
                        title: '整张照片',
                        enabled: _ready && !_capturing,
                        onTap: () => _capture(useFrame: false),
                      ),
                    ],
                  ),
                  const SizedBox(height: 36),
                ],
              ),
            ),
          ),
          if (!_ready && _error == null)
            const Positioned.fill(
              child: ColoredBox(
                color: Colors.black,
                child: Center(child: CircularProgressIndicator(color: Colors.white)),
              ),
            ),
        ],
      ),
    );
  }

  Widget _circleButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return Material(
      color: Colors.white.withOpacity(0.14),
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Icon(icon, color: Colors.white, semanticLabel: label),
        ),
      ),
    );
  }

  Widget _shutterButton({
    required IconData icon,
    required String title,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    return Opacity(
      opacity: enabled ? 1 : 0.45,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Material(
            color: Colors.white.withOpacity(0.14),
            shape: CircleBorder(
              side: BorderSide(color: Colors.white.withOpacity(0.7), width: 2),
            ),
            child: InkWell(
              customBorder: const CircleBorder(),
              onTap: enabled ? onTap : null,
              child: SizedBox(
                width: 72,
                height: 72,
                child: Icon(icon, color: Colors.white, size: 28),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(title, style: const TextStyle(color: Colors.white, fontSize: 12)),
        ],
      ),
    );
  }
}

class _GridPainter extends StatelessWidget {
  const _GridPainter();

  @override
  Widget build(BuildContext context) {
    return CustomPaint(painter: _GridCustomPainter());
  }
}

class _GridCustomPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.white.withOpacity(0.35)
      ..strokeWidth = 0.8;
    for (var index = 1; index < 3; index++) {
      final dx = size.width * index / 3;
      final dy = size.height * index / 3;
      canvas.drawLine(Offset(dx, 0), Offset(dx, size.height), paint);
      canvas.drawLine(Offset(0, dy), Offset(size.width, dy), paint);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class _QuadOverlayPainter extends CustomPainter {
  _QuadOverlayPainter({required this.quad, required this.rect});

  final List<Offset> quad;
  final Rect rect;

  @override
  void paint(Canvas canvas, Size size) {
    if (quad.length != 4 || rect.width <= 0 || rect.height <= 0) return;
    final path = Path();
    for (var index = 0; index < 4; index++) {
      final point = Offset(
        rect.left + quad[index].dx * rect.width,
        rect.top + quad[index].dy * rect.height,
      );
      if (index == 0) {
        path.moveTo(point.dx, point.dy);
      } else {
        path.lineTo(point.dx, point.dy);
      }
    }
    path.close();
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..color = Colors.greenAccent;
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _QuadOverlayPainter oldDelegate) =>
      oldDelegate.quad != quad || oldDelegate.rect != rect;
}
