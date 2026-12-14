import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/log_store.dart';

enum _LogFilter {
  all('全部', LogLevel.debug),
  warn('警告及以上', LogLevel.warn),
  error('仅错误', LogLevel.error);

  const _LogFilter(this.title, this.minLevel);
  final String title;
  final LogLevel minLevel;
}

class LogsPage extends StatefulWidget {
  const LogsPage({super.key});

  @override
  State<LogsPage> createState() => _LogsPageState();
}

class _LogsPageState extends State<LogsPage> {
  _LogFilter _filter = _LogFilter.all;
  bool _autoScroll = true;
  final ScrollController _controller = ScrollController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  List<LogEntry> _visible(List<LogEntry> entries) =>
      entries.where((entry) => entry.level.index >= _filter.minLevel.index).toList(growable: false);

  void _scrollToBottom() {
    if (!_autoScroll) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_controller.hasClients) return;
      _controller.jumpTo(_controller.position.maxScrollExtent);
    });
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<List<LogEntry>>(
      valueListenable: LogStore.instance.entries,
      builder: (context, entries, _) {
        final visible = _visible(entries);
        _scrollToBottom();
        return Scaffold(
          appBar: AppBar(
            title: const Text('运行日志'),
            actions: [
              IconButton(
                tooltip: _autoScroll ? '关闭自动滚动' : '开启自动滚动',
                onPressed: () => setState(() => _autoScroll = !_autoScroll),
                icon: Icon(_autoScroll ? Icons.arrow_circle_down : Icons.arrow_downward),
              ),
              PopupMenuButton<String>(
                onSelected: (value) async {
                  if (value == 'copy') {
                    final text = visible
                        .map((entry) => '${entry.displayTime} [${entry.levelLabel}] ${entry.message}')
                        .join('\n');
                    await Clipboard.setData(ClipboardData(text: text));
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text('已复制「${_filter.title}」${visible.length} 行')),
                      );
                    }
                  } else if (value == 'clear') {
                    LogStore.instance.clear();
                  }
                },
                itemBuilder: (context) => [
                  PopupMenuItem(
                    value: 'copy',
                    child: Text('复制当前（${visible.length} 行）'),
                  ),
                  const PopupMenuItem(value: 'clear', child: Text('清空日志')),
                ],
              ),
            ],
          ),
          body: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: SegmentedButton<_LogFilter>(
                        segments: [
                          for (final filter in _LogFilter.values)
                            ButtonSegment(value: filter, label: Text(filter.title)),
                        ],
                        selected: {_filter},
                        onSelectionChanged: (values) {
                          setState(() => _filter = values.first);
                          _scrollToBottom();
                        },
                      ),
                    ),
                    const SizedBox(width: 10),
                    Text('${visible.length}'),
                  ],
                ),
              ),
              const Divider(height: 0.5),
              Expanded(
                child: entries.isEmpty
                    ? const Center(child: Text('暂无日志'))
                    : visible.isEmpty
                        ? Center(child: Text('当前筛选下没有日志\n共 ${entries.length} 行，切到「全部」查看。'))
                        : ListView.builder(
                            controller: _controller,
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                            itemCount: visible.length,
                            itemBuilder: (context, index) => _row(visible[index]),
                          ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _row(LogEntry entry) {
    final color = switch (entry.level) {
      LogLevel.debug => Colors.grey,
      LogLevel.info => Colors.blue,
      LogLevel.warn => Colors.orange,
      LogLevel.error => Colors.red,
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(entry.displayTime, style: const TextStyle(fontSize: 11, color: Colors.grey)),
          const SizedBox(width: 6),
          Padding(
            padding: const EdgeInsets.only(top: 5),
            child: Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: SelectableText(
              entry.message,
              style: TextStyle(
                fontSize: 11,
                fontFamily: 'monospace',
                color: entry.level == LogLevel.error ? Colors.red : null,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
