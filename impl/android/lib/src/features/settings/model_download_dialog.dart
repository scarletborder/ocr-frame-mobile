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

Color _availableColor(BuildContext context) => Theme.of(context).brightness == Brightness.dark
    ? Colors.green.shade300
    : Colors.green.shade700;

BoxDecoration _availabilityDecoration(
  BuildContext context,
  ModelDownloadAvailability availability,
) {
  final scheme = Theme.of(context).colorScheme;
  if (availability.isAvailable) {
    return BoxDecoration(
      color: Colors.green.withOpacity(0.15),
      borderRadius: BorderRadius.circular(10),
      border: Border.all(color: Colors.green.withOpacity(0.55)),
    );
  }
  return BoxDecoration(
    color: scheme.surfaceContainerHighest.withOpacity(0.45),
    borderRadius: BorderRadius.circular(10),
  );
}

Widget _availabilityIndicator(
  ModelDownloadAvailability availability,
  Color muted,
) {
  if (availability.isChecking) {
    return SizedBox(
      width: 14,
      height: 14,
      child: CircularProgressIndicator(strokeWidth: 2, color: muted),
    );
  }
  if (availability.isAvailable) {
    return const Icon(Icons.check_circle, size: 18, color: Colors.green);
  }
  return Icon(Icons.lock_outline, size: 18, color: muted);
}

/// 显示在对话框之上的轻量 toast（Overlay 层级，不会被 modal barrier 压暗）。
OverlayEntry? _activeModelDownloadToast;

