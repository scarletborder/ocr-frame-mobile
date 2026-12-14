import 'dart:math' as math;
import 'dart:ui';

/// 文档四角几何：与 iOS `ScanFrameGeometry` 逐项对应。
///
/// 四角一律是**归一化坐标**（0…1，y 轴向下），顺序 tl / tr / br / bl。
/// 旋转角一律是**逆时针**角度（0/90/180/270 或任意角度）。
class ScanFrameGeometry {
  ScanFrameGeometry._();

  static const manualQuad = <Offset>[
    Offset(0.03, 0.03),
    Offset(0.97, 0.03),
    Offset(0.97, 0.97),
    Offset(0.03, 0.97),
  ];

  static bool isValid(List<Offset> points) {
    if (points.length != 4) return false;
    for (final point in points) {
      if (!point.dx.isFinite ||
          !point.dy.isFinite ||
          point.dx < 0 ||
          point.dx > 1 ||
          point.dy < 0 ||
          point.dy > 1) {
        return false;
      }
    }
    var area = 0.0;
    for (var index = 0; index < 4; index++) {
      final start = points[index];
      final end = points[(index + 1) % 4];
      final next = points[(index + 2) % 4];
      final cross =
          (end.dx - start.dx) * (next.dy - end.dy) - (end.dy - start.dy) * (next.dx - end.dx);
      if (cross <= 0.0001) return false;
      area += start.dx * end.dy - end.dx * start.dy;
    }
    return area >= 0.02;
  }

  /// 相机预览 `BoxFit.cover` 时图片在视口中的实际矩形。
  static Rect aspectFillRect(Size image, Size viewport) {
    if (image.width <= 0 || image.height <= 0) return Rect.zero;
    final scale = math.max(viewport.width / image.width, viewport.height / image.height);
    final width = image.width * scale;
    final height = image.height * scale;
    return Rect.fromLTWH(
      (viewport.width - width) / 2,
      (viewport.height - height) / 2,
      width,
      height,
    );
  }

  /// 逆时针角度的 cos / sin。正交角度取精确值，避免浮点残差撑大画布。
  static (double, double) cosSin(double degrees) {
    final normalized = degrees.remainder(360);
    if (normalized == 0) return (1, 0);
    if (normalized == 90) return (0, 1);
    if (normalized == 180 || normalized == -180) return (-1, 0);
    if (normalized == 270 || normalized == -90) return (0, -1);
    final radians = normalized * math.pi / 180;
    return (math.cos(radians), math.sin(radians));
  }

  static Size rotatedCanvasSize(Size size, double degrees) {
    if (size.width <= 0 || size.height <= 0) return size;
    final (cosv, sinv) = cosSin(degrees);
    return Size(
      (size.width * cosv).abs() + (size.height * sinv).abs(),
      (size.width * sinv).abs() + (size.height * cosv).abs(),
    );
  }

  static List<Offset> rotatedQuad(List<Offset> quad, double degrees, Size size) {
    if (quad.length != 4 || size.width <= 0 || size.height <= 0) return quad;
    final (cosv, sinv) = cosSin(degrees);
    final canvas = rotatedCanvasSize(size, degrees);
    if (canvas.width <= 0 || canvas.height <= 0) return quad;
    final halfW = size.width / 2;
    final halfH = size.height / 2;
    final centerX = canvas.width / 2;
    final centerY = canvas.height / 2;
    return quad.map((point) {
      final dx = point.dx * size.width - halfW;
      final dy = point.dy * size.height - halfH;
      // y 轴向下：逆时针旋转是 x' = x·cos + y·sin，y' = −x·sin + y·cos。
      final x = centerX + dx * cosv + dy * sinv;
      final y = centerY - dx * sinv + dy * cosv;
      return Offset((x / canvas.width).clamp(0.0, 1.0), (y / canvas.height).clamp(0.0, 1.0));
    }).toList(growable: false);
  }

  static List<Offset> inverseRotatedQuad(List<Offset> quad, double degrees, Size size) {
    if (quad.length != 4 || size.width <= 0 || size.height <= 0) return quad;
    final (cosv, sinv) = cosSin(degrees);
    final canvas = rotatedCanvasSize(size, degrees);
    if (canvas.width <= 0 || canvas.height <= 0) return quad;
    final halfW = size.width / 2;
    final halfH = size.height / 2;
    final centerX = canvas.width / 2;
    final centerY = canvas.height / 2;
    return quad.map((point) {
      final dx = point.dx * canvas.width - centerX;
      final dy = point.dy * canvas.height - centerY;
      // 旋转矩阵的逆是它的转置。
      final x = halfW + dx * cosv - dy * sinv;
      final y = halfH + dx * sinv + dy * cosv;
      return Offset((x / size.width).clamp(0.0, 1.0), (y / size.height).clamp(0.0, 1.0));
    }).toList(growable: false);
  }

