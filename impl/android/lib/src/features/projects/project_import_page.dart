import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;

import '../../core/image_tools.dart';
import '../../core/log_store.dart';
import '../../core/model_stages.dart';
import '../../core/project_library.dart';
import '../../core/scan_processor.dart';
import '../../ui/common.dart';
import '../scan/scan_flow_page.dart';

enum ImportKind { camera, images }

class ProjectImportResult {
  const ProjectImportResult({
    this.projectID,
    this.pageID,
    this.cancelled = false,
  });

  final String? projectID;
  final String? pageID;

  /// `cancelled == true` 表示用户主动结束导入：已保存的页留在库里，
  /// 但不再导航过去。
  final bool cancelled;
}

/// 导入一张 / 多张图片：逐张走扫描流程，采纳后交给 `ProjectLibrary.append` 落盘。
class ProjectImportPage extends StatefulWidget {
  const ProjectImportPage({
    super.key,
    required this.kind,
    this.images = const [],
    this.projectID,
    required this.enqueue,
    required this.library,
    required this.models,
    required this.paths,
    this.initialAdjustment,
    this.defaultName,
  });

  final ImportKind kind;
  final List<Uint8List> images;
  final String? projectID;
  final bool enqueue;
  final ProjectLibrary library;
  final ScanModelHost models;
  final ScanModelPaths paths;
  final ScanProcessingAdjustment? initialAdjustment;
  final String? defaultName;

  @override
  State<ProjectImportPage> createState() => _ProjectImportPageState();
}

enum _ImportErrorKind { unreadable, saveFailed }

class _ImportError {
  const _ImportError(this.message, this.kind);
  final String message;
  final _ImportErrorKind kind;
}

class _ProjectImportPageState extends State<ProjectImportPage> {
  int _index = 0;
  img.Image? _image;
  String? _projectID;
  String? _lastPage;
  bool _saving = false;
  bool _unreadable = false;
  img.Image? _retryImage;
  _ImportError? _error;
  bool _errorOpen = false;

  int get _count => widget.kind == ImportKind.camera ? 1 : widget.images.length;

  ScanProcessingAdjustment get _adjustment =>
      widget.initialAdjustment ?? ScanProcessingAdjustment.fromPaths(widget.paths);

  ScanModelPaths get _effectivePaths => widget.paths.withAdjustment(
        removeMoire: _adjustment.removeMoire,
        textDirection: _adjustment.textDirection,
        flattenCurve: _adjustment.flattenCurve,
      );

  bool get _isCamera => widget.kind == ImportKind.camera;

  @override
  void initState() {
    super.initState();
    _projectID = widget.projectID;
    unawaited(_load());
  }

  Future<void> _load() async {
    if (_isCamera || _index >= widget.images.length) return;
    if (_index == 0) {
      LogStore.instance.note('扫描：开始读取相册图片（${widget.images.length} 张）');
    }
    try {
      final decoded = ImageTools.decode(widget.images[_index]);
      if (!mounted) return;
      if (decoded == null) {
        setState(() => _unreadable = true);
        _reportError(
          '第 ${_index + 1} 张图片无法读取。',
          _ImportErrorKind.unreadable,
        );
        return;
      }
      setState(() => _image = decoded);
    } catch (error) {
      if (!mounted) return;
      setState(() => _unreadable = true);
      _reportError(
        '第 ${_index + 1} 张图片无法读取。',
        _ImportErrorKind.unreadable,
      );
      LogStore.instance.note('扫描：图片读取失败，$error', level: LogLevel.warn);
    }
  }

  void _reportError(String message, _ImportErrorKind kind) {
    if (!mounted) return;
    setState(() => _error = _ImportError(message, kind));
    if (_errorOpen) return;
    _errorOpen = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final failure = _error;
      if (failure == null) {
        _errorOpen = false;
        return;
      }
      final action = await showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (context) => AlertDialog(
          title: Text(failure.kind == _ImportErrorKind.saveFailed ? '无法保存材料' : '无法导入图片'),
          content: Text(failure.message),
          actions: failure.kind == _ImportErrorKind.saveFailed
              ? [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop('end'),
                    child: const Text('结束导入'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.of(context).pop('retry'),
                    child: const Text('重试'),
                  ),
                ]
              : [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop('end'),
                    child: const Text('结束导入'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.of(context).pop('skip'),
                    child: const Text('跳过此图'),
                  ),
                ],
        ),
      );
      _errorOpen = false;
      if (!mounted) return;
      setState(() => _error = null);
      if (action == 'skip') {
        _advance();
      } else if (action == 'retry') {
        final retry = _retryImage;
        if (retry != null) {
          _save(retry);
        } else {
          _advance();
        }
      } else {
        _close(cancelled: true);
      }
    });
  }

  Future<void> _save(img.Image image) async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _retryImage = image;
    });
    try {
      final result = await widget.library.append(
        image,
        projectID: _projectID ?? widget.projectID,
        enqueue: widget.enqueue,
        defaultName: widget.defaultName,
      );
      if (!mounted) return;
      _projectID = result.projectID;
      _lastPage = result.pageID;
      _retryImage = null;
      _advance();
    } catch (error) {
      if (!mounted) return;
      _reportError('$error', _ImportErrorKind.saveFailed);
      LogStore.instance.note('扫描：保存材料失败，$error', level: LogLevel.error);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _advance() {
    if (_index + 1 >= _count) {
      _close(cancelled: false);
      return;
    }
    setState(() {
      _image = null;
      _unreadable = false;
      _index += 1;
    });
    unawaited(_load());
  }

  void _close({required bool cancelled}) {
    if (!mounted) return;
    Navigator.of(context).pop(ProjectImportResult(
      projectID: _projectID,
      pageID: _lastPage,
      cancelled: cancelled,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final Widget child;
    if (_isCamera) {
      child = ScanFlowPage(
        initialImage: null,
        captureFrameMode: _effectivePaths.frameMode,
        models: widget.models,
        paths: _effectivePaths,
        onCancel: () => _close(cancelled: true),
        onFinish: (image) => unawaited(_save(image)),
      );
    } else if (_image != null) {
      child = ScanFlowPage(
        key: ValueKey(_index),
        initialImage: _image,
        captureFrameMode: _effectivePaths.frameMode,
        models: widget.models,
        paths: _effectivePaths,
        onCancel: () => _close(cancelled: true),
        onFinish: (image) => unawaited(_save(image)),
      );
    } else {
      child = FullScreenStage(
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!_unreadable) const CircularProgressIndicator(color: Colors.white),
              const SizedBox(height: 16),
              Text(
                '第 ${_index + 1} / $_count 张图片',
                style: const TextStyle(color: Colors.white),
              ),
              const SizedBox(height: 16),
              TextButton(
                onPressed: () => _close(cancelled: true),
                style: TextButton.styleFrom(foregroundColor: Colors.white),
                child: const Text('取消'),
              ),
            ],
          ),
        ),
      );
    }

    return Stack(
      children: [
        Positioned.fill(child: AbsorbPointer(absorbing: _saving, child: child)),
        if (_saving)
          Positioned.fill(
            child: ColoredBox(
              color: Colors.black.withOpacity(0.4),
              child: const Center(child: CircularProgressIndicator(color: Colors.white)),
            ),
          ),
      ],
    );
  }
}
