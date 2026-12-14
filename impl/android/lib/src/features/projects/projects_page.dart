import 'package:flutter/material.dart';

import '../../core/model_store.dart';
import '../../core/project_library.dart';
import '../../core/projects.dart';
import '../../ui/common.dart';
import '../../ui/theme.dart';
import 'project_row.dart';

enum ProjectSort {
  name('名称'),
  created('创建时间'),
  updated('更新时间');

  const ProjectSort(this.title);
  final String title;
}

class ProjectsPage extends StatefulWidget {
  const ProjectsPage({
    super.key,
    required this.store,
    required this.library,
    required this.onOpenProject,
    required this.onAddProject,
  });

  final ModelStore store;
  final ProjectLibrary library;
  final void Function(String id) onOpenProject;
  final VoidCallback onAddProject;

  @override
  State<ProjectsPage> createState() => _ProjectsPageState();
}

class _ProjectsPageState extends State<ProjectsPage> {
  bool _selecting = false;
  final Set<String> _selection = {};
  ProjectSort _sort = ProjectSort.updated;
  final TextEditingController _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  List<LocalProject> get _sorted {
    final values = List<LocalProject>.of(widget.library.projects);
    final keyword = _search.text.trim().toLowerCase();
    if (keyword.isNotEmpty) {
      values.removeWhere((project) => !project.name.toLowerCase().contains(keyword));
    }
    switch (_sort) {
      case ProjectSort.updated:
        values.sort((lhs, rhs) {
          final updated = rhs.updatedAt.compareTo(lhs.updatedAt);
          if (updated != 0) return updated;
          return lhs.id.compareTo(rhs.id);
        });
      case ProjectSort.created:
        values.sort((lhs, rhs) {
          final created = rhs.createdAt.compareTo(lhs.createdAt);
          if (created != 0) return created;
          return lhs.id.compareTo(rhs.id);
        });
      case ProjectSort.name:
        values.sort((lhs, rhs) {
          final name = lhs.name.toLowerCase().compareTo(rhs.name.toLowerCase());
          if (name != 0) return name;
          return lhs.id.compareTo(rhs.id);
        });
    }
    return values;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('项目'),
        actions: [
          if (_selecting)
            TextButton(
              onPressed: () => setState(() {
                _selecting = false;
                _selection.clear();
              }),
              child: const Text('完成'),
            )
          else
            PopupMenuButton<String>(
              icon: const Icon(Icons.more_horiz),
              onSelected: (value) {
                if (value == 'select') {
                  setState(() {
                    _selecting = true;
                    _selection.clear();
                  });
                } else {
                  setState(() => _sort = ProjectSort.values.byName(value));
                }
              },
              itemBuilder: (context) => [
                const PopupMenuItem(value: 'select', child: Text('选择')),
                const PopupMenuDivider(),
                for (final option in ProjectSort.values)
                  PopupMenuItem(
                    value: option.name,
                    child: Row(
                      children: [
                        if (option == _sort)
                          const Icon(Icons.check, size: 18)
                        else
                          const SizedBox(width: 18),
                        const SizedBox(width: 8),
                        Text(option.title),
                      ],
                    ),
                  ),
              ],
            ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: TextField(
              controller: _search,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: '搜索项目名称',
                prefixIcon: const Icon(Icons.search),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                isDense: true,
              ),
            ),
          ),
          Expanded(child: _projectList()),
        ],
      ),
      floatingActionButton: _selecting ? null : FloatingActionButton(
        onPressed: widget.onAddProject,
        tooltip: '添加材料',
        child: const Icon(Icons.add),
      ),
      bottomNavigationBar: _selecting
          ? SafeArea(
              child: Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: Material(
                    color: Theme.of(context).colorScheme.surface,
                    elevation: 4,
                    borderRadius: BorderRadius.circular(99),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          tooltip: '重命名',
                          onPressed: _selection.length == 1 ? _beginRename : null,
                          icon: const Icon(Icons.edit_outlined),
                        ),
                        Container(width: 1, height: 22, color: Theme.of(context).dividerColor),
                        IconButton(
                          tooltip: '删除',
                          color: Colors.red,
                          onPressed: _selection.isEmpty ? null : _confirmRemove,
                          icon: const Icon(Icons.delete_outline),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            )
          : null,
    );
  }

  Widget _projectList() {
    return AnimatedBuilder(
      animation: widget.library,
      builder: (context, _) {
        if (widget.library.projects.isEmpty) {
          return const EmptyState(icon: Icons.folder_outlined, title: '还没有项目');
        }
        final projects = _sorted;
        if (projects.isEmpty) {
          return const EmptyState(icon: Icons.search_off_outlined, title: '没有匹配的项目');
        }
        return ListView.separated(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 110),
          itemCount: projects.length,
          separatorBuilder: (_, __) => const SizedBox(height: 8),
          itemBuilder: (context, index) {
            final project = projects[index];
            final selected = _selection.contains(project.id);
            return InkWell(
              borderRadius: BorderRadius.circular(14),
              onTap: () {
                if (_selecting) {
                  setState(() {
                    if (!_selection.add(project.id)) _selection.remove(project.id);
                  });
                } else {
                  widget.onOpenProject(project.id);
                }
              },
              onLongPress: () {
                if (_selecting) return;
                setState(() {
                  _selecting = true;
                  _selection
                    ..clear()
                    ..add(project.id);
                });
              },
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
                decoration: BoxDecoration(
                  color: kCardBackground,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Row(
                  children: [
                    if (_selecting) ...[
                      Icon(
                        selected ? Icons.check_circle : Icons.circle_outlined,
                        color: selected ? kAccent : Theme.of(context).colorScheme.outline,
                        size: 22,
                      ),
                      const SizedBox(width: 12),
                    ],
                    Expanded(
                      child: ProjectRow(
                        project: project,
                        target: widget.store.translationTargetCode,
                        activeTask: widget.library.activeTask,
                        library: widget.library,
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _beginRename() async {
    final id = _selection.first;
    final project = widget.library.project(id);
    if (project == null) return;
    final controller = TextEditingController(text: project.name);
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('重命名项目'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(labelText: '项目名称'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(controller.text),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (name == null) return;
    final ok = await widget.library.rename(id, name);
    if (!mounted) return;
    if (ok) {
      setState(() {
        _selecting = false;
        _selection.clear();
      });
    }
  }

  Future<void> _confirmRemove() async {
    final count = _selection.length;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('移除所选的 $count 个项目？'),
        content: const Text('项目会退出识别队列，材料和识别结果也会从设备上删除。'),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('取消')),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('移除'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await widget.library.remove(Set<String>.of(_selection));
    if (!mounted) return;
    setState(() {
      _selecting = false;
      _selection.clear();
    });
  }
}
