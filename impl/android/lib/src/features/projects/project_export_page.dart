import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/model_store.dart';
import '../../core/models.dart';
import '../../core/project_library.dart';
import '../../core/projects.dart';

/// 项目导出：只导出 Markdown（原文 / 译文 / 双语）。
///
/// 插图资源不随包导出，但共享核心生成的 `![](...)` 语法会原样保留，
/// 等后续实现资源打包后再补文件即可。
class ProjectExportPage extends StatefulWidget {
  const ProjectExportPage({
    super.key,
    required this.projectID,
    required this.library,
    required this.store,
  });

  final String projectID;
  final ProjectLibrary library;
  final ModelStore store;

  @override
  State<ProjectExportPage> createState() => _ProjectExportPageState();
}

class _ProjectExportPageState extends State<ProjectExportPage> {
  PageTextMode _mode = PageTextMode.original;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.library,
      builder: (context, _) {
        final project = widget.library.project(widget.projectID);
        if (project == null) {
          return Scaffold(
            appBar: AppBar(title: const Text('导出')),
            body: const EmptyExport(title: '项目已移除'),
          );
        }
        return Scaffold(
          appBar: AppBar(
            title: Text('导出 · ${project.name}'),
            actions: [
              IconButton(
                tooltip: '复制全部',
                icon: const Icon(Icons.copy_all_outlined),
                onPressed: () => _copy(_exportText(project)),
              ),
            ],
          ),
          body: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                child: SegmentedButton<PageTextMode>(
                  segments: [
                    for (final mode in PageTextMode.values)
                      ButtonSegment(value: mode, label: Text(mode.title)),
                  ],
                  selected: {_mode},
                  onSelectionChanged: (selected) => setState(() => _mode = selected.first),
                ),
              ),
              Expanded(
                child: ListView.separated(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
                  itemCount: project.pages.isEmpty ? 1 : project.pages.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 12),
                  itemBuilder: (context, index) {
                    if (project.pages.isEmpty) {
                      return const EmptyExport(title: '这个项目还没有页面');
                    }
                    final page = project.pages[index];
                    final assets = widget.library.assets(project.id, page.id);
                    final result = page.status == LocalPageStatus.done ? assets.resultMetadata() : null;
                    final translation = assets.translation();
                    final hasTranslation = translation?.hasAnyText ?? false;
                    final text = result == null
                        ? '（第 ${page.pageIndex} 页尚未识别）'
                        : _pageMarkdown(result, translation, hasTranslation);
                    return Card(
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: SelectableText(
                          '## 第 ${page.pageIndex} 页\n\n$text',
                          style: const TextStyle(fontSize: 16, height: 1.6),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  String _pageMarkdown(PageResult result, PageTranslation? translation, bool hasTranslation) {
    final mode = hasTranslation ? _mode : PageTextMode.original;
    if (mode == PageTextMode.original || translation == null) return result.markdown;
    final buffer = StringBuffer();
    for (var index = 0; index < result.blocks.length; index++) {
      final block = result.blocks[index];
      if (!block.recognized || block.text.trim().isEmpty) continue;
      final translated = translation.segmentAt(index);
      if (translated == null) continue;
      if (mode == PageTextMode.translated) {
        buffer.writeln(translated);
      } else {
        buffer.writeln(block.text.trim());
        buffer.writeln(translated);
      }
      buffer.writeln();
    }
    return buffer.toString().trim().isEmpty ? result.markdown : buffer.toString().trim();
  }

  String _exportText(LocalProject project) {
    final buffer = StringBuffer('# ${project.name}\n\n');
    for (final page in project.pages) {
      final assets = widget.library.assets(project.id, page.id);
      final result = page.status == LocalPageStatus.done ? assets.resultMetadata() : null;
      final translation = assets.translation();
      final hasTranslation = translation?.hasAnyText ?? false;
      buffer
        ..writeln('## 第 ${page.pageIndex} 页')
        ..writeln()
        ..writeln(result == null ? '（尚未识别）' : _pageMarkdown(result, translation, hasTranslation))
        ..writeln();
    }
    return buffer.toString();
  }

  Future<void> _copy(String text) async {
    final data = text.trim();
    if (data.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('没有可导出的内容')));
      }
      return;
    }
    await Clipboard.setData(ClipboardData(text: data));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已复制 Markdown 文本')));
    }
  }
}

class EmptyExport extends StatelessWidget {
  const EmptyExport({super.key, required this.title});

  final String title;

  @override
  Widget build(BuildContext context) => Center(child: Text(title));
}
