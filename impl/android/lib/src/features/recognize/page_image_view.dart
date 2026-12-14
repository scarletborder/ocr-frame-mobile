import 'dart:math' as math;
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;

import '../../core/models.dart';

/// 「图像」tab：可缩放 / 平移的整页图 + 叠加层工具栏。
///
/// `showOriginal=false` 时底图是**几何归一化之后**的页面，与块框同坐标系；
/// `showOriginal=true` 时展示无标记原图（不画叠加层、不响应块命中）。
class PageImageView extends StatefulWidget {
  const PageImageView({
    super.key,
    required this.output,
    required this.showOriginal,
    required this.onSelectBlock,
  });

  final PageOutput output;
  final bool showOriginal;
  final void Function(RecognizedBlock block) onSelectBlock;

  @override
  State<PageImageView> createState() => _PageImageViewState();
}

class _PageImageViewState extends State<PageImageView> {
  bool _showRegions = true;
  bool _showLines = false;
  bool _showOrder = false;
  bool _toolbarOpen = false;
  Uint8List? _originalBytes;
  ui.Size _imageSize = const ui.Size(1, 1);

  @override
  void initState() {
    super.initState();
    _readSize();
  }

  @override
  void didUpdateWidget(covariant PageImageView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.output.imagePng != widget.output.imagePng) _readSize();
    if (widget.showOriginal && _originalBytes == null) _loadOriginal();
  }

  void _readSize() {
    try {
      final decoded = img.decodeImage(widget.output.imagePng);
      if (decoded != null) {
        _imageSize = ui.Size(decoded.width.toDouble(), decoded.height.toDouble());
      }
    } catch (_) {}
    if (widget.showOriginal) _loadOriginal();
  }

  Future<void> _loadOriginal() async {
    final path = widget.output.originalPath;
    if (path.isEmpty) return;
    try {
      final bytes = await File(path).readAsBytes();
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      if (!mounted) return;
      setState(() {
        _originalBytes = bytes;
        _imageSize = ui.Size(
          descriptor.width.toDouble(),
          descriptor.height.toDouble(),
        );
      });
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final bytes = widget.showOriginal ? (_originalBytes ?? widget.output.imagePng) : widget.output.imagePng;
    return ColoredBox(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final fitted = _fit(constraints.biggest);
          return Stack(
            children: [
              Center(
                child: InteractiveViewer(
                  minScale: 1,
                  maxScale: 6,
                  child: SizedBox(
                    width: fitted.width,
                    height: fitted.height,
                    child: GestureDetector(
                      onDoubleTapDown: widget.showOriginal
                          ? null
                          : (details) => _handleDoubleTap(details.localPosition, fitted),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          Image.memory(bytes, fit: BoxFit.fill, gaplessPlayback: true),
                          if (!widget.showOriginal)
                            CustomPaint(
                              painter: _OverlayPainter(
                                blocks: widget.output.blocks,
                                imageSize: _imageSize,
                                showRegions: _showRegions,
                                showLines: _showLines,
                                showOrder: _showOrder,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              if (!widget.showOriginal)
                Positioned(
                  left: 12,
                  top: 12,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: Colors.white.withOpacity(0.88),
                      borderRadius: BorderRadius.circular(99),
                    ),
                    child: const Text(
                      '双击框跳到版面块 · 双击空白复位',
                      style: TextStyle(fontSize: 11),
                    ),
                  ),
                ),
              if (!widget.showOriginal)
                Positioned(
                  right: 16,
                  bottom: 16,
                  child: _toolbar(context),
                ),
            ],
          );
        },
      ),
    );
  }

  ui.Size _fit(ui.Size container) {
    if (_imageSize.width <= 0 || _imageSize.height <= 0) return container;
    if (container.width <= 0 || container.height <= 0) return container;
    final ratio = math.min(
      container.width / _imageSize.width,
      container.height / _imageSize.height,
    );
    final width = _imageSize.width * ratio;
    final height = _imageSize.height * ratio;
    return ui.Size(width, height);
  }

  void _handleDoubleTap(Offset local, ui.Size fitted) {
    if (_imageSize.width <= 0 || _imageSize.height <= 0) return;
    final sx = fitted.width / _imageSize.width;
    final sy = fitted.height / _imageSize.height;
    RecognizedBlock? best;
    var bestArea = double.infinity;
    for (final block in widget.output.blocks) {
      final rect = Rect.fromLTWH(
        block.bbox.left * sx - 6,
        block.bbox.top * sy - 6,
        block.bbox.width * sx + 12,
        block.bbox.height * sy + 12,
      );
      if (!rect.contains(local)) continue;
      final area = rect.width * rect.height;
      if (area < bestArea) {
        bestArea = area;
        best = block;
      }
    }
    if (best != null) widget.onSelectBlock(best);
  }

  Widget _toolbar(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_toolbarOpen) ...[
          _chip('文本区域', _showRegions, () => setState(() => _showRegions = !_showRegions)),
          const SizedBox(width: 6),
          _chip('行', _showLines, () => setState(() => _showLines = !_showLines)),
          const SizedBox(width: 6),
          _chip('阅读顺序', _showOrder, () => setState(() => _showOrder = !_showOrder)),
          const SizedBox(width: 6),
        ],
        FloatingActionButton.small(
          heroTag: 'overlay-toolbar',
          onPressed: () => setState(() => _toolbarOpen = !_toolbarOpen),
          child: Icon(_toolbarOpen ? Icons.close : Icons.tune),
        ),
      ],
    );
  }

  Widget _chip(String title, bool selected, VoidCallback action) {
    return Material(
      color: Colors.white.withOpacity(0.9),
      borderRadius: BorderRadius.circular(99),
      child: InkWell(
        borderRadius: BorderRadius.circular(99),
        onTap: action,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                selected ? Icons.check_circle : Icons.circle_outlined,
                size: 14,
                color: selected ? Theme.of(context).colorScheme.primary : Colors.grey,
              ),
              const SizedBox(width: 4),
              Text(title, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500)),
            ],
          ),
        ),
      ),
    );
  }
}