void showModelDownloadToast(BuildContext context, String message) {
  final overlay = Overlay.of(context, rootOverlay: true);
  final previous = _activeModelDownloadToast;
  if (previous != null && previous.mounted) {
    previous.remove();
  }
  late OverlayEntry entry;
  var removed = false;
  void remove() {
    if (removed) return;
    removed = true;
    if (identical(_activeModelDownloadToast, entry)) {
      _activeModelDownloadToast = null;
    }
    if (entry.mounted) entry.remove();
  }

  entry = OverlayEntry(
    builder: (context) => Positioned(
      left: 24,
      right: 24,
      bottom: 48,
      child: IgnorePointer(
        child: Material(
          color: Colors.transparent,
          child: Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              decoration: BoxDecoration(
                color: Colors.black.withOpacity(0.84),
                borderRadius: BorderRadius.circular(18),
              ),
              child: Text(
                message,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white, fontSize: 13, height: 1.35),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  _activeModelDownloadToast = entry;
  overlay.insert(entry);
  Future<void>.delayed(const Duration(seconds: 3), remove);
}

/// 分支选择结果：把已探测到的下载源可用性一起带到下载源对话框，避免重复 HEAD 造成闪烁。
class ModelBranchSelectionResult {
  const ModelBranchSelectionResult({required this.branch, required this.availability});

  final ModelDownloadBranch branch;
  final Map<String, ModelDownloadAvailability> availability;
}

/// 「选择一个分支」居中对话框：左侧模型名（过长自动滚动），右侧来源图标。
/// 可下载的分支显示绿色；无权限 / 未登录 / 需审批的分支保持灰色，点击 toast 说明原因。
class ModelBranchSelectionDialog extends StatefulWidget {
  const ModelBranchSelectionDialog({
    super.key,
    required this.title,
    required this.branches,
  });

  final String title;
  final List<ModelDownloadBranch> branches;

  @override
  State<ModelBranchSelectionDialog> createState() => _ModelBranchSelectionDialogState();
}

class _ModelBranchSelectionDialogState extends State<ModelBranchSelectionDialog> {
  final Map<String, ModelDownloadAvailability> _availability = {};

  @override
  void initState() {
    super.initState();
    _probeAll();
  }

  Future<void> _probeAll() async {
    final futures = <Future<void>>[];
    for (final branch in widget.branches) {
      for (final source in branch.sources) {
        final key = modelDownloadAvailabilityKey(branch, source);
        futures.add(() async {
          final result = await checkModelDownloadAvailability(branch, source);
          if (!mounted) return;
          setState(() => _availability[key] = result);
        }());
      }
    }
    await Future.wait(futures);
  }

  ModelDownloadAvailability _stateFor(ModelDownloadBranch branch, ModelDownloadSource source) =>
      _availability[modelDownloadAvailabilityKey(branch, source)] ??
      ModelDownloadAvailability.checking;

  ModelDownloadAvailability _branchAvailability(ModelDownloadBranch branch) {
    var anyAvailable = false;
    var anyChecking = false;
    String? reason;
    for (final source in branch.sources) {
      final state = _stateFor(branch, source);
      if (state.isAvailable) {
        anyAvailable = true;
      } else if (state.isChecking) {
        anyChecking = true;
      } else {
        reason ??= state.reason;
      }
    }
    if (anyAvailable) return ModelDownloadAvailability.available;
    if (anyChecking) return ModelDownloadAvailability.checking;
    return ModelDownloadAvailability.unavailable(reason ?? '该分支当前不可下载。');
  }

  void _handleTap(ModelDownloadBranch branch) {
    final state = _branchAvailability(branch);
    if (state.isAvailable) {
      Navigator.of(context).pop(ModelBranchSelectionResult(
        branch: branch,
        availability: Map<String, ModelDownloadAvailability>.of(_availability),
      ));
    } else if (state.isChecking) {
      showModelDownloadToast(context, '正在检查下载权限，请稍候。');
    } else {
      showModelDownloadToast(context, state.reason ?? '该分支当前不可下载。');
    }
  }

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
              widget.title,
              style: TextStyle(fontSize: 12, color: muted),
            ),
            const SizedBox(height: 12),
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < widget.branches.length; i++) ...[
                      _BranchItem(
                        branch: widget.branches[i],
                        availability: _branchAvailability(widget.branches[i]),
                        onTap: () => _handleTap(widget.branches[i]),
                      ),
                      if (i != widget.branches.length - 1) const SizedBox(height: 8),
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
  const _BranchItem({
    required this.branch,
    required this.availability,
    required this.onTap,
  });

  final ModelDownloadBranch branch;
  final ModelDownloadAvailability availability;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final available = availability.isAvailable;
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: _availabilityDecoration(context, availability),
        child: Row(
          children: [
            Expanded(
              child: AutoScrollText(
                text: branch.name,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                  color: available ? _availableColor(context) : null,
                ),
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
            const SizedBox(width: 8),
            _availabilityIndicator(availability, muted),
          ],
        ),
      ),
    );
  }
}

/// 「选择下载源」居中对话框：可用源绿色，不可用源灰色，点击 toast 提示原因。
class ModelSourceSelectionDialog extends StatefulWidget {
  const ModelSourceSelectionDialog({
    super.key,
    required this.title,
    required this.branch,
    this.initialAvailability = const {},
  });

  final String title;
  final ModelDownloadBranch branch;
  final Map<String, ModelDownloadAvailability> initialAvailability;

  @override
  State<ModelSourceSelectionDialog> createState() => _ModelSourceSelectionDialogState();
}

class _ModelSourceSelectionDialogState extends State<ModelSourceSelectionDialog> {
  final Map<String, ModelDownloadAvailability> _availability = {};

  @override
  void initState() {
    super.initState();
    _availability.addAll(widget.initialAvailability);
    _probeMissing();
  }

  Future<void> _probeMissing() async {
    final futures = <Future<void>>[];
    for (final source in widget.branch.sources) {
      final key = modelDownloadAvailabilityKey(widget.branch, source);
      final known = _availability[key];
      if (known != null && !known.isChecking) continue;
      futures.add(() async {
        final result = await checkModelDownloadAvailability(widget.branch, source);
        if (!mounted) return;
        setState(() => _availability[key] = result);
      }());
    }
    await Future.wait(futures);
  }

  ModelDownloadAvailability _stateFor(ModelDownloadSource source) =>
      _availability[modelDownloadAvailabilityKey(widget.branch, source)] ??
      ModelDownloadAvailability.checking;

  void _handleTap(ModelDownloadSource source) {
    final state = _stateFor(source);
    if (state.isAvailable) {
      Navigator.of(context).pop(source);
    } else if (state.isChecking) {
      showModelDownloadToast(context, '正在检查下载权限，请稍候。');
    } else {
      showModelDownloadToast(context, state.reason ?? '该下载源当前不可用。');
    }
  }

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
              widget.title,
              style: TextStyle(fontSize: 12, color: muted),
            ),
            const SizedBox(height: 12),
            for (var i = 0; i < widget.branch.sources.length; i++) ...[
              Builder(
                builder: (context) {
                  final source = widget.branch.sources[i];
                  final state = _stateFor(source);
                  final available = state.isAvailable;
                  return InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () => _handleTap(source),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      decoration: _availabilityDecoration(context, state),
                      child: Row(
                        children: [
                          _sourceIcon(source),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              source.title,
                              style: TextStyle(
                                fontSize: 14,
                                color: available ? _availableColor(context) : null,
                              ),
                            ),
                          ),
                          Text(
                            state.isChecking
                                ? '检查中'
                                : available
                                    ? '可下载'
                                    : '不可用',
                            style: TextStyle(
                              fontSize: 12,
                              color: available ? _availableColor(context) : muted,
                            ),
                          ),
                          const SizedBox(width: 8),
                          _availabilityIndicator(state, muted),
                        ],
                      ),
                    ),
                  );
                },
              ),
              if (i != widget.branch.sources.length - 1) const SizedBox(height: 8),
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

