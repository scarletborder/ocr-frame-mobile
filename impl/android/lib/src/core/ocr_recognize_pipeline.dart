import 'package:image/image.dart' as img;

import 'engine_service.dart';
import 'image_tools.dart';
import 'models.dart';
import 'recognize_pipeline.dart';

/// 传统 OCR 线（PP-StructureV3）执行面：逐页调用 `vlcore_ocr_run`。
class OCRRecognizePipeline {
  Future<PageOutput> recognize(
    img.Image image, {
    void Function(int done, int total)? progress,
  }) async {
    final result = await EngineService.instance.runOcr(
      rgb: ImageTools.toRgb(image),
      width: image.width,
      height: image.height,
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