class _OverlayPainter extends CustomPainter {
  _OverlayPainter({
    required this.blocks,
    required this.imageSize,
    required this.showRegions,
    required this.showLines,
    required this.showOrder,
  });

  final List<RecognizedBlock> blocks;
  final ui.Size imageSize;
  final bool showRegions;
  final bool showLines;
  final bool showOrder;

  @override
  void paint(Canvas canvas, ui.Size size) {
    if (imageSize.width <= 0 || imageSize.height <= 0) return;
    final sx = size.width / imageSize.width;
    final sy = size.height / imageSize.height;
    final regionPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..color = const Color(0xE60A84FF);
    final linePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = const Color(0xF2FF9800);
    for (final block in blocks) {
      final rect = Rect.fromLTWH(
        block.bbox.left * sx,
        block.bbox.top * sy,
        block.bbox.width * sx,
        block.bbox.height * sy,
      );
      if (rect.width <= 1 || rect.height <= 1) continue;
      if (showRegions && !block.isImageLike) canvas.drawRect(rect, regionPaint);
      if (showLines && block.isTextLike) {
        _drawDashedRect(canvas, rect.deflate(0.5), linePaint);
      }
      if (showOrder && block.order > 0) {
        final text = block.order.toString();
        final painter = TextPainter(
          text: TextSpan(
            text: text,
            style: const TextStyle(fontSize: 9, fontWeight: FontWeight.bold, color: Colors.white),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        final badge = Rect.fromLTWH(rect.left, rect.top - 13, painter.width + 8, 13);
        canvas.drawRRect(
          RRect.fromRectAndRadius(badge, const Radius.circular(3)),
          Paint()..color = const Color(0xE60A84FF),
        );
        painter.paint(canvas, Offset(badge.left + 4, badge.top + 2));
      }
    }
  }

  void _drawDashedRect(Canvas canvas, Rect rect, Paint paint) {
    const dash = 4.0;
    const gap = 3.0;
    void line(Offset start, Offset end) {
      final delta = end - start;
      final length = delta.distance;
      if (length <= 0) return;
      final unit = delta / length;
      var travelled = 0.0;
      while (travelled < length) {
        final next = (travelled + dash).clamp(0.0, length);
        canvas.drawLine(start + unit * travelled, start + unit * next, paint);
        travelled = next + gap;
      }
    }

    line(rect.topLeft, rect.topRight);
    line(rect.topRight, rect.bottomRight);
    line(rect.bottomRight, rect.bottomLeft);
    line(rect.bottomLeft, rect.topLeft);
  }

  @override
  bool shouldRepaint(covariant _OverlayPainter oldDelegate) =>
      oldDelegate.blocks != blocks ||
      oldDelegate.imageSize != imageSize ||
      oldDelegate.showRegions != showRegions ||
      oldDelegate.showLines != showLines ||
      oldDelegate.showOrder != showOrder;
}
