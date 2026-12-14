import 'dart:math' as math;

import 'engine_service.dart';
import 'translation_language.dart';

class TranslationMetrics {
  const TranslationMetrics({
    required this.promptTokens,
    required this.promptSeconds,
    required this.generatedTokens,
    required this.seconds,
  });
  final int promptTokens;
  final double promptSeconds;
  final int generatedTokens;
  final double seconds;
}

/// 阶段三执行面：把阻塞的 FFI 调用交给常驻引擎 isolate，并带回计量。
class TranslationRunner {
  TranslationRunner({required this.model});

  final String model;

  Future<(String, TranslationMetrics)> translate(
    String segment,
    TranslationLanguage language,
  ) async {
    final text = segment.replaceAll('\u0000', '');
    final budget = maxTokensFor(text, language);
    final started = DateTime.now();
    final translated = await EngineService.instance.translate(
      text,
      language.englishName,
      budget,
    );
    final seconds = DateTime.now().difference(started).inMilliseconds / 1000.0;
    return (
      translated,
      TranslationMetrics(
        promptTokens: 0,
        promptSeconds: 0,
        generatedTokens: 0,
        seconds: seconds,
      ),
    );
  }

  /// 预算按「原文长度 × 目标语言系数」估算；宁宽勿紧。
  static int maxTokensFor(String segment, TranslationLanguage language) {
    final estimated = (segment.length * language.outputTokenFactor).round() + 64;
    return math.min(1536, math.max(128, estimated));
  }
}