  static double areaRatio(List<Offset> points) {
    if (points.length != 4) return 0;
    return math.min(_shoelace(points).abs() / 2, 1);
  }

  static double _shoelace(List<Offset> points) {
    if (points.length < 3) return 0;
    var sum = 0.0;
    for (var index = 0; index < points.length; index++) {
      final start = points[index];
      final end = points[(index + 1) % points.length];
      sum += start.dx * end.dy - end.dx * start.dy;
    }
    return sum;
  }

  static double intersectionOverUnion(List<Offset> lhs, List<Offset> rhs) {
    if (lhs.length != 4 || rhs.length != 4) return 0;
    final union = areaRatio(lhs) + areaRatio(rhs) - _intersectionArea(lhs, rhs);
    if (union <= 0.0001) return 0;
    return _intersectionArea(lhs, rhs) / union;
  }

  /// 实时预览帧的归一化四角 → 照片归一化坐标。
  ///
  /// 视频帧与照片画幅可能不同（16:9 vs 4:3），按宽高比推断纵向 / 横向裁切，
  /// 用居中假设还原；比例异常时返回 null（宁可不猜）。
  static List<Offset>? mapLiveQuad(List<Offset> quad, Size liveSize, Size photoSize) {
    if (quad.length != 4 || liveSize.width <= 0 || liveSize.height <= 0) return null;
    if (photoSize.width <= 0 || photoSize.height <= 0) return null;
    final liveRatio = liveSize.width / liveSize.height;
    final photoRatio = photoSize.width / photoSize.height;
    if (!liveRatio.isFinite || !photoRatio.isFinite || photoRatio <= 0) return null;
    if ((liveRatio > 1) != (photoRatio > 1)) return null;
    final ratio = liveRatio / photoRatio;
    if (ratio <= 0.4 || ratio >= 2.5) return null;

    var mapped = quad;
    if (ratio > 1.001) {
      final k = 1 / ratio;
      mapped = quad.map((p) => Offset(p.dx, (1 - k) / 2 + p.dy * k)).toList(growable: false);
    } else if (ratio < 0.999) {
      final k = ratio;
      mapped = quad.map((p) => Offset((1 - k) / 2 + p.dx * k, p.dy)).toList(growable: false);
    }
    mapped = mapped
        .map((p) => Offset(p.dx.clamp(0.0, 1.0), p.dy.clamp(0.0, 1.0)))
        .toList(growable: false);
    return isValid(mapped) ? mapped : null;
  }

  static double _intersectionArea(List<Offset> subject, List<Offset> clip) {
    var output = List<Offset>.of(subject);
    for (var index = 0; index < clip.length; index++) {
      final edgeStart = clip[index];
      final edgeEnd = clip[(index + 1) % clip.length];
      final input = output;
      output = <Offset>[];
      if (input.isEmpty) break;
      for (var vertexIndex = 0; vertexIndex < input.length; vertexIndex++) {
        final current = input[vertexIndex];
        final previous = input[(vertexIndex + input.length - 1) % input.length];
        final currentInside = _cross(edgeStart, edgeEnd, current) >= 0;
        final previousInside = _cross(edgeStart, edgeEnd, previous) >= 0;
        if (currentInside) {
          if (!previousInside) {
            final point = _intersection(previous, current, edgeStart, edgeEnd);
            if (point != null) output.add(point);
          }
          output.add(current);
        } else if (previousInside) {
          final point = _intersection(previous, current, edgeStart, edgeEnd);
          if (point != null) output.add(point);
        }
      }
    }
    if (output.length < 3) return 0;
    return math.min(_shoelace(output).abs() / 2, 1);
  }

  static double _cross(Offset a, Offset b, Offset point) =>
      (b.dx - a.dx) * (point.dy - a.dy) - (b.dy - a.dy) * (point.dx - a.dx);

  static Offset? _intersection(Offset p1, Offset p2, Offset p3, Offset p4) {
    final denominator = (p1.dx - p2.dx) * (p3.dy - p4.dy) - (p1.dy - p2.dy) * (p3.dx - p4.dx);
    if (denominator.abs() <= 0.000001) return null;
    final a = p1.dx * p2.dy - p1.dy * p2.dx;
    final b = p3.dx * p4.dy - p3.dy * p4.dx;
    return Offset(
      (a * (p3.dx - p4.dx) - (p1.dx - p2.dx) * b) / denominator,
      (a * (p3.dy - p4.dy) - (p1.dy - p2.dy) * b) / denominator,
    );
  }
}
