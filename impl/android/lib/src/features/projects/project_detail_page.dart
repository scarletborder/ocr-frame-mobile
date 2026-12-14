import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../core/model_stages.dart';
import '../../core/model_store.dart';
import '../../core/project_library.dart';
import '../../core/projects.dart';
import '../../core/translation_language.dart';
import '../../ui/common.dart';
import '../../ui/theme.dart';
import '../recognize/page_detail_page.dart';
import 'project_row.dart';

class ProjectDetailPage extends StatelessWidget {
  const ProjectDetailPage({
    super.key,
    required this.projectID,
    required this.library,
    required this.store,
    required this.stages,
    required this.onAddMaterial,
  });

  final String projectID;
  final ProjectLibrary library;
  final ModelStore store;
  final ModelStageDirector stages;
  final void Function(String projectID) onAddMaterial;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: library,
      builder: (context, _) {
        final project = library.project(projectID);
        if (project == null) {
          return Scaffold(
            appBar: AppBar(title: const Text('项目详情')),
            body: const EmptyState(icon: Icons.folder_off_outlined, title: '项目已移除'),
          );
        }
        return Scaffold(
          appBar: AppBar(title: const Text('项目详情')),
          body: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 100),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _summary(context, project),
                const SizedBox(height: 18),
                _actions(context, project),
                const SizedBox(height: 18),
                LayoutBuilder(
                  builder: (context, constraints) {
                    final width = (constraints.maxWidth - 12) / 2;
                    return Wrap(
                      spacing: 12,
                      runSpacing: 12,
                      children: [
                        for (final page in project.pages)
                          SizedBox(
                            width: width,
                            child: _pageTile(context, project, page),
                          ),
                        SizedBox(width: width, child: _addTile(context)),
                      ],
                    );
                  },
                ),
              ],
            ),
          ),
          floatingActionButton: FloatingActionButton(
            onPressed: () => onAddMaterial(projectID),
            tooltip: '添加材料',
            child: const Icon(Icons.add),
          ),
        );
      },
    );
  }

  Widget _summary(BuildContext context, LocalProject project) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: kCardBackground,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            project.name,
            style: Theme.of(context).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Text(
                library.pageCountLabel(project, store.translationTargetCode),
                style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant),
              ),
              const Spacer(),
              ProjectStatusLabel(
                project: project,
                target: store.translationTargetCode,
                activeTask: library.activeTask,
              ),
            ],
          ),
          const Divider(height: 24),
          LabeledValueRow('创建时间', _formatDate(project.createdAt)),
          LabeledValueRow('更新时间', _formatDate(project.updatedAt)),
          LabeledValueRow('翻译目标', store.translationTargetLanguage.name),
        ],
      ),
    );
  }

  Widget _actions(BuildContext context, LocalProject project) {
    final recognizing = project.hasQueuedPages;
    final translating = project.hasQueuedTranslations;
    final canTranslate = store.translationPath != null &&
        project.donePageCount > 0 &&
        !recognizing &&
        !translating &&
        project.needsTranslation(store.translationTargetCode);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: recognizing && library.activeTask != ProjectQueueTask.recognize
                  ? FilledButton.icon(
                      onPressed: () => unawaited(library.startRecognition(stages)),
                      icon: const Icon(Icons.play_circle_outline, size: 18),
                      label: const Text('继续识别'),
                    )
                  : FilledButton.icon(
                      onPressed: recognizing || project.pages.isEmpty
                          ? null
                          : () => _startRecognition(context, project),
                      icon: const Icon(Icons.filter_center_focus, size: 18),
                      label: const Text('开始识别'),
                    ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: translating && library.activeTask != ProjectQueueTask.translate
                  ? OutlinedButton.icon(
                      onPressed: () => unawaited(library.startTranslation(
                        stages,
                        store.translationTargetLanguage,
                      )),
                      icon: const Icon(Icons.play_circle_outline, size: 18),
                      label: const Text('继续翻译'),
                    )
                  : OutlinedButton.icon(
                      onPressed: canTranslate ? () => _startTranslation(project) : null,
                      icon: const Icon(Icons.translate, size: 18),
                      label: Text(translating ? '翻译中…' : '开始翻译'),
                    ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          _translationHint(project),
          style: TextStyle(
            fontSize: 11,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 10),
        _progress(context, project),
      ],
    );
  }

  Widget _progress(BuildContext context, LocalProject project) {
    final task = project.hasQueuedPages
        ? ProjectQueueTask.recognize
        : project.hasQueuedTranslations
            ? ProjectQueueTask.translate
            : ProjectQueueTask.recognize;
    final queued = project.hasQueuedPages || project.hasQueuedTranslations;
    final running = queued && library.activeTask == task;
    final summary = project.translationSummary(store.translationTargetCode);
    final done = task == ProjectQueueTask.recognize ? project.donePageCount : summary.translated;
    final total = task == ProjectQueueTask.recognize ? project.pageCount : summary.translatable;
    final name = task == ProjectQueueTask.recognize ? '识别' : '翻译';
    final title = running ? '$name中' : queued ? '$name已暂停' : '$name进度';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text(
              '$title $done/$total 页',
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const Spacer(),
            if (running)
              TextButton.icon(
                onPressed: () => unawaited(library.pauseActiveTask()),
                icon: const Icon(Icons.pause_circle_outline, size: 16),
                label: const Text('暂停'),
              ),
          ],
        ),
        LinearProgressIndicator(
          value: done / (total <= 0 ? 1 : total),
          minHeight: 5,
          borderRadius: BorderRadius.circular(3),
        ),
      ],
    );
  }

  Widget _pageTile(BuildContext context, LocalProject project, LocalProjectPage page) {
    final assets = library.assets(project.id, page.id);
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (context) => PageDetailPage(
          projectID: project.id,
          pageID: page.id,
          library: library,
        ),
      )),
      child: Container(
        decoration: BoxDecoration(
          color: kCardBackground,
          borderRadius: BorderRadius.circular(10),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          children: [
            SizedBox(
              height: 134,
              width: double.infinity,
              child: File(assets.thumbnailPath).existsSync()
                  ? Image.file(
                      File(assets.thumbnailPath),
                      fit: BoxFit.contain,
                      gaplessPlayback: true,
                    )
                  : const Icon(Icons.description_outlined, color: Colors.grey),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 5, 8, 7),
              child: Row(
                children: [
                  Text('第 ${page.pageIndex} 页', style: const TextStyle(fontSize: 12)),
                  const Spacer(),
                  if (page.translationStatus == LocalTranslationStatus.failed)
                    const Icon(Icons.translate, size: 14, color: Colors.orange)
                  else if (page.translationStatus == LocalTranslationStatus.done)
                    const Icon(Icons.translate, size: 14, color: Colors.blue),
                  const SizedBox(width: 4),
                  if (page.status == LocalPageStatus.failed)
                    const Icon(Icons.error_outline, size: 14, color: Colors.red)
                  else if (page.status == LocalPageStatus.done)
                    const Icon(Icons.check_circle_outline, size: 14, color: Colors.green)
                  else
                    const Icon(Icons.schedule, size: 14, color: Colors.grey),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _addTile(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () => onAddMaterial(projectID),
      child: Container(
        height: 170,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: Colors.grey.shade400, width: 1),
        ),
        child: const Icon(Icons.add, size: 30),
      ),
    );
  }

  Future<void> _startRecognition(BuildContext context, LocalProject project) async {
    var reprocess = false;
    if (project.donePageCount > 0) {
      final choice = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('此项目部分材料已经处理，对他们怎么做？'),
          actions: [
            TextButton(
              onPressed: project.donePageCount == project.pageCount
                  ? null
                  : () => Navigator.of(context).pop('new'),
              child: const Text('仅处理新材料'),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop('all'),
              style: TextButton.styleFrom(foregroundColor: Colors.red),
              child: const Text('重新处理'),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('取消'),
            ),
          ],
        ),
      );
      if (choice == null) return;
      reprocess = choice == 'all';
    }
    final queued = await library.enqueue(project.id, reprocess: reprocess);
    if (!queued) return;
    unawaited(library.startRecognition(stages));
  }

  Future<void> _startTranslation(LocalProject project) async {
    final queued = await library.enqueueTranslation(
      project.id,
      store.translationTargetLanguage,
    );
    if (!queued) return;
    unawaited(library.startTranslation(stages, store.translationTargetLanguage));
  }

  String _translationHint(LocalProject project) {
    if (store.translationPath == null) {
      return '尚未选择翻译模型：请到「设置 → 模型文件 → 翻译」选择 Hy-MT 系列 .gguf。';
    }
    if (project.donePageCount == 0) return '先完成识别，再开始翻译。';
    final target = store.translationTargetCode;
    if (project.translationSummary(target).isComplete) {
      return '已按「${store.translationTargetLanguage.name}」译完全部页面。';
    }
    String? other;
    for (final code in project.recordedTranslationTargets) {
      if (code != target) {
        other = code;
        break;
      }
    }
    if (other != null) {
      final name = TranslationLanguage.byCode(other)?.name ?? other;
      return '已有「$name」译文；当前目标是「${store.translationTargetLanguage.name}」，开始翻译会覆盖旧译文。';
    }
    return '翻译会暂停识别任务并卸载识别模型；目标语言在「设置 → 翻译设置」里修改。';
  }

  static String _formatDate(DateTime value) {
    String two(int number) => number.toString().padLeft(2, '0');
    return '${value.year}/${two(value.month)}/${two(value.day)} ${two(value.hour)}:${two(value.minute)}';
  }
}
