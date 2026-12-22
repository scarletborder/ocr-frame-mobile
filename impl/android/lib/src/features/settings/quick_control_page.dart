import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import '../../core/model_store.dart';
import '../../core/quick_translate_bridge.dart';
import '../../ui/common.dart';
import '../../ui/theme.dart';

/// 「设置 → 快速控制」：一键屏幕翻译的入口安装、权限引导与 P1 增强开关。
///
/// 系统权限（悬浮窗 / 通知 / 无障碍）无法由 App 直接授予：页面只负责说明并跳转系统设置；
/// 返回 App 时自动刷新权限状态。
class QuickControlPage extends StatefulWidget {
  const QuickControlPage({super.key, required this.store});

  final ModelStore store;

  @override
  State<QuickControlPage> createState() => _QuickControlPageState();
}

class _QuickControlPageState extends State<QuickControlPage> with WidgetsBindingObserver {
  QuickTranslateOptions _options = QuickTranslateOptions.defaults;
  QuickControlPermissions _perms = QuickControlPermissions.none;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.store.addListener(_onStoreChanged);
    unawaited(_reload());
  }

  @override
  void dispose() {
    widget.store.removeListener(_onStoreChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_reload());
    }
  }

  void _onStoreChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _reload() async {
    final options = await QuickTranslateBridge.loadOptions();
    final perms = await QuickTranslateBridge.permissionStatus();
    if (!mounted) return;
    setState(() {
      _options = options;
      _perms = perms;
    });
    await QuickTranslateBridge.syncConfig(widget.store);
  }

  QuickTranslateOptions _copy({
    bool? continuousEnabled,
    bool? autoHideOnScroll,
    bool? touchThrough,
    bool? useAccessibility,
    bool? volumeKeyEnabled,
  }) {
    return QuickTranslateOptions(
      continuousEnabled: continuousEnabled ?? _options.continuousEnabled,
      autoHideOnScroll: autoHideOnScroll ?? _options.autoHideOnScroll,
      touchThrough: touchThrough ?? _options.touchThrough,
      useAccessibility: useAccessibility ?? _options.useAccessibility,
      volumeKeyEnabled: volumeKeyEnabled ?? _options.volumeKeyEnabled,
    );
  }

  Future<void> _saveOptions(QuickTranslateOptions next) async {
    setState(() => _options = next);
    await QuickTranslateBridge.saveOptions(next);
    await QuickTranslateBridge.syncConfig(widget.store);
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _showInfoDialog(String title, String message) async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  Future<void> _showJumpDialog({
    required String title,
    required String message,
    required String actionLabel,
    required Future<void> Function() onAction,
  }) async {
    if (!mounted) return;
    final go = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(actionLabel),
          ),
        ],
      ),
    );
    if (go == true) {
      await onAction();
    }
  }

  // ------------------------------------------------------------------
  // 入口：磁贴 / 悬浮球 / 立即翻译
  // ------------------------------------------------------------------

  Future<void> _installTile() async {
    if (!_perms.tileSupported) {
      await _showJumpDialog(
        title: '手动添加快捷设置磁贴',
        message: '当前系统版本不支持由 App 直接请求添加磁贴。请下拉通知栏 → 点击编辑（铅笔图标）'
            ' → 找到「屏幕翻译」并拖到快捷设置区域。\n\n如果找不到该磁贴，请确认应用未被系统禁用或隐藏。',
        actionLabel: '打开应用设置',
        onAction: () async {
          await QuickTranslateBridge.openAppSettings();
        },
      );
      return;
    }
    final added = await QuickTranslateBridge.addQuickSettingsTile();
    if (!mounted) return;
    if (added) {
      await _showInfoDialog(
        '已添加磁贴',
        '下拉通知栏即可看到「屏幕翻译」磁贴。点击磁贴会先请求录屏授权，然后识别并翻译当前屏幕；'
        '未授予悬浮窗权限时会自动跳回本页引导授权。',
      );
    } else {
      await _showJumpDialog(
        title: '未能自动添加磁贴',
        message: '系统没有完成添加。请下拉通知栏 → 点击编辑（铅笔图标）→ 手动添加'
            '「屏幕翻译」磁贴；如果系统弹窗被拒绝，可稍后重试或到应用设置检查权限。',
        actionLabel: '打开应用设置',
        onAction: () async {
          await QuickTranslateBridge.openAppSettings();
        },
      );
    }
    await _reload();
  }

  Future<void> _explainOverlayPermission() async {
    await _showJumpDialog(
      title: '需要悬浮窗权限',
      message: '「显示在其他应用上层」无法在 App 内直接授予，需要跳转到系统设置。\n\n'
          '请找到「VLOCR」→ 开启「显示在其他应用上层 / 悬浮窗」，然后返回本页。'
          '悬浮球与翻译覆盖层都依赖该权限。',
      actionLabel: '去设置',
      onAction: () async {
        await QuickTranslateBridge.openOverlaySettings();
      },
    );
  }

  Future<void> _toggleBubble() async {
    if (_perms.bubbleRunning) {
      await QuickTranslateBridge.stopBubble();
      _toast('已关闭悬浮球');
      await _reload();
      return;
    }
    if (!_perms.overlay) {
      await _explainOverlayPermission();
      return;
    }
    final ok = await QuickTranslateBridge.startBubble();
    if (!mounted) return;
    if (!ok) {
      await _explainOverlayPermission();
      return;
    }
    _toast('悬浮球已开启：回到任意应用点击悬浮球即可翻译当前屏幕');
    await _reload();
  }

  Future<void> _triggerCapture() async {
    if (!_perms.overlay) {
      await _explainOverlayPermission();
      return;
    }
    final ok = await QuickTranslateBridge.triggerCapture();
    if (!ok) {
      await _explainOverlayPermission();
      return;
    }
    _toast('已触发屏幕翻译，请在系统弹窗中允许录屏（每次截屏都需要授权）');
    await _reload();
  }

  // ------------------------------------------------------------------
  // 权限
  // ------------------------------------------------------------------

  Future<void> _handleNotificationPermission() async {
    if (_perms.notifications) {
      await _showInfoDialog(
        '通知权限已开启',
        '悬浮球与屏幕捕获运行时会在通知栏显示常驻通知，方便随时停止；Android 13 及以上需要通知权限才能正常显示。',
      );
      return;
    }
    final requested = await QuickTranslateBridge.requestNotificationPermission();
    if (!mounted) return;
    if (requested) {
      _toast('请在系统弹窗中允许通知');
      await _reload();
      return;
    }
    await _showJumpDialog(
      title: '需要通知权限',
      message: '屏幕捕获前台服务需要显示常驻通知。系统不允许 App 直接修改通知开关，请跳转到应用设置手动开启通知。',
      actionLabel: '去设置',
      onAction: () async {
        await QuickTranslateBridge.openAppSettings();
      },
    );
  }

  Future<void> _explainCapturePermission() async {
    await _showInfoDialog(
      '关于屏幕录制授权',
      'Android 14 及以上每次点击翻译都需要重新确认系统录屏授权（授权令牌单次有效）。'
          '系统弹窗里可以选择「整个屏幕」或「单个应用」；选择单个应用时只能翻译该应用画面。\n\n'
          '如果页面禁止截屏（FLAG_SECURE，例如部分银行 / 视频页面），截图会变黑，我们会提示无法翻译。\n\n'
          '不想每次授权，可在下方开启「无障碍免弹窗截屏（可选增强）」。',
    );
  }

  Future<void> _toggleAccessibility(bool value) async {
    if (!value) {
      await _saveOptions(_copy(useAccessibility: false));
      _toast('已关闭免弹窗截屏；如已开启系统无障碍服务，可在系统设置中手动关闭');
      return;
    }
    if (!_perms.accessibilitySupported) {
      await _showInfoDialog('当前系统不支持', '无障碍免弹窗截屏需要 Android 11 及以上版本。');
      return;
    }
    if (_perms.accessibility) {
      await _saveOptions(_copy(useAccessibility: true));
      _toast('无障碍免弹窗截屏已启用');
      return;
    }
    await _showJumpDialog(
      title: '开启无障碍免弹窗截屏',
      message: '这是可选增强：开启后，屏幕翻译可以在不弹出系统录屏授权的情况下截取屏幕，'
          '并可在滚动页面 / 切换前台应用时自动收起译文覆盖层、支持长按音量下键触发。\n\n'
          '合规说明：该无障碍服务不是残障辅助工具（isAccessibilityTool=false），'
          '只在您主动点击悬浮球、磁贴、音量键等操作时读取屏幕，不会在后台持续采集，也不会上传原始屏幕内容。\n\n'
          '系统不允许 App 直接开启无障碍服务，需要跳转到系统设置，在「已下载的服务 / 已安装的服务」中找到'
          '「屏幕翻译」并手动开启。',
      actionLabel: '去设置',
      onAction: () async {
        await _saveOptions(_copy(useAccessibility: true));
        await QuickTranslateBridge.openAccessibilitySettings();
      },
    );
  }

  Future<void> _toggleVolumeKey(bool value) async {
    if (!value) {
      await _saveOptions(_copy(volumeKeyEnabled: false));
      return;
    }
    if (!_perms.accessibilitySupported) {
      await _showInfoDialog('当前系统不支持', '长按音量键触发依赖无障碍按键过滤，需要 Android 11 及以上。');
      return;
    }
    if (_perms.accessibility) {
      await _saveOptions(_copy(volumeKeyEnabled: true));
      _toast('长按音量下键即可触发屏幕翻译');
      return;
    }
    await _showJumpDialog(
      title: '需要开启无障碍增强',
      message: '长按音量下键触发翻译依赖无障碍服务拦截按键事件。系统不允许 App 直接开启无障碍服务，'
          '请跳转到系统设置手动开启「屏幕翻译」。部分厂商系统可能会拦截音量键事件。',
      actionLabel: '去设置',
      onAction: () async {
        await _saveOptions(_copy(volumeKeyEnabled: true, useAccessibility: true));
        await QuickTranslateBridge.openAccessibilitySettings();
      },
    );
  }

  // ------------------------------------------------------------------
  // UI
  // ------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final isAndroid = Platform.isAndroid;
    return Scaffold(
      appBar: AppBar(title: const Text('快速控制')),
      body: !isAndroid
          ? _buildUnsupportedPlatform()
          : ListView(
              padding: const EdgeInsets.only(bottom: 28),
              children: [
                _buildTargetInfo(),
                const SectionHeader('入口'),
                _buildEntryCard(),
                const SectionHeader('权限'),
                _buildPermissionCard(),
                const SectionHeader('连续翻译与增强（可选）'),
                _buildEnhancementCard(),
                _buildFooter(),
              ],
            ),
    );
  }

  Widget _buildUnsupportedPlatform() {
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        const Card(
          child: Padding(
            padding: EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('iOS 版快捷控制', style: TextStyle(fontWeight: FontWeight.w600)),
                SizedBox(height: 8),
                Text(
                  'iOS 的 ControlWidget 无法主动截屏，因此本 Flutter iOS 外壳不提供快捷控制磁贴。'
                  '请在 iOS Swift 版 App 的「设置 → 快速控制」中安装快捷指令并绑定到操作按钮 / 轻点背面 / 控制中心。',
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildTargetInfo() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
      child: Text(
        '目标语言：${widget.store.translationTargetLanguage.name}（跟随「翻译设置」）。'
        '屏幕翻译会按「识别 → 卸载识别模型 → 加载翻译模型」顺序复用现有模型，不会同时占用两份内存。',
        style: TextStyle(
          fontSize: 12,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }

  Widget _buildEntryCard() {
    final bubbleSubtitle = _perms.bubbleRunning
        ? '运行中：点击悬浮球翻译；长按可框选 / 切换连续模式 / 切换语言'
        : '开启后悬浮在其它应用上方，点击即可翻译当前屏幕';
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 16),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          ListTile(
            leading: const Icon(Icons.apps_outlined, color: kAccent),
            title: const Text('安装 clip（快捷设置磁贴）'),
            subtitle: Text(
              _perms.tileSupported
                  ? '点击请求系统把「屏幕翻译」添加到快捷设置；Android 13+ 可直接弹出确认'
                  : '当前系统版本需下拉通知栏 → 编辑 → 手动添加「屏幕翻译」磁贴',
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: _installTile,
          ),
          const Divider(height: 0.5, indent: 16),
          ListTile(
            leading: Icon(
              _perms.bubbleRunning ? Icons.stop_circle_outlined : Icons.bubble_chart_outlined,
              color: _perms.bubbleRunning ? Colors.redAccent : kAccent,
            ),
            title: Text(_perms.bubbleRunning ? '关闭悬浮球' : '开启悬浮球'),
            subtitle: Text(bubbleSubtitle),
            trailing: Switch(
              value: _perms.bubbleRunning,
              onChanged: (_) => _toggleBubble(),
            ),
            onTap: _toggleBubble,
          ),
          const Divider(height: 0.5, indent: 16),
          ListTile(
            leading: const Icon(Icons.translate, color: kAccent),
            title: const Text('立即翻译当前屏幕'),
            subtitle: const Text('触发一次截屏翻译；会先弹出系统录屏授权'),
            trailing: const Icon(Icons.chevron_right),
            onTap: _triggerCapture,
          ),
        ],
      ),
    );
  }

  Widget _buildPermissionCard() {
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 16),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          _permissionTile(
            icon: Icons.layers_outlined,
            title: '悬浮窗权限（显示在其他应用上层）',
            granted: _perms.overlay,
            grantedText: '已授权，可显示悬浮球与翻译覆盖层',
            deniedText: '未授权：无法显示悬浮球 / 覆盖层，点击前往系统设置',
            onTap: _perms.overlay
                ? () => _showInfoDialog(
                      '悬浮窗权限已开启',
                      '可在系统设置 → 应用 → VLOCR → 显示在其他应用上层中随时关闭。',
                    )
                : _explainOverlayPermission,
          ),
          const Divider(height: 0.5, indent: 16),
          _permissionTile(
            icon: Icons.notifications_active_outlined,
            title: '通知权限',
            granted: _perms.notifications,
            grantedText: '已授权，前台服务通知可正常显示',
            deniedText: '未授权：Android 13+ 需允许通知才能显示前台服务通知',
            onTap: _handleNotificationPermission,
          ),
          const Divider(height: 0.5, indent: 16),
          ListTile(
            leading: const Icon(Icons.screen_share_outlined, color: kAccent),
            title: const Text('屏幕录制授权'),
            subtitle: const Text('每次截屏由系统弹窗确认（Android 14+ 令牌单次有效）'),
            trailing: const Icon(Icons.info_outline),
            onTap: _explainCapturePermission,
          ),
        ],
      ),
    );
  }

  Widget _permissionTile({
    required IconData icon,
    required String title,
    required bool granted,
    required String grantedText,
    required String deniedText,
    required VoidCallback onTap,
  }) {
    return ListTile(
      leading: Icon(icon, color: kAccent),
      title: Text(title),
      subtitle: Text(granted ? grantedText : deniedText),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            granted ? Icons.check_circle : Icons.warning_amber_rounded,
            color: granted ? Colors.green : Colors.redAccent,
            size: 20,
          ),
          const SizedBox(width: 4),
          const Icon(Icons.chevron_right),
        ],
      ),
      onTap: onTap,
    );
  }

  Widget _buildEnhancementCard() {
    final accessibilityReady = _options.useAccessibility && _perms.accessibility;
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 16),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          SwitchListTile(
            secondary: const Icon(Icons.repeat, color: kAccent),
            title: const Text('连续翻译'),
            subtitle: const Text('覆盖层显示后自动按间隔重新截屏；画面变化才更新译文，画面未变时保留上一帧'),
            value: _options.continuousEnabled,
            onChanged: (value) async {
              await _saveOptions(_copy(continuousEnabled: value));
              if (value && !_perms.bubbleRunning) {
                _toast('开启悬浮球并触发翻译后生效');
              }
            },
          ),
          const Divider(height: 0.5, indent: 16),
          SwitchListTile(
            secondary: const Icon(Icons.keyboard_arrow_up_outlined, color: kAccent),
            title: const Text('滚动 / 切换应用时自动收起覆盖层'),
            subtitle: Text(
              _perms.accessibility
                  ? '通过无障碍事件检测底层页面滚动或前台应用切换'
                  : '需要开启下方「无障碍免弹窗截屏」后生效',
            ),
            value: _options.autoHideOnScroll,
            onChanged: (value) async {
              await _saveOptions(_copy(autoHideOnScroll: value));
              if (value && !_perms.accessibility) {
                _toast('需开启无障碍增强后才能检测滚动 / 切换应用');
              }
            },
          ),
          const Divider(height: 0.5, indent: 16),
          SwitchListTile(
            secondary: const Icon(Icons.touch_app_outlined, color: kAccent),
            title: const Text('覆盖层触摸穿透'),
            subtitle: const Text('开启后点击穿透到底层应用；仍可用底部工具栏对比 / 复制 / 关闭'),
            value: _options.touchThrough,
            onChanged: (value) async {
              await _saveOptions(_copy(touchThrough: value));
            },
          ),
          const Divider(height: 0.5, indent: 16),
          SwitchListTile(
            secondary: const Icon(Icons.accessibility_new_outlined, color: kAccent),
            title: const Text('无障碍免弹窗截屏（可选增强）'),
            subtitle: Text(
              _options.useAccessibility
                  ? (_perms.accessibility
                      ? '已启用：截屏不再弹出系统录屏授权（Android 11+）'
                      : '已选择但系统无障碍服务尚未启用，请点击开关前往系统设置开启')
                  : (_perms.accessibility
                      ? '系统无障碍服务已开启，打开此开关即可免弹窗截屏'
                      : 'Android 11+：开启后截屏不弹系统授权；需在系统无障碍设置中手动开启'),
            ),
            value: _options.useAccessibility,
            onChanged: (value) => _toggleAccessibility(value),
          ),
          const Divider(height: 0.5, indent: 16),
          SwitchListTile(
            secondary: const Icon(Icons.volume_down_outlined, color: kAccent),
            title: const Text('长按音量下键触发翻译'),
            subtitle: Text(
              _perms.accessibility
                  ? '在任意应用中长按音量下键约 0.5 秒触发（依赖无障碍按键过滤）'
                  : '需要开启无障碍增强后生效',
            ),
            value: _options.volumeKeyEnabled,
            onChanged: (value) => _toggleVolumeKey(value),
          ),
          if (accessibilityReady)
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 4, 16, 10),
              child: Row(
                children: [
                  Icon(Icons.verified_user_outlined, size: 16, color: Colors.green),
                  SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '无障碍增强已启用：截屏仅在主动触发时读取屏幕。',
                      style: TextStyle(fontSize: 12),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildFooter() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
      child: Text(
        '使用方式：开启悬浮球（或点击快捷设置磁贴）→ 系统询问录屏授权 → 识别并翻译当前屏幕文字 → '
        '在原位置覆盖译文。点击译文可复制、点击空白或点「关闭」退出、长按覆盖层或点「对比」查看原文、'
        '下滑可关闭。长按悬浮球可打开菜单进行框选翻译、切换连续模式或目标语言。\n\n'
        '连续翻译与无障碍免弹窗截屏均为可选增强；不开启时每次截屏都会重新弹出系统授权。'
        '在 Android 14+ 若系统提供「单个应用」选项，仅该应用画面可被翻译。',
        style: TextStyle(
          fontSize: 12,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
          height: 1.5,
        ),
      ),
    );
  }
}
