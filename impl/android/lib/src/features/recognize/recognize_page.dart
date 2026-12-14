import 'package:flutter/material.dart';

import '../../core/model_store.dart';
import '../../core/project_library.dart';
import '../../ui/theme.dart';
import '../projects/project_row.dart';

class RecognizePage extends StatelessWidget {
  const RecognizePage({
    super.key,
    required this.store,
    required this.library,
    required this.onTakePhoto,
    required this.onSelectPhotos,
    required this.onSelectFiles,
    required this.onSelectPdf,
    required this.onOpenProject,
    required this.onOpenAllProjects,
  });

  final ModelStore store;
  final ProjectLibrary library;
  final VoidCallback onTakePhoto;
  final VoidCallback onSelectPhotos;
  final VoidCallback onSelectFiles;
  final VoidCallback onSelectPdf;
  final void Function(String id) onOpenProject;
  final Future<void> Function() onOpenAllProjects;

  static const recentLimit = 5;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('识别')),
      body: AnimatedBuilder(
        animation: Listenable.merge([store, library]),
        builder: (context, _) {
          final recent = library.recentProjects.take(recentLimit).toList(growable: false);
          return GestureDetector(
            onVerticalDragEnd: (details) {
              if ((details.primaryVelocity ?? 0) < -420) {
                onOpenAllProjects();
              }
            },
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
              children: [
                Center(child: _cameraButton(context)),
                const SizedBox(height: 20),
                Row(
                  children: [
                    Expanded(
                      child: _imageSourceMenu(context),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: _entryButton(context, Icons.picture_as_pdf_outlined, '选择pdf',
                          onSelectPdf),
                    ),
                  ],
                ),
                if (!store.isReady) ...[
                  const SizedBox(height: 18),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.error_outline,
                          size: 18, color: Theme.of(context).colorScheme.outline),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          store.recognizeScheme.isVLLine
                              ? '识别前请在设置中配置识别模型。'
                              : '传统 OCR 识别缺少文本检测 / 文本识别 / 字符表，请在设置中补齐。',
                          style: TextStyle(
                            fontSize: 13,
                            color: Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
                if (recent.isNotEmpty) ...[
                  const SizedBox(height: 24),
                  Text('最近项目',
                      style: Theme.of(context)
                          .textTheme
                          .titleMedium
                          ?.copyWith(fontWeight: FontWeight.w600)),
                  const SizedBox(height: 12),
                  Container(
                    decoration: BoxDecoration(
                      color: kCardBackground,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Column(
                      children: [
                        for (var index = 0; index < recent.length; index++) ...[
                          InkWell(
                            borderRadius: BorderRadius.circular(16),
                            onTap: () => onOpenProject(recent[index].id),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
                              child: ProjectRow(
                                project: recent[index],
                                target: store.translationTargetCode,
                                activeTask: library.activeTask,
                                library: library,
                              ),
                            ),
                          ),
                          if (index != recent.length - 1)
                            const Divider(height: 0.5, indent: 16),
                        ],
                      ],
                    ),
                  ),
                  if (library.projects.length > recent.length) ...[
                    const SizedBox(height: 6),
                    TextButton.icon(
                      onPressed: onOpenAllProjects,
                      icon: const Icon(Icons.folder_open_outlined, size: 18),
                      label: Text('进入项目，查看全部 ${library.projects.length} 个项目'),
                    ),
                  ],
                ],
                const SizedBox(height: 20),
                Center(
                  child: Text(
                    '向上滑动查看全部最近项目',
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).colorScheme.outline,
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _cameraButton(BuildContext context) {
    return GestureDetector(
      onTap: onTakePhoto,
      child: Container(
        width: 200,
        height: 200,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [kAccent, Color(0xB30A84FF)],
          ),
          boxShadow: [
            BoxShadow(
              color: kAccent.withOpacity(0.3),
              blurRadius: 16,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: const Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.camera, size: 46, color: Colors.white),
            SizedBox(height: 12),
            Text(
              '拍照识别',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: Colors.white),
            ),
          ],
        ),
      ),
    );
  }

  Widget _entryButton(BuildContext context, IconData icon, String title, VoidCallback action) {
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: action,
      child: _entryVisual(icon, title),
    );
  }

  Widget _imageSourceMenu(BuildContext context) {
    return PopupMenuButton<_ImageSource>(
      tooltip: '选择图片来源',
      onSelected: (source) {
        switch (source) {
          case _ImageSource.photos:
            onSelectPhotos();
          case _ImageSource.files:
            onSelectFiles();
        }
      },
      itemBuilder: (context) => const [
        PopupMenuItem(value: _ImageSource.photos, child: Text('从相册选择')),
        PopupMenuItem(value: _ImageSource.files, child: Text('从文件选择')),
      ],
      child: _entryVisual(Icons.photo_library_outlined, '选择图片'),
    );
  }

  Widget _entryVisual(IconData icon, String title) {
    return Container(
      height: 52,
      decoration: BoxDecoration(
        color: kCardBackground,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, size: 19),
          const SizedBox(width: 8),
          Text(title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w500)),
        ],
      ),
    );
  }
}

enum _ImageSource { photos, files }

/// 首页「下滑」后滑入的完整最近项目列表。
class RecentProjectsPage extends StatelessWidget {
  const RecentProjectsPage({
    super.key,
    required this.library,
    required this.store,
    required this.onOpenProject,
    required this.onClose,
  });

  final ProjectLibrary library;
  final ModelStore store;
  final void Function(String id) onOpenProject;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('最近项目'),
        leading: TextButton.icon(
          onPressed: onClose,
          icon: const Icon(Icons.keyboard_arrow_up, size: 18),
          label: const Text('收起'),
        ),
        leadingWidth: 92,
      ),
      body: AnimatedBuilder(
        animation: library,
        builder: (context, _) {
          final projects = library.recentProjects;
          if (projects.isEmpty) {
            return const Center(child: Text('还没有项目'));
          }
          return ListView.separated(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
            itemCount: projects.length,
            separatorBuilder: (_, __) => const SizedBox(height: 10),
            itemBuilder: (context, index) {
              final project = projects[index];
              return InkWell(
                borderRadius: BorderRadius.circular(16),
                onTap: () => onOpenProject(project.id),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
                  decoration: BoxDecoration(
                    color: kCardBackground,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: ProjectRow(
                    project: project,
                    target: store.translationTargetCode,
                    activeTask: library.activeTask,
                    library: library,
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }
}