String _phaseLabel(ModelDownloadPhase phase) {
  switch (phase) {
    case ModelDownloadPhase.idle:
      return '等待中';
    case ModelDownloadPhase.preparing:
      return '准备中';
    case ModelDownloadPhase.downloading:
      return '下载中';
    case ModelDownloadPhase.paused:
      return '已暂停';
    case ModelDownloadPhase.installing:
      return '安装中';
    case ModelDownloadPhase.completed:
      return '已完成';
    case ModelDownloadPhase.failed:
      return '下载失败';
    case ModelDownloadPhase.cancelled:
      return '已终止';
  }
}

Color _phaseColor(BuildContext context, ModelDownloadPhase phase) {
  switch (phase) {
    case ModelDownloadPhase.completed:
      return Colors.green;
    case ModelDownloadPhase.failed:
      return Colors.red;
    case ModelDownloadPhase.paused:
    case ModelDownloadPhase.cancelled:
      return Colors.orange;
    case ModelDownloadPhase.downloading:
    case ModelDownloadPhase.installing:
    case ModelDownloadPhase.preparing:
      return Theme.of(context).colorScheme.primary;
    case ModelDownloadPhase.idle:
      return Theme.of(context).colorScheme.onSurfaceVariant;
  }
}

/// 下载管理页面：每个任务独立暂停 / 恢复 / 终止；右上角清空列表与下载缓存。
class ModelDownloadManagerPage extends StatelessWidget {
  const ModelDownloadManagerPage({super.key, required this.center});

  final ModelDownloadCenter center;

