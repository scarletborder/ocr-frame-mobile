import 'dart:typed_data';
import 'dart:ui';

/// 单个版面块。字段与共享核心 `vlcore_run*` 的 JSON 一一对应；
/// `regionType` 由 `vlcore_region_type` 给出，端上不再维护第二份标签表。
class RecognizedBlock {
  const RecognizedBlock({
    required this.label,
    required this.bbox,
    required this.order,
    required this.score,
    required this.text,
    required this.recognized,
    required this.error,
    required this.regionType,
  });

  final String label;
  final Rect bbox;
  final int order;
  final double score;
  final String text;
  final bool recognized;
  final String error;
  final String regionType;

  bool get isImageLike => regionType == 'image';

  bool get isTextLike => const {
        'text',
        'heading',
        'subheading',
        'caption',
        'footnote',
        'page_number',
        'header',
        'footer',
      }.contains(regionType);

  factory RecognizedBlock.fromJson(Map<String, dynamic> json, String regionType) {
    final bbox = (json['bbox'] as List?)?.cast<num>() ?? const <num>[];
    double at(int i) => i < bbox.length ? bbox[i].toDouble() : 0;
    final x1 = at(0), y1 = at(1), x2 = at(2), y2 = at(3);
    return RecognizedBlock(
      label: json['label'] as String? ?? 'text',
      bbox: Rect.fromLTWH(x1, y1, (x2 - x1).clamp(0, double.infinity), (y2 - y1).clamp(0, double.infinity)),
      order: (json['order'] as num?)?.toInt() ?? 0,
      score: (json['score'] as num?)?.toDouble() ?? 0,
      text: json['text'] as String? ?? '',
      recognized: json['recognized'] as bool? ?? false,
      error: json['error'] as String? ?? '',
      regionType: regionType,
    );
  }

  Map<String, dynamic> toJson() => {
        'label': label,
        'bbox': [bbox.left, bbox.top, bbox.right, bbox.bottom],
        'order': order,
        'score': score,
        'text': text,
        'recognized': recognized,
        'error': error,
        'regionType': regionType,
      };

  factory RecognizedBlock.fromStoredJson(Map<String, dynamic> json) {
    final bbox = (json['bbox'] as List?)?.cast<num>() ?? const <num>[];
    double at(int i) => i < bbox.length ? bbox[i].toDouble() : 0;
    final x1 = at(0), y1 = at(1), x2 = at(2), y2 = at(3);
    return RecognizedBlock(
      label: json['label'] as String? ?? 'text',
      bbox: Rect.fromLTWH(x1, y1, (x2 - x1).clamp(0, double.infinity), (y2 - y1).clamp(0, double.infinity)),
      order: (json['order'] as num?)?.toInt() ?? 0,
      score: (json['score'] as num?)?.toDouble() ?? 0,
      text: json['text'] as String? ?? '',
      recognized: json['recognized'] as bool? ?? false,
      error: json['error'] as String? ?? '',
      regionType: json['regionType'] as String? ?? 'text',
    );
  }
}

/// 一页的识别结果。展示底图是**几何归一化之后**的页面，与 blocks 的 bbox 同坐标系。
class PageOutput {
  const PageOutput({
    required this.imagePng,
    required this.originalPath,
    required this.markdown,
    required this.blocks,
    required this.seconds,
    required this.geometryNote,
  });

  /// PNG 字节（预览图），避免在 UI 里长期持有 RGBA 大缓冲。
  final Uint8List imagePng;
  final String originalPath;
  final String markdown;
  final List<RecognizedBlock> blocks;
  final double seconds;
  final String geometryNote;
}

/// `result.json` 的结构（识别产物，不含译文）。
class PageResult {
  const PageResult({
    required this.markdown,
    required this.blocks,
    required this.seconds,
    required this.geometryNote,
  });

  final String markdown;
  final List<RecognizedBlock> blocks;
  final double seconds;
  final String geometryNote;

  factory PageResult.fromJson(Map<String, dynamic> json) => PageResult(
        markdown: json['markdown'] as String? ?? '',
        blocks: ((json['blocks'] as List?) ?? const [])
            .cast<Map<String, dynamic>>()
            .map(RecognizedBlock.fromStoredJson)
            .toList(growable: false),
        seconds: (json['seconds'] as num?)?.toDouble() ?? 0,
        geometryNote: json['geometryNote'] as String? ?? '',
      );

  Map<String, dynamic> toJson() => {
        'markdown': markdown,
        'blocks': blocks.map((b) => b.toJson()).toList(growable: false),
        'seconds': seconds,
        'geometryNote': geometryNote,
      };
}

enum PageTextMode {
  original('原文'),
  translated('翻译'),
  bilingual('双语');

  const PageTextMode(this.title);
  final String title;
}

/// 单页译文：逐块与 `PageOutput.blocks` 对齐，空串表示该块不翻译。
class PageTranslation {
  const PageTranslation({
    required this.target,
    required this.targetName,
    required this.model,
    required this.segments,
    required this.seconds,
    required this.createdAt,
  });

  final String target;
  final String targetName;
  final String model;
  final List<String> segments;
  final double seconds;
  final DateTime createdAt;

  String? segmentAt(int index) {
    if (index < 0 || index >= segments.length) return null;
    final text = segments[index].trim();
    return text.isEmpty ? null : text;
  }

  bool get hasAnyText => segments.any((s) => s.trim().isNotEmpty);

  factory PageTranslation.fromJson(Map<String, dynamic> json) => PageTranslation(
        target: json['target'] as String? ?? '',
        targetName: json['targetName'] as String? ?? '',
        model: json['model'] as String? ?? '',
        segments: ((json['segments'] as List?) ?? const []).cast<String>(),
        seconds: (json['seconds'] as num?)?.toDouble() ?? 0,
        createdAt: DateTime.tryParse(json['createdAt'] as String? ?? '') ?? DateTime.now(),
      );

  Map<String, dynamic> toJson() => {
        'target': target,
        'targetName': targetName,
        'model': model,
        'segments': segments,
        'seconds': seconds,
        'createdAt': createdAt.toIso8601String(),
      };
}
