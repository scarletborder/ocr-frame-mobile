import 'package:flutter/material.dart';

import 'models.dart';

/// 把逐块译文贴回共享核心产出的 Markdown。
///
/// 只做「按顺序查找第 k 个块的文本并就地替换 / 追加」，不重新排版：
/// 核心怎么把块拼成 Markdown 是唯一真相，端上只负责换字。
class PageMarkdownComposer {
  PageMarkdownComposer._();

  static const _ignoredLabels = <String>{
    'number',
    'footnote',
    'header',
    'header_image',
    'footer',
    'footer_image',
    'aside_text',
  };

  static TextSpan compose({
    required String markdown,
    required List<RecognizedBlock> blocks,
    required PageTranslation? translation,
    required PageTextMode mode,
    TextStyle? style,
  }) {
    if (mode == PageTextMode.original || translation == null) {
      return TextSpan(text: markdown, style: style);
    }

    final children = <TextSpan>[];
    var cursor = 0;

    for (var index = 0; index < blocks.length; index++) {
      final block = blocks[index];
      final needle = _needle(block);
      if (needle == null) continue;
      final needleText = '${needle.$1}${needle.$2}';
      final position = markdown.indexOf(needleText, cursor);
      if (position < 0) continue;

      if (position > cursor) {
        children.add(TextSpan(text: markdown.substring(cursor, position)));
      }
      final end = position + needleText.length;
      final segment = translation.segmentAt(index);
      if (mode == PageTextMode.translated) {
        // 标题前缀（`# ` / `## `）必须保留，否则译完的标题会降级成普通段落。
        children.add(TextSpan(text: segment == null ? markdown.substring(position, end) : '${needle.$1}$segment'));
      } else {
        children.add(TextSpan(text: markdown.substring(position, end)));
        if (segment != null) {
          children.add(TextSpan(
            text: '\n\n$segment',
            style: const TextStyle(color: Colors.blue),
          ));
        }
      }
      cursor = end;
    }

    if (cursor < markdown.length) {
      children.add(TextSpan(text: markdown.substring(cursor)));
    }
    return TextSpan(style: style, children: children);
  }

  static (String, String)? _needle(RecognizedBlock block) {
    if (!block.recognized || _ignoredLabels.contains(block.label)) return null;
    final text = block.text.trim();
    if (text.isEmpty) return null;
    switch (block.label) {
      case 'doc_title':
        return ('# ', _singleLine(text));
      case 'paragraph_title':
        return ('## ', _singleLine(text));
      default:
        return ('', text);
    }
  }

  static String _singleLine(String text) => text.replaceAll('\n', ' ');
}