  Future<void> _confirmTerminate(BuildContext context, ModelDownloadJob job) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('终止下载'),
        content: Text('确定终止「${job.title}」的下载吗？已下载的临时文件会被删除。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('终止'),
          ),
        ],
      ),
    );
    if (confirmed == true) center.terminate(job);
  }

  Future<void> _confirmClear(BuildContext context) async {
    if (center.hasInstallingJob) {
      showModelDownloadToast(context, '正在安装模型，请稍候再清空列表。');
      return;
    }
    final hasUnfinished = center.jobs.any((job) => job.canPause || job.canResume);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('清空下载列表'),
        content: Text(
          hasUnfinished
              ? '将终止所有未完成的下载，清空列表并删除下载缓存。已安装到模型文件的模型不会被删除。'
              : '将清空下载列表并删除下载缓存。已安装到模型文件的模型不会被删除。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (confirmed == true) await center.clearAll();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: center,
      builder: (context, _) {
        final jobs = center.jobs;
        return Scaffold(
          appBar: AppBar(
            title: const Text('下载管理'),
            actions: [
              IconButton(
                tooltip: '清空下载列表',
                onPressed: jobs.isEmpty ? null : () => _confirmClear(context),
                icon: const Icon(Icons.delete_sweep_outlined),
              ),
            ],
          ),
          body: jobs.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.download_outlined,
                          size: 40,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                        const SizedBox(height: 10),
                        const Text(
                          '暂无下载任务',
                          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '在模型文件页选择模型下载后，进度会显示在这里。',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 12,
                            color: Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
                  itemCount: jobs.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 12),
                  itemBuilder: (context, index) => _DownloadJobCard(
                    center: center,
                    job: jobs[index],
                    onTerminate: () => _confirmTerminate(context, jobs[index]),
                  ),
                ),
        );
      },
    );
  }
}

class _DownloadJobCard extends StatelessWidget {
  const _DownloadJobCard({
    required this.center,
    required this.job,
    required this.onTerminate,
  });

  final ModelDownloadCenter center;
  final ModelDownloadJob job;
  final VoidCallback onTerminate;

  @override
  Widget build(BuildContext context) {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final files = job.files;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: kCardBackground,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      job.title,
                      style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${job.branchName} · ${job.sourceTitle}',
                      style: TextStyle(fontSize: 12, color: muted),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Text(
                _phaseLabel(job.phase),
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: _phaseColor(context, job.phase),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          for (var i = 0; i < files.length; i++) ...[
            _FileProgressCard(state: files[i]),
            if (i != files.length - 1) const SizedBox(height: 8),
          ],
          if (job.isInstalling) ...[
            const SizedBox(height: 10),
            const Row(
              children: [
                SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                SizedBox(width: 8),
                Text('正在安装模型并设为该槽位选中模型...', style: TextStyle(fontSize: 12)),
              ],
            ),
          ],
          if (job.phase == ModelDownloadPhase.completed) ...[
            const SizedBox(height: 8),
            const Text(
              '已完成，已设为该槽位选中模型。',
              style: TextStyle(fontSize: 12, color: Colors.green),
            ),
          ],
          if (job.errorMessage != null) ...[
            const SizedBox(height: 8),
            Text(
              job.errorMessage!,
              style: const TextStyle(fontSize: 12, color: Colors.red),
            ),
          ],
          if (job.canPause || job.canResume) ...[
            const SizedBox(height: 12),
            Row(
              children: [
                if (job.canPause)
                  OutlinedButton.icon(
                    onPressed: () => center.pause(job),
                    icon: const Icon(Icons.pause, size: 18),
                    label: const Text('暂停'),
                  ),
                if (job.canResume) ...[
                  FilledButton.icon(
                    onPressed: () => center.resume(job),
                    icon: const Icon(Icons.play_arrow, size: 18),
                    label: const Text('恢复'),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton.icon(
                    onPressed: onTerminate,
                    icon: const Icon(Icons.stop_circle_outlined, size: 18, color: Colors.red),
                    label: const Text('终止', style: TextStyle(color: Colors.red)),
                  ),
                ],
              ],
            ),
          ],
        ],
      ),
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
            style: TextStyle(
              fontSize: 11,
              color: state.status == ModelDownloadFileStatus.failed ? Colors.red : muted,
            ),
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
      case ModelDownloadFileStatus.paused:
      case ModelDownloadFileStatus.downloading:
        return '${(state.progress * 100).round()}%';
    }
  }

  String _detailText() {
    switch (state.status) {
      case ModelDownloadFileStatus.downloading:
        return '速度 ${ModelDownloadFormat.speed(state.speed)} · 剩余时间 ${ModelDownloadFormat.eta(state.eta)}';
      case ModelDownloadFileStatus.paused:
        return '已暂停';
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
      case ModelDownloadFileStatus.paused:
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
