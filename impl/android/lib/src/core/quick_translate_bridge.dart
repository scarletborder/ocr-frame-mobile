import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'log_store.dart';
import 'model_store.dart';

class QuickControlPermissions {
  const QuickControlPermissions({
    required this.overlay,
    required this.notifications,
    required this.accessibility,
    required this.accessibilitySupported,
    required this.tileSupported,
    required this.bubbleRunning,
    required this.overlayVisible,
    required this.captureActive,
  });

  final bool overlay;
  final bool notifications;
  final bool accessibility;
  final bool accessibilitySupported;
  final bool tileSupported;
  final bool bubbleRunning;
  final bool overlayVisible;
  final bool captureActive;

  static const none = QuickControlPermissions(
    overlay: false,
    notifications: false,
    accessibility: false,
    accessibilitySupported: false,
    tileSupported: false,
    bubbleRunning: false,
    overlayVisible: false,
    captureActive: false,
  );

  factory QuickControlPermissions.fromMap(Map<Object?, Object?> map) {
    bool flag(String key) => map[key] == true;
    return QuickControlPermissions(
      overlay: flag('overlay'),
      notifications: flag('notifications'),
      accessibility: flag('accessibility'),
      accessibilitySupported: flag('accessibilitySupported'),
      tileSupported: flag('tileSupported'),
      bubbleRunning: flag('bubbleRunning'),
      overlayVisible: flag('overlayVisible'),
      captureActive: flag('captureActive'),
    );
  }
}

class QuickTranslateOptions {
  const QuickTranslateOptions({
    required this.continuousEnabled,
    required this.autoHideOnScroll,
    required this.touchThrough,
    required this.useAccessibility,
    required this.volumeKeyEnabled,
  });

  final bool continuousEnabled;
  final bool autoHideOnScroll;
  final bool touchThrough;
  final bool useAccessibility;
  final bool volumeKeyEnabled;

  static const defaults = QuickTranslateOptions(
    continuousEnabled: false,
    autoHideOnScroll: true,
    touchThrough: false,
    useAccessibility: false,
    volumeKeyEnabled: false,
  );
}

/// Android 原生「一键屏幕翻译」桥接（MethodChannel / EventChannel）。
///
/// 原生侧负责悬浮球、MediaProjection / 无障碍截屏、透明覆盖层绘制；
/// Dart 侧负责读取截图、复用现有识别 / 翻译管线并把译文项回传原生。
/// 非 Android 平台（Flutter iOS 外壳）全部降级为空操作。
class QuickTranslateBridge {
  static const MethodChannel _channel = MethodChannel('ai.ocrframe.vlocr/quick_translate');
  static const EventChannel _eventChannel =
      EventChannel('ai.ocrframe.vlocr/quick_translate_events');

  static final StreamController<Map<String, dynamic>> _events =
      StreamController<Map<String, dynamic>>.broadcast();
  static StreamSubscription<Object?>? _eventSubscription;

  static const _kContinuous = 'quick_control.continuous_enabled';
  static const _kAutoHide = 'quick_control.auto_hide_on_scroll';
  static const _kTouchThrough = 'quick_control.touch_through';
  static const _kUseAccessibility = 'quick_control.use_accessibility';
  static const _kVolumeKey = 'quick_control.volume_key_enabled';

  static Stream<Map<String, dynamic>> get events {
    _ensureListening();
    return _events.stream;
  }

  static void _ensureListening() {
    if (!Platform.isAndroid || _eventSubscription != null) return;
    _eventSubscription = _eventChannel.receiveBroadcastStream().listen(
      (raw) {
        if (raw is Map) {
          _events.add(Map<String, dynamic>.from(raw));
        }
      },
      onError: (Object error) {
        LogStore.instance.note('屏幕翻译：原生事件通道异常 $error', level: LogLevel.warn);
      },
    );
  }

  static Future<QuickTranslateOptions> loadOptions() async {
    final prefs = await SharedPreferences.getInstance();
    return QuickTranslateOptions(
      continuousEnabled: prefs.getBool(_kContinuous) ?? false,
      autoHideOnScroll: prefs.getBool(_kAutoHide) ?? true,
      touchThrough: prefs.getBool(_kTouchThrough) ?? false,
      useAccessibility: prefs.getBool(_kUseAccessibility) ?? false,
      volumeKeyEnabled: prefs.getBool(_kVolumeKey) ?? false,
    );
  }

