package ai.ocrframe.vlocr.quicktranslate

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.AccessibilityServiceInfo
import android.content.Context
import android.graphics.Bitmap
import android.os.Build
import android.view.Display
import android.view.KeyEvent
import android.view.accessibility.AccessibilityEvent

/**
 * 可选增强（P1，API 30+）：无障碍免弹窗截屏 + 滚动/切换前台 App 自动收起 + 可选音量键触发。
 *
 * 合规：isAccessibilityTool=false（非残障辅助工具），仅在用户主动开启并触发规则时读取屏幕；
 * 首次开启前由 Flutter 设置页弹出显式隐私披露 dialog。不绑主流程。
 */
class QuickTranslateAccessibilityService : AccessibilityService() {

    companion object {
        @Volatile
        var instance: QuickTranslateAccessibilityService? = null
            private set
    }

    private var lastScreenshotAt = 0L
    private var volumeDownAt = 0L

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
        serviceInfo = (serviceInfo ?: AccessibilityServiceInfo()).apply {
            flags = flags or AccessibilityServiceInfo.FLAG_REQUEST_FILTER_KEY_EVENTS
            eventTypes = AccessibilityEvent.TYPE_VIEW_SCROLLED or
                AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED
            feedbackType = AccessibilityServiceInfo.FEEDBACK_GENERIC
            notificationTimeout = 100
        }
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null) return
        if (event.packageName?.toString() == packageName) return
        val prefs = QuickTranslatePrefs(this)
        if (!prefs.autoHideOnScroll) return
        if (event.eventType == AccessibilityEvent.TYPE_VIEW_SCROLLED ||
            event.eventType == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) {
            QuickTranslateOverlayService.instance?.onForeignInteraction()
        }
    }

    override fun onInterrupt() {
        // no-op
    }

    override fun onKeyEvent(event: KeyEvent): Boolean {
        val prefs = QuickTranslatePrefs(this)
        if (!prefs.volumeKeyEnabled) return false
        if (event.keyCode != KeyEvent.KEYCODE_VOLUME_DOWN) return false
        when (event.action) {
            KeyEvent.ACTION_DOWN -> {
                if (volumeDownAt == 0L) volumeDownAt = System.currentTimeMillis()
            }
            KeyEvent.ACTION_UP -> {
                val held = System.currentTimeMillis() - volumeDownAt
                volumeDownAt = 0L
                if (held >= 500L) {
                    QuickTranslateController.requestCapture(applicationContext, null)
                    return true
                }
            }
        }
        return false
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }

    /**
     * 免弹窗截屏（API 30+）。系统有频率限制，这里加 1 秒节流并捕获异常。
     * 回调在主线程执行；失败时 error 为非空文本。
     */
    fun takeScreenshotCompat(callback: (Bitmap?, String?) -> Unit) {
        if (Build.VERSION.SDK_INT < 30) {
            callback(null, "无障碍截屏需要 Android 11 及以上。")
            return
        }
        val now = System.currentTimeMillis()
        if (now - lastScreenshotAt < 1000L) {
            callback(null, "截屏过于频繁，请稍后再试。")
            return
        }
        lastScreenshotAt = now
        try {
            takeScreenshot(
                Display.DEFAULT_DISPLAY,
                mainExecutor,
                object : AccessibilityService.TakeScreenshotCallback {
                    override fun onSuccess(screenshotResult: AccessibilityService.ScreenshotResult) {
                        try {
                            val buffer = screenshotResult.hardwareBuffer
                            val wrapped = Bitmap.wrapHardwareBuffer(buffer, screenshotResult.colorSpace)
                            val copy = wrapped?.copy(Bitmap.Config.ARGB_8888, false)
                            buffer.close()
                            if (copy != null) {
                                callback(copy, null)
                            } else {
                                callback(null, "无法转换屏幕截图。")
                            }
                        } catch (error: Exception) {
                            callback(null, "无障碍截屏失败：${error.message}")
                        }
                    }

                    override fun onFailure(errorCode: Int) {
                        callback(null, "无障碍截屏失败（错误码 $errorCode）。")
                    }
                },
            )
        } catch (error: Exception) {
            callback(null, "无障碍截屏不可用：${error.message}")
        }
    }
}
