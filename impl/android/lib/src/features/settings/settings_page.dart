import 'package:flutter/material.dart';

import '../../core/log_store.dart';
import '../../core/model_store.dart';
import '../../ui/common.dart';
import '../../ui/theme.dart';
import 'external_accounts_section.dart';
import 'logs_page.dart';
import 'model_files_page.dart';
import 'preset_settings_page.dart';
import 'quick_control_page.dart';
import 'translation_settings_page.dart';

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key, required this.store});
  final ModelStore store;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: AnimatedBuilder(
        animation: Listenable.merge([store, LogStore.instance.entries]),
        builder: (context, _) {
          final missing = store.hasMissingRequiredModels;
          return ListView(
            padding: const EdgeInsets.only(bottom: 24),
            children: [
              const SectionHeader('预设与模型'),
              Card(
                margin: const EdgeInsets.symmetric(horizontal: 16),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                clipBehavior: Clip.antiAlias,
                child: Column(
                  children: [
                    ListTile(
                      leading: const Icon(Icons.tune, color: kAccent),
                      title: const Text('模型预设'),
                      subtitle: const Text('识别方案（VL / OCR）、预设参数、预设流程'),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (missing)
                            const Icon(Icons.warning_amber_rounded, color: Colors.red, size: 18),
                          const Icon(Icons.chevron_right),
                        ],
                      ),
                      onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
                        builder: (context) => PresetSettingsPage(store: store),
                      )),
                    ),
                    const Divider(height: 0.5, indent: 16),
                    ListTile(
                      leading: const Icon(Icons.inventory_2_outlined, color: kAccent),
                      title: const Text('模型文件'),
                      subtitle: const Text('边缘检测 / 去摩尔纹 / 方向 / 展平 / 增强 / 版面 / OCR / 翻译'),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (missing)
                            const Icon(Icons.warning_amber_rounded, color: Colors.red, size: 18),
                          const Icon(Icons.chevron_right),
                        ],
                      ),
                      onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
                        builder: (context) => ModelFilesPage(store: store),
                      )),
                    ),
                  ],
                ),
              ),
              const SectionHeader('翻译设置'),
              Card(
                margin: const EdgeInsets.symmetric(horizontal: 16),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                clipBehavior: Clip.antiAlias,
                child: ListTile(
                  leading: const Icon(Icons.translate, color: kAccent),
                  title: const Text('翻译目标语言'),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        store.translationTargetLanguage.name,
                        style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant),
                      ),
                      const Icon(Icons.chevron_right),
                    ],
                  ),
                  onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
                    builder: (context) => TranslationSettingsPage(store: store),
                  )),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 6, 20, 4),
                child: Text(
                  '翻译模型在「模型文件 → 翻译」里选择。识别与翻译不会同时占用内存：'
                  '开始翻译会卸载识别模型，反之亦然。',
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              const SectionHeader('快速控制'),
              Card(
                margin: const EdgeInsets.symmetric(horizontal: 16),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                clipBehavior: Clip.antiAlias,
                child: ListTile(
                  leading: const Icon(Icons.bolt_outlined, color: kAccent),
                  title: const Text('快速控制'),
                  subtitle: const Text('安装 clip（快捷设置磁贴）、悬浮球、连续翻译与权限'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
                    builder: (context) => QuickControlPage(store: store),
                  )),
                ),
              ),
              const ExternalAccountsSection(),
              const SectionHeader('日志审计'),
              Card(
                margin: const EdgeInsets.symmetric(horizontal: 16),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                clipBehavior: Clip.antiAlias,
                child: ListTile(
                  leading: const Icon(Icons.manage_search, color: kAccent),
                  title: const Text('运行日志'),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '${LogStore.instance.entries.value.length} 行',
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const Icon(Icons.chevron_right),
                    ],
                  ),
                  onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
                    builder: (context) => const LogsPage(),
                  )),
                ),
              ),
              const SectionHeader('关于'),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Text(
                  '模型文件放在 App 文档目录的 Models/ 下；带外部权重的 ONNX'
                  '（*.onnx + *.onnx.data）需两个文件同时存在。',
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: () => store.rescanLooseModels(),
                  child: const Text('重新扫描 Documents 目录'),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
