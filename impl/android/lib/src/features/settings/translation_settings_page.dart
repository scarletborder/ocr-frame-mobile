import 'package:flutter/material.dart';

import '../../core/model_store.dart';
import '../../core/translation_language.dart';
import '../../ui/common.dart';
import '../../ui/theme.dart';

class TranslationSettingsPage extends StatefulWidget {
  const TranslationSettingsPage({super.key, required this.store});
  final ModelStore store;

  @override
  State<TranslationSettingsPage> createState() => _TranslationSettingsPageState();
}

class _TranslationSettingsPageState extends State<TranslationSettingsPage> {
  String _query = '';

  bool _matches(TranslationLanguage language) {
    final query = _query.trim().toLowerCase();
    if (query.isEmpty) return true;
    return language.name.toLowerCase().contains(query) ||
        language.englishName.toLowerCase().contains(query) ||
        language.code.toLowerCase().contains(query);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('翻译设置')),
      body: AnimatedBuilder(
        animation: widget.store,
        builder: (context, _) {
          final tiers = <TranslationTier, List<TranslationLanguage>>{};
          for (final tier in TranslationTier.values) {
            final values = TranslationLanguage.inTier(tier).where(_matches).toList(growable: false);
            if (values.isNotEmpty) tiers[tier] = values;
          }
          return ListView(
            padding: const EdgeInsets.only(bottom: 24),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                child: TextField(
                  decoration: const InputDecoration(
                    labelText: '搜索语言（中文 / 英文）',
                    prefixIcon: Icon(Icons.search),
                  ),
                  onChanged: (value) => setState(() => _query = value),
                ),
              ),
              if (tiers.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(20),
                  child: Text('没有匹配的语言，试试其它中文或英文名称。'),
                ),
              for (final entry in tiers.entries) ...[
                SectionHeader(entry.key.title),
                Card(
                  margin: const EdgeInsets.symmetric(horizontal: 16),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    children: [
                      for (var index = 0; index < entry.value.length; index++) ...[
                        _row(entry.value[index]),
                        if (index != entry.value.length - 1)
                          const Divider(height: 0.5, indent: 16),
                      ],
                    ],
                  ),
                ),
              ],
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
                child: Text(
                  '当前：${widget.store.translationTargetLanguage.name}。切换语言后，回到项目详情重新开始翻译'
                  '即可覆盖旧译文；识别结果不受影响。',
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _row(TranslationLanguage language) {
    final selected = widget.store.translationTargetCode == language.code;
    return ListTile(
      title: Text(language.name),
      subtitle: Text(language.englishName),
      trailing: selected ? const Icon(Icons.check, color: kAccent) : null,
      onTap: () => widget.store.setTranslationTarget(language),
    );
  }
}
