import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../core/models.dart';
import '../../core/page_markdown_composer.dart';
import '../../core/project_library.dart';
import '../../core/projects.dart';
import 'page_image_view.dart';

class PageDetailPage extends StatefulWidget {
  const PageDetailPage({
    super.key,
    required this.projectID,
    required this.pageID,
    required this.library,
  });

  final String projectID;
  final String pageID;
  final ProjectLibrary library;

  @override
  State<PageDetailPage> createState() => _PageDetailPageState();
}

class _PageDetailPageState extends State<PageDetailPage> {
  int _tab = 0;
  PageTextMode _mode = PageTextMode.original;
  bool _showOriginal = false;
  PageOutput? _output;
  PageTranslation? _translation;
  Uint8List? _originalBytes;
  String? _error;
  bool _loading = true;

  LocalProjectPage? get _page {
    final project = widget.library.project(widget.projectID);
    if (project == null) return null;
    for (final page in project.pages) {
      if (page.id == widget.pageID) return page;
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final page = _page;
    if (page == null) {
      setState(() {
        _loading = false;
        _error = '页面已移除。';
      });
      return;
    }
    final assets = widget.library.assets(widget.projectID, widget.pageID);
    try {
      if (page.status == LocalPageStatus.done) {
        final output = assets.result();
        final translation = assets.translation();
        if (!mounted) return;
        setState(() {
          _output = output;
          _translation = translation;
          _loading = false;
        });
      } else {
        final bytes = File(assets.originalPath).readAsBytesSync();
        if (!mounted) return;
        setState(() {
          _originalBytes = bytes;
          _error = page.error;
          _loading = false;
        });
      }
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$error';
      });
    }
  }

  bool get _hasTranslation => _translation?.hasAnyText == true;
  PageTextMode get _effectiveMode => _hasTranslation ? _mode : PageTextMode.original;

  @override
  Widget build(BuildContext context) {
    final output = _output;
    return Scaffold(
      appBar: AppBar(
        title: const Text('识别结果'),
        actions: [
          if (output != null && _tab != 2)
            Padding(
              padding: const EdgeInsets.only(right: 16),
              child: Center(
                child: Text(
                  '${output.seconds.toStringAsFixed(1)}s',
                  style: TextStyle(
                    fontSize: 13,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          if (output != null && _tab == 2)
            TextButton(
              onPressed: () => setState(() => _showOriginal = !_showOriginal),
              child: Text(_showOriginal ? '返回图像' : '查看原图'),
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : output == null
              ? _originalView()
              : _resultView(output),
    );
  }

  Widget _originalView() {
    final bytes = _originalBytes;
    if (bytes == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(_error ?? '无法打开页面'),
        ),
      );
    }
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        children: [
          Image.memory(bytes, fit: BoxFit.contain),
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(_error!, style: const TextStyle(fontSize: 13)),
          ],
        ],
      ),
    );
  }

  Widget _resultView(PageOutput output) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: SegmentedButton<int>(
            segments: [
              const ButtonSegment(value: 0, label: Text('Markdown')),
              ButtonSegment(value: 1, label: Text('版面块 ${output.blocks.length}')),
              const ButtonSegment(value: 2, label: Text('图像')),
            ],
            selected: {_tab},
            onSelectionChanged: (values) => setState(() {
              _tab = values.first;
              if (_tab != 2) _showOriginal = false;
            }),
          ),
        ),
        Expanded(
          child: switch (_tab) {
            0 => _markdownView(output),
            1 => _blockList(output),
            _ => PageImageView(
                output: output,
                showOriginal: _showOriginal,
                onSelectBlock: (block) => setState(() => _tab = 1),
              ),
          },
        ),
      ],
    );
  }

  Widget _markdownView(PageOutput output) {
    final span = PageMarkdownComposer.compose(
      markdown: output.markdown,
      blocks: output.blocks,
      translation: _translation,
      mode: _effectiveMode,
      style: const TextStyle(fontSize: 17, height: 1.9, color: Colors.black87),
    );
    return Stack(
      children: [
        SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 64),
          child: output.markdown.isEmpty
              ? const Text('（未识别出文本）')
              : SelectableText.rich(span),
        ),
        Positioned(
          right: 16,
          bottom: 16,
          child: PopupMenuButton<PageTextMode>(
            tooltip: '文本显示方式',
            onSelected: (mode) => setState(() => _mode = mode),
            itemBuilder: (context) => [
              for (final mode in PageTextMode.values)
                PopupMenuItem(
                  value: mode,
                  enabled: mode == PageTextMode.original || _hasTranslation,
                  child: Row(
                    children: [
                      if (_effectiveMode == mode)
                        const Icon(Icons.check, size: 18)
                      else
                        const SizedBox(width: 18),
                      const SizedBox(width: 8),
                      Text(mode.title),
                    ],
                  ),
                ),
              if (_translation != null) ...[
                const PopupMenuDivider(),
                PopupMenuItem(
                  enabled: false,
                  child: Text('译文：${_translation!.targetName}'),
                ),
              ],
            ],
            child: Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surface,
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withOpacity(0.14),
                    blurRadius: 6,
                    offset: const Offset(0, 2),
                  ),
                ],
              ),
              child: Icon(
                _effectiveMode == PageTextMode.original
                    ? Icons.chat_bubble_outline
                    : Icons.chat_bubble,
                color: Theme.of(context).colorScheme.primary,
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _blockList(PageOutput output) {
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
      itemCount: output.blocks.length,
      separatorBuilder: (_, __) => const Divider(height: 18),
      itemBuilder: (context, index) {
        final block = output.blocks[index];
        final translated = _translation?.segmentAt(index);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.primary.withOpacity(0.12),
                    borderRadius: BorderRadius.circular(99),
                  ),
                  child: Text(
                    block.label,
                    style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  block.order > 0 ? '#${block.order}' : '不排序',
                  style: TextStyle(
                    fontSize: 11,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
                const Spacer(),
                Text(
                  block.recognized ? '已识别' : (block.isImageLike ? '插图' : '未识别'),
                  style: TextStyle(
                    fontSize: 11,
                    color: block.recognized || block.isImageLike
                        ? Theme.of(context).colorScheme.onSurfaceVariant
                        : Colors.orange,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            SelectableText(
              block.text.isEmpty ? '—' : block.text,
              style: const TextStyle(fontSize: 16, height: 1.6),
            ),
            if (translated != null) ...[
              const SizedBox(height: 4),
              SelectableText(
                translated,
                style: const TextStyle(fontSize: 16, height: 1.6, color: Colors.blue),
              ),
            ],
            if (!block.recognized && block.error.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                block.error,
                style: const TextStyle(fontSize: 11, color: Colors.orange),
              ),
            ],
          ],
        );
      },
    );
  }
}
