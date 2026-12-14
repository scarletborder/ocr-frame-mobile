import 'dart:convert';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import 'engine_service.dart';
import 'image_tools.dart';
import 'models.dart';

/// VL 线（Paddle VL / dots / nuqta / surya）执行面。
///
/// 三阶段编排（几何 → 版面 → 逐块 VLM → Markdown）全在 `impl/shard` 里；
/// Dart 侧只负责把 RGB 送进去、把同构 JSON 解成展示模型。
class RecognizePipeline {
  Future<PageOutput> recognize(
    img.Image image, {
    void Function(int done, int total)? progress,
  }) async {
    final rgb = ImageTools.toRgb(image);
    final result = await EngineService.instance.run(
      engine: 'recognize',
      rgb: rgb,
      width: image.width,
      height: image.height,
      scanMode: true,
      progress: progress,
    );
    return enginePageOutput(
      json: result.json,
      displayRgb: result.image,
      displayWidth: result.width,
      displayHeight: result.height,
      fallback: image,
    );
  }
}

/// 两条识别线共用的 JSON 解码（共享核心保证同构）。
Future<PageOutput> enginePageOutput({
  required String json,
  required Uint8List? displayRgb,
  required int displayWidth,
  required int displayHeight,
  required img.Image fallback,
  String originalPath = '',
}) async {
  final Map<String, dynamic> page;
  try {
    page = jsonDecode(json) as Map<String, dynamic>;
  } catch (error) {
    throw Exception('识别结果解析失败：$error');
  }

  final blocks = <RecognizedBlock>[];
  for (final value in (page['blocks'] as List?) ?? const []) {
    final map = Map<String, dynamic>.from(value as Map);
    final label = map['label'] as String? ?? 'text';
    final regionType = await EngineService.instance.regionType(label);
    blocks.add(RecognizedBlock.fromJson(map, regionType));
  }

  final display = displayRgb != null && displayWidth > 0 && displayHeight > 0
      ? ImageTools.fromRgb(displayRgb, displayWidth, displayHeight)
      : fallback;

  return PageOutput(
    imagePng: ImageTools.encodePng(display),
    originalPath: originalPath,
    markdown: page['markdown'] as String? ?? '',
    blocks: blocks,
    seconds: (page['seconds'] as num?)?.toDouble() ?? 0,
    geometryNote: ((page['geometry'] as Map?)?['note'] as String?) ?? '',
  );
}
