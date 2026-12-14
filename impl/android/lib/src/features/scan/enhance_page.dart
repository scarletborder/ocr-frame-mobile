import 'dart:async';

import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;

import '../../core/model_stages.dart';
import '../../core/presets.dart';
import '../../core/scan_processor.dart';
import '../../ui/common.dart';
import 'scan_image.dart';

/// 图像增强页：可拖动 / 缩放的预览 + 横向预设选择 + 底部固定操作条。
class EnhancePage extends StatefulWidget {
  const EnhancePage({
    super.key,
    required this.image,
    required this.processor,
    required this.models,
    required this.paths,
    required this.initialSelection,
    required this.onSelectionChange,
    required this.initialAdjustment,
    required this.onAdjustmentChange,
    required this.onAdjust,
    required this.onCancel,
    required this.onCrop,
    required this.onApply,
  });

  final img.Image image;
  final ScanProcessor processor;
  final ScanModelHost models;
  final ScanModelPaths paths;
  final EnhancePreset initialSelection;
  final void Function(EnhancePreset preset) onSelectionChange;
  final ScanProcessingAdjustment initialAdjustment;
  final void Function(ScanProcessingAdjustment adjustment) onAdjustmentChange;
  final Future<img.Image?> Function(ScanProcessingAdjustment adjustment) onAdjust;
  final VoidCallback onCancel;
  final VoidCallback onCrop;
  final void Function(img.Image image) onApply;

  @override
  State<EnhancePage> createState() => _EnhancePageState();
}

class _EnhancePageState extends State<EnhancePage> {
  late EnhancePreset _selected = widget.initialSelection;
  late img.Image _preview = widget.image;
  late ScanProcessingAdjustment _adjustment = widget.initialAdjustment;
  bool _processing = false;
  String? _notice;
  final TransformationController _transform = TransformationController();

  @override
  void initState() {
    super.initState();
    unawaited(_restoreCache());
  }

  @override
  void dispose() {
    _transform.dispose();
    super.dispose();
  }

  Future<void> _restoreCache() async {
    if (_selected == EnhancePreset.original) return;
    final cached = widget.processor.cachedEnhancement(_selected);
    if (!mounted) return;
    if (cached != null) {
      setState(() => _preview = cached);
    } else {
      setState(() => _selected = EnhancePreset.original);
      widget.onSelectionChange(EnhancePreset.original);
    }
  }

  bool _isAvailable(EnhancePreset preset) =>
      !preset.requiresDocRes || widget.paths.docres != null;

  Future<void> _select(EnhancePreset preset) async {
    if (!_isAvailable(preset) || _processing || _selected == preset) return;
    setState(() {
      _selected = preset;
      _notice = null;
      _transform.value = Matrix4.identity();
    });
    widget.onSelectionChange(preset);
    if (preset == EnhancePreset.original) {
      setState(() => _preview = widget.image);
      return;
    }
    final cached = widget.processor.cachedEnhancement(preset);
    if (cached != null) {
      setState(() => _preview = cached);
      return;
    }
    setState(() {
      _preview = widget.image;
      _processing = true;
    });
    if (preset.docResTask != null) {
      await widget.models.load([ScanModelUnit.enhance], widget.paths);
    }
    if (!mounted) return;
    final result = await widget.processor.enhance(widget.image, preset);
    if (!mounted) return;
    setState(() {
      _preview = result.image;
      _notice = result.notice;
      _processing = false;
    });
  }

  Future<void> _openAdjust() async {
    final adjusted = await showModalBottomSheet<ScanProcessingAdjustment>(
      context: context,
      showDragHandle: true,
      builder: (context) => _AdjustSheet(initial: _adjustment),
    );
    if (adjusted == null || !mounted) return;
    setState(() => _processing = true);
    final result = await widget.onAdjust(adjusted);
    if (!mounted) return;
    if (result == null) {
      setState(() {
        _notice = '未能按新开关重新处理，已保留当前结果。';
        _processing = false;
      });
      return;
    }
    widget.onAdjustmentChange(adjusted);
    setState(() {
      _adjustment = adjusted;
      _notice = null;
      _transform.value = Matrix4.identity();
    });
    if (_selected == EnhancePreset.original) {
      setState(() {
        _preview = result;
        _processing = false;
      });
      return;
    }
    final enhanced = await widget.processor.enhance(result, _selected);
    if (!mounted) return;
    setState(() {
      _preview = enhanced.image;
      _notice = enhanced.notice;
      _processing = false;
    });
  }

  void _toggleZoom() {
    if (_transform.value.getMaxScaleOnAxis() > 1.01) {
      _transform.value = Matrix4.identity();
    } else {
      _transform.value = Matrix4.identity()..scale(2.5);
    }
  }

