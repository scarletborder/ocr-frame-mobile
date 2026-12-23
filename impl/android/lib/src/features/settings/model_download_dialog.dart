import 'package:flutter/material.dart';

import '../../core/model_download.dart';

/// 单行文本：宽度超出容器时自动左右往返滚动（分支名称过长时使用）。
class AutoScrollText extends StatefulWidget {
  const AutoScrollText({super.key, required this.text, this.style});

  final String text;
  final TextStyle? style;

  @override
  State<AutoScrollText> createState() => _AutoScrollTextState();
}

class _AutoScrollTextState extends State<AutoScrollText>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  double _overflow = 0;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _configure(double overflow) {
    if (overflow <= 1) {
      if (_overflow != 0) {
        _overflow = 0;
        _controller.stop();
        _controller.value = 0;
      }
      return;
    }
    if ((overflow - _overflow).abs() < 0.5 && _controller.isAnimating) return;
    _overflow = overflow;
    final millis = (overflow / 30 * 1000).clamp(1200, 12000).round();
    _controller.duration = Duration(milliseconds: millis);
    _controller.repeat(reverse: true);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final style = widget.style ??
            DefaultTextStyle.of(context).style.copyWith(fontSize: 14);
        final painter = TextPainter(
          text: TextSpan(text: widget.text, style: style),
          maxLines: 1,
          textDirection: Directionality.of(context),
        )..layout();
        final overflow = painter.width - constraints.maxWidth;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _configure(overflow);
        });
        return ClipRect(
          child: SizedBox(
            height: painter.height,
            width: constraints.maxWidth,
            child: AnimatedBuilder(
              animation: _controller,
              builder: (context, child) => Transform.translate(
                offset: Offset(-_overflow * _controller.value, 0),
                child: child,
              ),
              child: OverflowBox(
                alignment: AlignmentDirectional.centerStart,
                maxWidth: double.infinity,
                child: Text(
                  widget.text,
                  style: style,
                  maxLines: 1,
                  softWrap: false,
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

Widget _sourceIcon(ModelDownloadSource source) {
  return Image.asset(
    source.iconAssetPath,
    width: 20,
    height: 20,
    semanticLabel: source.title,
    errorBuilder: (context, error, stackTrace) =>
        Icon(Icons.cloud_outlined, size: 20, semanticLabel: source.title),
  );
}

/// 「选择一个分支」居中对话框：左侧模型名（过长自动滚动），右侧来源图标。
class ModelBranchSelectionDialog extends StatelessWidget {
  const ModelBranchSelectionDialog({
    super.key,
    required this.title,
    required this.branches,
  });

  final String title;
  final List<ModelDownloadBranch> branches;

  @override
  Widget build(BuildContext context) {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return AlertDialog(
      title: const Text('选择一个分支'),
      content: SizedBox(
        width: double.maxFinite,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              title,
              style: TextStyle(fontSize: 12, color: muted),
            ),
            const SizedBox(height: 12),
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < branches.length; i++) ...[
                      _BranchItem(
                        branch: branches[i],
                        onTap: () => Navigator.of(context).pop(branches[i]),
                      ),
                      if (i != branches.length - 1) const SizedBox(height: 8),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
      ],
    );
  }
}

class _BranchItem extends StatelessWidget {
  const _BranchItem({required this.branch, required this.onTap});

  final ModelDownloadBranch branch;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest.withOpacity(0.45),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: [
            Expanded(
              child: AutoScrollText(
                text: branch.name,
                style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
              ),
            ),
            const SizedBox(width: 8),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < branch.sources.length; i++) ...[
                  _sourceIcon(branch.sources[i]),
                  if (i != branch.sources.length - 1) const SizedBox(width: 6),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 「选择下载源」居中对话框。
class ModelSourceSelectionDialog extends StatelessWidget {
  const ModelSourceSelectionDialog({
    super.key,
    required this.title,
    required this.branch,
  });

  final String title;
  final ModelDownloadBranch branch;

  @override
  Widget build(BuildContext context) {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return AlertDialog(
      title: const Text('选择下载源'),
      content: SizedBox(
        width: double.maxFinite,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              title,
              style: TextStyle(fontSize: 12, color: muted),
            ),
            const SizedBox(height: 12),
            for (var i = 0; i < branch.sources.length; i++) ...[
              InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () => Navigator.of(context).pop(branch.sources[i]),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.surfaceContainerHighest.withOpacity(0.45),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      _sourceIcon(branch.sources[i]),
                      const SizedBox(width: 10),
                      Text(branch.sources[i].title, style: const TextStyle(fontSize: 14)),
                      const Spacer(),
                    ],
                  ),
                ),
              ),
              if (i != branch.sources.length - 1) const SizedBox(height: 8),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
      ],
    );
  }
}

/// 下载进度对话框：每个文件独立一条进度条，纵向排列。
class ModelDownloadDialog extends StatelessWidget {
  const ModelDownloadDialog({super.key, required this.manager});

  final ModelDownloadManager manager;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: manager,
      builder: (context, _) {
        final files = manager.files;
        final muted = Theme.of(context).colorScheme.onSurfaceVariant;
        return PopScope(
          canPop: !manager.isActive,
          child: AlertDialog(
            title: const Text('下载模型'),
            content: SizedBox(
              width: double.maxFinite,
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (files.length > 1) ...[
                      Text(
                        '共 ${files.length} 个文件，按顺序下载；每个文件独立显示进度。',
                        style: TextStyle(fontSize: 12, color: muted),
                      ),
                      const SizedBox(height: 12),
                    ],
                    for (var i = 0; i < files.length; i++) ...[
                      _FileProgressCard(state: files[i]),
                      if (i != files.length - 1) const SizedBox(height: 10),
                    ],
                    if (manager.phase == ModelDownloadPhase.installing) ...[
                      const SizedBox(height: 12),
                      const Row(
                        children: [
                          SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          SizedBox(width: 8),
                          Text('正在安装模型...'),
                        ],
                      ),
                    ],
                    if (manager.errorMessage != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        manager.errorMessage!,
                        style: const TextStyle(fontSize: 12, color: Colors.red),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            actions: [
              if (manager.canCancel)
                TextButton(
                  onPressed: manager.cancel,
                  child: const Text('终止下载', style: TextStyle(color: Colors.red)),
                ),
              if (manager.isFinished)
                FilledButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text(manager.phase == ModelDownloadPhase.completed ? '完成' : '关闭'),
                ),
            ],
          ),
        );
      },
    );
  }
}

class _FileProgressCard extends StatelessWidget {
  const _FileProgressCard({required this.state});

  final ModelDownloadFileState state;

  @override
  Widget build(BuildContext context) {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final color = _statusColor(context);
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest.withOpacity(0.45),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  state.file.fileName,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                _percentText(),
                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: color),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(99),
            child: LinearProgressIndicator(
              value: state.progress,
              minHeight: 6,
              color: color,
              backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            '已下载 ${ModelDownloadFormat.bytes(state.downloaded)} / ${ModelDownloadFormat.bytes(state.total)}',
            style: TextStyle(fontSize: 11, color: muted),
          ),
          const SizedBox(height: 2),
          Text(
            _detailText(),
            style: TextStyle(fontSize: 11, color: state.status == ModelDownloadFileStatus.failed ? Colors.red : muted),
          ),
        ],
      ),
    );
  }

  String _percentText() {
    switch (state.status) {
      case ModelDownloadFileStatus.completed:
        return '100%';
      case ModelDownloadFileStatus.cancelled:
        return '已终止';
      case ModelDownloadFileStatus.failed:
        return '失败';
      case ModelDownloadFileStatus.waiting:
        return '0%';
      case ModelDownloadFileStatus.downloading:
        return '${(state.progress * 100).round()}%';
    }
  }

  String _detailText() {
    switch (state.status) {
      case ModelDownloadFileStatus.downloading:
        return '速度 ${ModelDownloadFormat.speed(state.speed)} · 剩余时间 ${ModelDownloadFormat.eta(state.eta)}';
      case ModelDownloadFileStatus.waiting:
        return '等待中';
      case ModelDownloadFileStatus.completed:
        return '已完成';
      case ModelDownloadFileStatus.cancelled:
        return '已终止';
      case ModelDownloadFileStatus.failed:
        return '下载失败';
    }
  }

  Color _statusColor(BuildContext context) {
    switch (state.status) {
      case ModelDownloadFileStatus.completed:
        return Colors.green;
      case ModelDownloadFileStatus.cancelled:
        return Colors.orange;
      case ModelDownloadFileStatus.failed:
        return Colors.red;
      case ModelDownloadFileStatus.waiting:
        return Theme.of(context).colorScheme.onSurfaceVariant;
      case ModelDownloadFileStatus.downloading:
        return Theme.of(context).colorScheme.primary;
    }
  }
}
