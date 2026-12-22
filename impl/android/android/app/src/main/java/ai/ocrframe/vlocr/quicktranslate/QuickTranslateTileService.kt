package ai.ocrframe.vlocr.quicktranslate

import android.app.PendingIntent
import android.content.ComponentName
import android.content.Intent
import android.graphics.drawable.Icon
import android.os.Build
import android.provider.Settings
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import android.widget.Toast

/**
 * 快捷设置磁贴（Android 13+ 可由 App 主动请求添加；更早版本用户在系统编辑磁贴里手动添加）。
 * 点击：检查悬浮窗权限 → 确保悬浮球服务运行 → 触发一次截屏翻译；
 * 缺少悬浮窗权限时跳回 App 的「快速控制」页引导授权。
 */
class QuickTranslateTileService : TileService() {

    companion object {
        fun requestUpdate(context: android.content.Context) {
            try {
                TileService.requestListeningState(
                    context,
                    ComponentName(context, QuickTranslateTileService::class.java),
                )
            } catch (_: Exception) {
                // 系统不支持或磁贴尚未添加时忽略。
            }
        }
    }

    override fun onStartListening() {
        super.onStartListening()
        val tile = qsTile ?: return
        val running = QuickTranslateOverlayService.instance != null
        tile.state = if (running) Tile.STATE_ACTIVE else Tile.STATE_INACTIVE
        tile.label = "屏幕翻译"
        if (Build.VERSION.SDK_INT >= 29) {
            tile.subtitle = if (running) "点击翻译当前屏幕" else "开启悬浮球并翻译"
        }
        tile.icon = Icon.createWithResource(this, ai.ocrframe.vlocr.R.drawable.ic_quick_translate)
        tile.updateTile()
    }

    override fun onClick() {
        super.onClick()
        if (!Settings.canDrawOverlays(this)) {
            openQuickControl()
            return
        }
        if (QuickTranslateOverlayService.instance == null) {
            val intent = Intent(this, QuickTranslateOverlayService::class.java)
            try {
                if (Build.VERSION.SDK_INT >= 26) {
                    startForegroundService(intent)
                } else {
                    startService(intent)
                }
            } catch (error: Exception) {
                QuickTranslateBridge.emitError("overlay_start_failed", "无法启动屏幕翻译：${error.message}")
                openQuickControl()
                return
            }
        }
        try {
            QuickTranslateController.requestCapture(this, null)
        } catch (error: Exception) {
            Toast.makeText(this, "无法开始屏幕翻译：${error.message}", Toast.LENGTH_SHORT).show()
            openQuickControl()
        }
    }

    private fun openQuickControl() {
        val intent = Intent(this, ai.ocrframe.vlocr.MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            putExtra("quick_control_open", true)
        }
        try {
            if (Build.VERSION.SDK_INT >= 34) {
                val pending = PendingIntent.getActivity(
                    this,
                    12,
                    intent,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                )
                startActivityAndCollapse(pending)
            } else {
                @Suppress("DEPRECATION")
                startActivityAndCollapse(intent)
            }
        } catch (_: Exception) {
            // 锁屏等场景下可能被系统拒绝；用户解锁后可从磁贴或 App 内再次触发。
        }
    }
}