  static Future<void> saveOptions(QuickTranslateOptions options) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kContinuous, options.continuousEnabled);
    await prefs.setBool(_kAutoHide, options.autoHideOnScroll);
    await prefs.setBool(_kTouchThrough, options.touchThrough);
    await prefs.setBool(_kUseAccessibility, options.useAccessibility);
    await prefs.setBool(_kVolumeKey, options.volumeKeyEnabled);
  }

  static Future<void> saveContinuous(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kContinuous, value);
  }

  /// 把 Dart 侧目标语言与开关同步给原生（悬浮球菜单 / 磁贴 / 覆盖层读取同一份配置）。
  static Future<void> syncConfig(ModelStore store) async {
    if (!Platform.isAndroid) return;
    _ensureListening();
    final options = await loadOptions();
    final target = store.translationTargetLanguage;
    try {
      await _channel.invokeMethod<void>('syncConfig', <String, Object?>{
        'targetLanguageCode': target.code,
        'targetLanguageName': target.name,
        'targetLanguageEnglishName': target.englishName,
        'continuousEnabled': options.continuousEnabled,
        'autoHideOnScroll': options.autoHideOnScroll,
        'touchThrough': options.touchThrough,
        'useAccessibility': options.useAccessibility,
        'volumeKeyEnabled': options.volumeKeyEnabled,
      });
    } catch (error) {
      LogStore.instance.note('屏幕翻译：同步配置失败 $error', level: LogLevel.warn);
    }
  }

  static Future<QuickControlPermissions> permissionStatus() async {
    if (!Platform.isAndroid) return QuickControlPermissions.none;
    _ensureListening();
    try {
      final raw = await _channel.invokeMethod<Object?>('getPermissionStatus');
      if (raw is Map) return QuickControlPermissions.fromMap(raw);
    } catch (error) {
      LogStore.instance.note('屏幕翻译：读取权限状态失败 $error', level: LogLevel.warn);
    }
    return QuickControlPermissions.none;
  }

  static Future<bool> _invokeBool(String method, [Map<String, Object?>? args]) async {
    if (!Platform.isAndroid) return false;
    _ensureListening();
    try {
      final value = await _channel.invokeMethod<Object?>(method, args);
      return value == true;
    } catch (error) {
      LogStore.instance.note('屏幕翻译：$method 失败 $error', level: LogLevel.warn);
      return false;
    }
  }

  static Future<bool> openOverlaySettings() => _invokeBool('openOverlaySettings');
  static Future<bool> openAppSettings() => _invokeBool('openAppSettings');
  static Future<bool> requestNotificationPermission() =>
      _invokeBool('requestNotificationPermission');
  static Future<bool> addQuickSettingsTile() => _invokeBool('addQuickSettingsTile');
  static Future<bool> startBubble() => _invokeBool('startBubble');
  static Future<bool> stopBubble() => _invokeBool('stopBubble');
  static Future<bool> triggerCapture() => _invokeBool('triggerCapture');
  static Future<bool> dismissOverlay() => _invokeBool('dismissOverlay');
  static Future<bool> openAccessibilitySettings() => _invokeBool('openAccessibilitySettings');
  static Future<bool> isAccessibilityEnabled() => _invokeBool('isAccessibilityEnabled');

  static Future<void> updateProgress(String text) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('updateProgress', {'text': text});
    } catch (_) {
      // 覆盖层服务未运行或已退出时忽略。
    }
  }

  static Future<void> showOverlay(
    String requestId,
    List<Map<String, Object?>> items,
  ) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('showOverlay', {
        'requestId': requestId,
        'items': items,
      });
    } catch (error) {
      LogStore.instance.note('屏幕翻译：显示覆盖层失败 $error', level: LogLevel.warn);
    }
  }

  static Future<void> showOverlayError(String message) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('showOverlayError', {'message': message});
    } catch (_) {
      // ignore
    }
  }

  static Future<void> setOverlayVisible(bool visible) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('setOverlayVisible', {'visible': visible});
    } catch (_) {
      // ignore
    }
  }
}