  @override
  Widget build(BuildContext context) {
    return FullScreenStage(
      child: Column(
        children: [
          Expanded(child: _previewArea()),
          if (_notice != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: Text(
                _notice!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.yellow, fontSize: 12),
              ),
            ),
          _presetBar(),
          _actionBar(),
        ],
      ),
    );
  }

  Widget _previewArea() {
    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            onDoubleTap: _toggleZoom,
            child: InteractiveViewer(
              transformationController: _transform,
              minScale: 1,
              maxScale: 6,
              child: Center(child: ScanImage(image: _preview)),
            ),
          ),
        ),
        if (_processing) ...[
          const Positioned.fill(child: ScanSweepOverlay()),
          Positioned.fill(
            child: ColoredBox(
              color: Colors.black.withOpacity(0.25),
              child: const Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(color: Colors.white),
                    SizedBox(height: 8),
                    Text('正在处理…', style: TextStyle(color: Colors.white, fontSize: 12)),
                  ],
                ),
              ),
            ),
          ),
        ],
        Positioned(
          left: 16,
          top: 8,
          child: FilledButton.icon(
            onPressed: () {
              widget.onCancel();
            },
            style: FilledButton.styleFrom(
              backgroundColor: Colors.red.withOpacity(0.82),
              foregroundColor: Colors.white,
              shape: const StadiumBorder(),
              visualDensity: VisualDensity.compact,
            ),
            icon: const Icon(Icons.cancel, size: 18),
            label: const Text('取消'),
          ),
        ),
      ],
    );
  }

  Widget _presetBar() {
    return SizedBox(
      height: 92,
      child: LayoutBuilder(
        builder: (context, constraints) {
          const inset = 16.0;
          const spacing = 8.0;
          final width = ((constraints.maxWidth - 2 * inset - 3 * spacing) / 4).clamp(64.0, 160.0);
          return ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: inset, vertical: 8),
            itemCount: EnhancePreset.values.length,
            separatorBuilder: (context, index) => const SizedBox(width: spacing),
            itemBuilder: (context, index) {
              final preset = EnhancePreset.values[index];
              final selected = preset == _selected;
              final available = _isAvailable(preset);
              return Opacity(
                opacity: available ? 1 : 0.45,
                child: SizedBox(
                  width: width,
                  height: 76,
                  child: Material(
                    color: selected
                        ? Colors.green.withOpacity(0.25)
                        : Colors.white.withOpacity(0.08),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                      side: BorderSide(
                        color: selected ? Colors.greenAccent : Colors.transparent,
                        width: 1.5,
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      onTap: available && !_processing ? () => _select(preset) : null,
                      child: Padding(
                        padding: const EdgeInsets.all(4),
                        child: Column(
                          children: [
                            Expanded(
                              child: Container(
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(6),
                                  gradient: _swatch(preset),
                                ),
                              ),
                            ),
                            const SizedBox(height: 3),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Flexible(
                                  child: Text(
                                    preset.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                ),
                                if (preset.showsPlusBadge) ...[
                                  const SizedBox(width: 3),
                                  const PlusBadge(),
                                ],
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }

  LinearGradient _swatch(EnhancePreset preset) {
    switch (preset) {
      case EnhancePreset.original:
        return const LinearGradient(colors: [Color(0xFF6E6E6E), Color(0xFF3A3A3A)]);
      case EnhancePreset.classical:
        return const LinearGradient(colors: [Color(0xFFC8B38E), Color(0xFF7A6547)]);
      case EnhancePreset.modern:
      case EnhancePreset.modernPlus:
        return const LinearGradient(colors: [Color(0xFFF4F4F4), Color(0xFFB9C4CF)]);
      case EnhancePreset.crispBW:
        return const LinearGradient(colors: [Color(0xFFFDFDFD), Color(0xFF111111)]);
      case EnhancePreset.deepRescue:
      case EnhancePreset.deepRescuePlus:
        return const LinearGradient(colors: [Color(0xFF9AA6B5), Color(0xFF3C4652)]);
      case EnhancePreset.archival:
        return const LinearGradient(colors: [Color(0xFFD8C9A5), Color(0xFF8E7A55)]);
    }
  }

  Widget _actionBar() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          _barButton(icon: Icons.crop, title: '裁剪', onTap: widget.onCrop),
          const SizedBox(width: 10),
          _barButton(
            icon: Icons.tune,
            title: '调整',
            onTap: _processing ? null : _openAdjust,
          ),
          const Spacer(),
          FilledButton.icon(
            onPressed: _processing ? null : () => widget.onApply(_preview),
            style: FilledButton.styleFrom(
              backgroundColor: Colors.green,
              foregroundColor: Colors.white,
              shape: const StadiumBorder(),
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
            ),
            icon: const Icon(Icons.check),
            label: const Text('采纳'),
          ),
        ],
      ),
    );
  }

  Widget _barButton({
    required IconData icon,
    required String title,
    required VoidCallback? onTap,
  }) {
    return Opacity(
      opacity: onTap == null ? 0.5 : 1,
      child: TextButton.icon(
        onPressed: onTap,
        style: TextButton.styleFrom(
          foregroundColor: Colors.white,
          backgroundColor: Colors.white.withOpacity(0.12),
          shape: const StadiumBorder(),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        ),
        icon: Icon(icon, size: 18),
        label: Text(title),
      ),
    );
  }
}

class _AdjustSheet extends StatefulWidget {
  const _AdjustSheet({required this.initial});
  final ScanProcessingAdjustment initial;

  @override
  State<_AdjustSheet> createState() => _AdjustSheetState();
}

class _AdjustSheetState extends State<_AdjustSheet> {
  late ScanProcessingAdjustment _value = widget.initial.copyWith();

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
            child: Row(
              children: [
                Text('调整', style: Theme.of(context).textTheme.titleMedium),
                const Spacer(),
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(context).pop(_value),
                  child: const Text('完成'),
                ),
              ],
            ),
          ),
          SwitchListTile(
            title: const Text('去摩尔纹'),
            value: _value.removeMoire,
            onChanged: (value) => setState(() => _value.removeMoire = value),
          ),
          SwitchListTile(
            title: const Text('文本方向分类'),
            value: _value.textDirection,
            onChanged: (value) => setState(() => _value.textDirection = value),
          ),
          SwitchListTile(
            title: const Text('曲面展平'),
            value: _value.flattenCurve,
            onChanged: (value) => setState(() => _value.flattenCurve = value),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 4, 20, 20),
            child: Text(
              '仅作用于当前这张图片，默认值来自「设置 → 模型预设」。'
              '完成后按新开关从原图重新处理，再套用当前增强预设；未配置模型的步骤自动跳过。',
              style: TextStyle(fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }
}
