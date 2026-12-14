import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;

import '../../core/image_tools.dart';

/// 把 `img.Image` 编码成 PNG 后交给 `Image.memory` 显示。
///
/// 编码结果按图片对象缓存：四角拖拽 / 手势缩放只重建 widget，不重复编码。
class ScanImage extends StatefulWidget {
  const ScanImage({
    super.key,
    required this.image,
    this.fit = BoxFit.contain,
    this.filterQuality = FilterQuality.medium,
  });

  final img.Image image;
  final BoxFit fit;
  final FilterQuality filterQuality;

  @override
  State<ScanImage> createState() => _ScanImageState();
}

class _ScanImageState extends State<ScanImage> {
  Uint8List? _bytes;

  @override
  void initState() {
    super.initState();
    _bytes = ImageTools.encodePng(widget.image);
  }

  @override
  void didUpdateWidget(covariant ScanImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.image, widget.image)) {
      _bytes = ImageTools.encodePng(widget.image);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bytes = _bytes;
    if (bytes == null) return const SizedBox.shrink();
    return Image.memory(
      bytes,
      fit: widget.fit,
      filterQuality: widget.filterQuality,
      gaplessPlayback: true,
    );
  }
}
