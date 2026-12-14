import 'package:flutter/material.dart';

import '../../core/project_library.dart';
import '../../core/projects.dart';
import '../../ui/common.dart';

class ProjectRow extends StatelessWidget {
  const ProjectRow({
    super.key,
    required this.project,
    required this.target,
    required this.activeTask,
    required this.library,
  });

  final LocalProject project;
  final String target;
  final ProjectQueueTask? activeTask;
  final ProjectLibrary library;

  bool get _recognizing => project.hasQueuedPages && activeTask == ProjectQueueTask.recognize;
  bool get _translating =>
      !_recognizing && project.hasQueuedTranslations && activeTask == ProjectQueueTask.translate;

  @override
  Widget build(BuildContext context) {
    final summary = project.translationSummary(target);
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                project.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w500),
              ),
              const SizedBox(height: 4),
              SizedBox(
                height: 20,
                child: _recognizing
                    ? _progress(project.donePageCount, project.pageCount)
                    : _translating
                        ? _progress(summary.translated, summary.translatable)
                        : Text(
                            library.pageCountLabel(project, target),
                            style: TextStyle(
                              fontSize: 13,
                              color: Theme.of(context).colorScheme.onSurfaceVariant,
                            ),
                          ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 12),
        ProjectStatusLabel(project: project, target: target, activeTask: activeTask),
      ],
    );
  }

  Widget _progress(int done, int total) {
    return Row(
      children: [
        Expanded(
          child: LinearProgressIndicator(
            value: done / (total <= 0 ? 1 : total),
            minHeight: 4,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        const SizedBox(width: 8),
        Text(
          '$done/$total 页',
          style: const TextStyle(fontSize: 13, fontFeatures: [FontFeature.tabularFigures()]),
        ),
      ],
    );
  }
}

class ProjectStatusLabel extends StatelessWidget {
  const ProjectStatusLabel({
    super.key,
    required this.project,
    required this.target,
    required this.activeTask,
  });

  final LocalProject project;
  final String target;
  final ProjectQueueTask? activeTask;

  (String, Color) get _status {
    if (project.hasQueuedPages) {
      return activeTask == ProjectQueueTask.recognize
          ? ('识别中', Colors.blue)
          : ('识别已暂停', Colors.orange);
    }
    if (project.hasQueuedTranslations) {
      return activeTask == ProjectQueueTask.translate
          ? ('翻译中', Colors.blue)
          : ('翻译已暂停', Colors.orange);
    }
    if (project.translationSummary(target).isComplete) return ('已翻译', Colors.green);
    if (project.pageCount > 0 && project.donePageCount == project.pageCount) {
      return ('已识别', Colors.green);
    }
    return ('待识别', Colors.amber);
  }

  @override
  Widget build(BuildContext context) {
    final (label, color) = _status;
    return StatusPill(label: label, color: color);
  }
}
