import 'package:flutter/material.dart';

import '../../core/model_download.dart';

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
