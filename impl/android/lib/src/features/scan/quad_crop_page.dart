import 'dart:async';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;

import '../../core/scan_frame_geometry.dart';
import '../../core/scan_processor.dart';
import '../../ui/common.dart';
import 'scan_image.dart';

/// 四顶点矫正页：拖动四个角点微调纸张边界，可先用旋转条把页面摆正。
///
/// 本页展示的图是**方向分类旋转后的原图**：四角与手动角度都记在
/// 这张图的坐标系里，旋转只是叠加在它之上的仿射变换。
class QuadCropPage extends StatefulWidget {
  const QuadCropPage({
    super.key,
    required this.image,
    required this.processor,
    required this.initialQuad,
    required this.initialDegrees,
    required this.message,
    required this.onCancel,
    required this.onFull,
    required this.onApply,
  });

  final img.Image image;
  final ScanProcessor processor;
  final List<Offset> initialQuad;
  final double initialDegrees;
  final String message;
  final VoidCallback onCancel;
  final void Function(double degrees) onFull;
  final void Function(List<Offset> quad, double degrees) onApply;

  @override
  State<QuadCropPage> createState() => _QuadCropPageState();
}

class _QuadCropPageState extends State<QuadCropPage> {
  late List<Offset> _quad = ScanFrameGeometry.isValid(widget.initialQuad)
      ? List<Offset>.of(widget.initialQuad)
      : List<Offset>.of(ScanFrameGeometry.manualQuad);
  late double _degrees = widget.initialDegrees;
  img.Image? _displayImage;
  img.Image? _smallImage;
  int _rotationToken = 0;

  Size get _imageSize => Size(widget.image.width.toDouble(), widget.image.height.toDouble());

  List<Offset> get _displayQuad => _degrees == 0
      ? _quad
      : ScanFrameGeometry.rotatedQuad(_quad, _degrees, _imageSize);

  @override
  void initState() {
    super.initState();
    unawaited(_prepareSmall());
  }

  Future<void> _prepareSmall() async {
    final small = await widget.processor.downsampled(widget.image);
    if (!mounted) return;
    setState(() => _smallImage = small);
    _refreshPreview();
  }

  void _setDegrees(double value) {
    setState(() => _degrees = value);
    _refreshPreview();
  }

  Future<void> _refreshPreview() async {
    final token = ++_rotationToken;
    if (_degrees == 0) {
      setState(() => _displayImage = null);
      return;
    }
    final source = _smallImage ?? widget.image;
    final rotated = await widget.processor.rotated(source, _degrees);
    if (!mounted || token != _rotationToken) return;
    setState(() => _displayImage = rotated);
  }

  void _dragCorner(int index, Offset delta, Size editorSize) {
    if (editorSize.width <= 0 || editorSize.height <= 0) return;
    final current = _displayQuad;
    if (current.length != 4) return;
    final adjusted = List<Offset>.of(current);
    adjusted[index] = Offset(
      (adjusted[index].dx + delta.dx / editorSize.width).clamp(0.0, 1.0),
      (adjusted[index].dy + delta.dy / editorSize.height).clamp(0.0, 1.0),
    );
    final mapped = _degrees == 0
        ? adjusted
        : ScanFrameGeometry.inverseRotatedQuad(adjusted, _degrees, _imageSize);
    if (ScanFrameGeometry.isValid(mapped)) {
      setState(() => _quad = mapped);
    }
  }

  @override
  Widget build(BuildContext context) {
    return FullScreenStage(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
            child: Row(
              children: [
                Material(
                  color: Colors.white.withOpacity(0.14),
                  shape: const CircleBorder(),
                  child: InkWell(
                    customBorder: const CircleBorder(),
                    onTap: widget.onCancel,
                    child: const Padding(
                      padding: EdgeInsets.all(10),
                      child: Icon(Icons.close, color: Colors.white, semanticLabel: '取消'),
                    ),
                  ),
                ),
                const Spacer(),
                TextButton(
                  onPressed: () => widget.onFull(_degrees),
                  style: TextButton.styleFrom(
                    foregroundColor: Colors.white,
                    backgroundColor: Colors.white.withOpacity(0.14),
                    shape: const StadiumBorder(),
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                  ),
                  child: const Text('送入全图'),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Text(
              widget.message,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white70, fontSize: 12),
            ),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Center(
                child: AspectRatio(
                  aspectRatio: _displayImage != null
                      ? _displayImage!.width / _displayImage!.height
                      : widget.image.width / widget.image.height,
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final display = _displayImage ?? widget.image;
                      final size = constraints.biggest;
                      return Stack(
                        fit: StackFit.expand,
                        children: [
                          ScanImage(image: display, fit: BoxFit.fill),
                          CustomPaint(painter: _QuadLinePainter(_displayQuad)),
                          for (var index = 0; index < 4; index++)
                            _handle(index, size),
                        ],
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
            child: Row(
              children: [
                Expanded(
                  child: Slider(
                    value: (-_degrees).clamp(-180.0, 180.0),
                    min: -180,
                    max: 180,
                    divisions: 360,
                    activeColor: Colors.greenAccent,
                    label: '${(-_degrees).round()}°',
                    onChanged: (value) => _setDegrees(-value),
                  ),
                ),
                SizedBox(
                  width: 48,
                  child: GestureDetector(
                    onTap: () => _setDegrees(0),
                    child: Text(
                      '${(-_degrees).round()}°',
                      textAlign: TextAlign.end,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                FilledButton.icon(
                  onPressed: () => widget.onApply(_quad, _degrees),
                  style: FilledButton.styleFrom(
                    backgroundColor: Colors.green,
                    shape: const StadiumBorder(),
                  ),
                  icon: const Icon(Icons.check),
                  label: const Text('采纳'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _handle(int index, Size editorSize) {
    final quad = _displayQuad;
    if (quad.length != 4) return const SizedBox.shrink();
    final point = quad[index];
    return Positioned(
      left: point.dx * editorSize.width - 16,
      top: point.dy * editorSize.height - 16,
      width: 32,
      height: 32,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanUpdate: (details) => _dragCorner(index, details.delta, editorSize),
        child: Center(
          child: Container(
            width: 22,
            height: 22,
            decoration: BoxDecoration(
              color: Colors.greenAccent,
              shape: BoxShape.circle,
              border: Border.all(color: Colors.white, width: 2),
            ),
          ),
        ),
      ),
    );
  }
}

class _QuadLinePainter extends CustomPainter {
  _QuadLinePainter(this.quad);
  final List<Offset> quad;

  @override
  void paint(Canvas canvas, Size size) {
    if (quad.length != 4) return;
    final path = Path();
    for (var index = 0; index < 4; index++) {
      final point = Offset(quad[index].dx * size.width, quad[index].dy * size.height);
      if (index == 0) {
        path.moveTo(point.dx, point.dy);
      } else {
        path.lineTo(point.dx, point.dy);
      }
    }
    path.close();
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..color = Colors.greenAccent,
    );
  }

  @override
  bool shouldRepaint(covariant _QuadLinePainter oldDelegate) => oldDelegate.quad != quad;
}
