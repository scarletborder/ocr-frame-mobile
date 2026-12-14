import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;

class ImageTools {
  /// 解码 + EXIF 方向归一化。Android 相机 / 相册返回的 JPEG 常带 Orientation。
  static img.Image? decode(Uint8List bytes) {
    final decoded = img.decodeImage(bytes);
    if (decoded == null) return null;
    return img.bakeOrientation(decoded);
  }

  static Uint8List encodePng(img.Image image) => Uint8List.fromList(img.encodePng(image));
  static Uint8List encodeJpg(img.Image image, {int quality = 88}) =>
      Uint8List.fromList(img.encodeJpg(image, quality: quality));

  /// `img.Image` → 紧排 RGB（width*height*3），与共享核心的 C 门面约定一致。
  static Uint8List toRgb(img.Image image) {
    final out = Uint8List(image.width * image.height * 3);
    var i = 0;
    for (var y = 0; y < image.height; y++) {
      for (var x = 0; x < image.width; x++) {
        final pixel = image.getPixel(x, y);
        out[i++] = pixel.r.toInt();
        out[i++] = pixel.g.toInt();
        out[i++] = pixel.b.toInt();
      }
    }
    return out;
  }

  static img.Image fromRgb(Uint8List rgb, int width, int height) {
    final image = img.Image(width: width, height: height);
    var i = 0;
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        image.setPixelRgb(x, y, rgb[i], rgb[i + 1], rgb[i + 2]);
        i += 3;
      }
    }
    return image;
  }

  static img.Image thumbnail(img.Image source, {int maxDimension = 1400}) {
    final longest = math.max(source.width, source.height);
    if (longest <= maxDimension) return source;
    final scale = maxDimension / longest;
    return img.copyResize(
      source,
      width: (source.width * scale).round().clamp(1, maxDimension),
      height: (source.height * scale).round().clamp(1, maxDimension),
      interpolation: img.Interpolation.average,
    );
  }

  /// 按最长边限制缩放；用于框图前把 4K 帧压到 960/640。
  static img.Image resizeLongest(img.Image source, int limit) {
    final longest = math.max(source.width, source.height);
    if (longest <= limit) return source;
    final scale = limit / longest;
    return img.copyResize(
      source,
      width: (source.width * scale).round().clamp(1, limit),
      height: (source.height * scale).round().clamp(1, limit),
      interpolation: img.Interpolation.average,
    );
  }

  /// 绕中心逆时针旋转 `degrees`（任意角度），画布放大到容纳整张图，界外填白。
  static img.Image rotateCcw(img.Image source, double degrees) {
    final normalized = ((degrees % 360) + 360) % 360;
    if (normalized.abs() < 0.0001) return source;
    final radians = -normalized * math.pi / 180.0;
    final cos = math.cos(radians).abs();
    final sin = math.sin(radians).abs();
    final width = source.width.toDouble();
    final height = source.height.toDouble();
    final canvasW = (width * cos + height * sin).ceil();
    final canvasH = (width * sin + height * cos).ceil();
    final output = img.Image(width: canvasW, height: canvasH);
    img.fill(output, color: img.ColorRgb8(255, 255, 255));
    final cx = width / 2;
    final cy = height / 2;
    final ox = canvasW / 2;
    final oy = canvasH / 2;
    final cosv = math.cos(radians);
    final sinv = math.sin(radians);
    for (var y = 0; y < canvasH; y++) {
      for (var x = 0; x < canvasW; x++) {
        final dx = x - ox;
        final dy = y - oy;
        // 逆变换：目标坐标 → 源坐标。
        final sx = cosv * dx - sinv * dy + cx;
        final sy = sinv * dx + cosv * dy + cy;
        if (sx < 0 || sy < 0 || sx >= width || sy >= height) continue;
        final pixel = source.getPixel(sx.floor(), sy.floor());
        output.setPixelRgb(x, y, pixel.r, pixel.g, pixel.b);
      }
    }
    return output;
  }

  /// 四角透视裁剪。quad 顺序 tl/tr/br/bl，值为源图像素坐标。
  ///
  /// 用双线性映射（而不是完整单应矩阵）：端侧只做「把纸面拉正」，
  /// 文档四角近似矩形时两者差异小于 1 个像素，但双线性不需要解 8×8 方程。
  static img.Image perspectiveCrop(img.Image source, List<math.Point<double>> quad) {
    if (quad.length != 4) return source;
    final tl = quad[0], tr = quad[1], br = quad[2], bl = quad[3];
    final width = math.max(_distance(tl, tr), _distance(bl, br)).round().clamp(1, 8192);
    final height = math.max(_distance(tl, bl), _distance(tr, br)).round().clamp(1, 8192);
    final output = img.Image(width: width, height: height);
    for (var y = 0; y < height; y++) {
      final v = height <= 1 ? 0.0 : y / (height - 1);
      for (var x = 0; x < width; x++) {
        final u = width <= 1 ? 0.0 : x / (width - 1);
        final sx = (1 - u) * (1 - v) * tl.x + u * (1 - v) * tr.x + u * v * br.x + (1 - u) * v * bl.x;
        final sy = (1 - u) * (1 - v) * tl.y + u * (1 - v) * tr.y + u * v * br.y + (1 - u) * v * bl.y;
        final ix = sx.clamp(0, source.width - 1.0);
        final iy = sy.clamp(0, source.height - 1.0);
        final pixel = source.getPixel(ix.floor(), iy.floor());
        output.setPixelRgb(x, y, pixel.r, pixel.g, pixel.b);
      }
    }
    return output;
  }

  static double _distance(math.Point<double> a, math.Point<double> b) {
    final dx = a.x - b.x;
    final dy = a.y - b.y;
    return math.sqrt(dx * dx + dy * dy);
  }

  /// 纯 Dart 增强（替代 iOS 的 Metal / CoreImage 算子）。
  ///
  /// DocRes 的 Plus 版本在模型可用时由原生引擎处理；不可用时回落到这里，
  /// 与 iOS 的「基础增强」回退口径一致。
  static img.Image enhance(img.Image source, String preset) {
    switch (preset) {
      case 'classical':
        return _sharpen(img.adjustColor(source, brightness: 1.04, contrast: 1.05), 0.35);
      case 'modern':
      case 'modernPlus':
        return img.adjustColor(source, brightness: 1.06, contrast: 1.15, saturation: 1.05);
      case 'crispBW':
        return img.adjustColor(img.grayscale(source), brightness: 1.02, contrast: 1.45);
      case 'deepRescue':
      case 'deepRescuePlus':
        return img.adjustColor(_sharpen(source, 0.8), brightness: 1.02, contrast: 1.25);
      case 'archival':
        return img.adjustColor(source, brightness: 1.02);
      default:
        return source;
    }
  }

  static img.Image _sharpen(img.Image source, double amount) {
    final k = amount;
    final filter = <num>[
      0, -k, 0,
      -k, 1 + 4 * k, -k,
      0, -k, 0,
    ];
    return img.convolution(source, filter: filter);
  }
}
