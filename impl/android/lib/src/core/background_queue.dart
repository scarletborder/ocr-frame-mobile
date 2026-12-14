import 'log_store.dart';

/// Android 版后台续跑占位。
///
/// iOS 用 `BGProcessingTask`；Android 若要等价能力应接 WorkManager
/// （前台服务 + `dataSync` 类型），但那需要额外的 manifest 权限与通知渠道。
/// 当前 demo 在 App 处于前台时跑队列，切后台后排队意图保留在磁盘上，
/// 下次打开 App 由 `ProjectLibrary.load()` 自动接回。
class BackgroundQueue {
  void register() {
    LogStore.instance.note('后台队列：Android 版使用前台队列，暂未接入 WorkManager');
  }

  void scheduleIfNeeded() {
    // 不申请后台机会：排队的页已经落盘，下次启动会恢复。
  }
}
