import 'dart:ui';

/// 实时预览帧上的一次成功框图结果：归一化四角 + 该帧像素尺寸 + 检测时刻。
///
/// 拍照后会在照片上重新检测一次，但照片与视频帧画幅常常不同，
/// 同一个页面在两幅画上的检测结果可能一个成功一个失败；失败时用这份
/// 「用户眼前看到的框」兜底。
class ScanLiveFrame {
  const ScanLiveFrame({
    required this.quad,
    required this.size,
    required this.detectedAt,
  });

  final List<Offset> quad;
  final Size size;

  /// 单调时钟（秒），用来判断按下快门时这个框还新不新。
  final double detectedAt;
}
