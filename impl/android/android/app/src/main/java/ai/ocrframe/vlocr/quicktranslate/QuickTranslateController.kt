package ai.ocrframe.vlocr.quicktranslate

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.Rect
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import java.io.File
import java.io.FileOutputStream
import java.util.UUID
import kotlin.math.abs

/**
 * 截图调度：悬浮球 / 磁贴 / 无障碍触发统一走这里。
 *   · 优先 MediaProjection（P0 主方案，每次会话重新授权）；
 *   · 用户主动开启无障碍免弹窗且服务已启用时，走 AccessibilityService.takeScreenshot()（API 30+）；
 *   · 连续模式复用同一 MediaProjection 会话，按帧差分阈值决定是否重新送 OCR/翻译。
 */
object QuickTranslateController {

    private const val DIFF_THRESHOLD = 6.0
    private const val HASH_SIZE = 16
    private val mainHandler = Handler(Looper.getMainLooper())

    @Volatile
    private var pendingRegion: Rect? = null
    @Volatile
    private var currentRequestId: String = ""
    @Volatile
    private var latestBitmap: Bitmap? = null
    @Volatile
    private var latestPath: String? = null
    @Volatile
    private var lastSignature: DoubleArray? = null
    @Volatile
    private var lastCaptureAt: Long = 0L

    fun currentBitmap(): Bitmap? = latestBitmap
    fun currentPath(): String? = latestPath

    /** 用户主动触发（悬浮球点击 / 磁贴 / 框选）：每次都重新走授权或无障碍截屏。 */
    fun requestCapture(context: Context, region: Rect?) {
        val appContext = context.applicationContext
        val prefs = QuickTranslatePrefs(appContext)
        val requestId = UUID.randomUUID().toString()
        pendingRegion = region
        currentRequestId = requestId
        lastSignature = null
        if (!Settings.canDrawOverlays(appContext)) {
            QuickTranslateBridge.emitError("overlay_permission_required", "需要悬浮窗权限才能显示翻译覆盖层。")
            return
        }
        ensureOverlayService(appContext)
        QuickTranslateOverlayService.instance?.prepareForCapture()

        if (prefs.useAccessibility && canUseAccessibility(appContext)) {
            val service = QuickTranslateAccessibilityService.instance
            if (service != null) {
                // 先让悬浮球 / 覆盖层隐藏后的帧真正上屏，再抓取屏幕。
                mainHandler.postDelayed({
                    service.takeScreenshotCompat { bitmap, error ->
                        if (bitmap != null) {
                            deliverScreenshot(appContext, bitmap, region, requestId, force = true)
                        } else {
                            QuickTranslateBridge.emitError("accessibility_failed",
                                error ?: "无障碍截屏失败，已改用系统录屏授权。")
                            launchPermissionActivity(appContext, region)
                        }
                    }
                }, 160L)
                return
            }
        }
        launchPermissionActivity(appContext, region)
    }

    private fun ensureOverlayService(context: Context) {
        if (QuickTranslateOverlayService.instance != null) return
        val intent = Intent(context, QuickTranslateOverlayService::class.java).apply {
            putExtra(QuickTranslateOverlayService.EXTRA_HIDE_BUBBLE, true)
        }
        try {
            if (Build.VERSION.SDK_INT >= 26) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        } catch (error: Exception) {
            QuickTranslateBridge.emitError("overlay_start_failed", "无法启动悬浮球服务：${error.message}")
        }
    }

    private fun canUseAccessibility(context: Context): Boolean {
        return Build.VERSION.SDK_INT >= 30 &&
            QuickTranslateAccessibilityService.instance != null &&
            QuickTranslateBridge.isAccessibilityServiceEnabled(context)
    }

    private fun launchPermissionActivity(context: Context, region: Rect?) {
        val intent = Intent(context, QuickTranslatePermissionActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_ANIMATION)
            if (region != null) putExtra(QuickTranslatePermissionActivity.EXTRA_REGION, region)
        }
        try {
            context.startActivity(intent)
        } catch (error: Exception) {
            QuickTranslateBridge.emitError("capture_start_failed", "无法启动录屏授权：${error.message}")
            QuickTranslateOverlayService.instance?.showError("无法启动屏幕捕获，请重试。")
        }
    }

    fun onProjectionResult(context: Context, resultCode: Int, data: Intent?, region: Rect?) {
        if (data == null) {
            QuickTranslateBridge.emitError("permission_denied", "已取消屏幕录制授权。")
            QuickTranslateOverlayService.instance?.showError("已取消屏幕录制授权。")
            return
        }
        val appContext = context.applicationContext
        val intent = Intent(appContext, QuickTranslateCaptureService::class.java).apply {
            putExtra(QuickTranslateCaptureService.EXTRA_RESULT_CODE, resultCode)
            putExtra(QuickTranslateCaptureService.EXTRA_RESULT_DATA, data)
            if (region != null) putExtra(QuickTranslatePermissionActivity.EXTRA_REGION, region)
            if (currentRequestId.isNotEmpty()) {
                putExtra(QuickTranslateCaptureService.EXTRA_REQUEST_ID, currentRequestId)
            }
        }
        try {
            if (Build.VERSION.SDK_INT >= 26) {
                appContext.startForegroundService(intent)
            } else {
                appContext.startService(intent)
            }
        } catch (error: Exception) {
            QuickTranslateBridge.emitError("capture_service_failed", "无法启动屏幕捕获服务：${error.message}")
            QuickTranslateOverlayService.instance?.showError("无法启动屏幕捕获服务。")
        }
    }

    /** 连续模式：复用当前活动的 MediaProjection 会话抓下一帧。 */
    fun requestContinuousFrame(context: Context) {
        val appContext = context.applicationContext
        val service = QuickTranslateOverlayService.instance ?: return
        if (!service.isOverlayVisible()) return
        service.prepareForCapture()
        val requestId = UUID.randomUUID().toString()
        currentRequestId = requestId
        val region = pendingRegion
        val prefs = QuickTranslatePrefs(appContext)
        if (prefs.useAccessibility && canUseAccessibility(appContext)) {
            QuickTranslateAccessibilityService.instance?.takeScreenshotCompat { bitmap, _ ->
                if (bitmap != null) {
                    deliverScreenshot(appContext, bitmap, region, requestId, force = false)
                } else {
                    service.onFrameSkipped()
                }
            }
            return
        }
        val capture = QuickTranslateCaptureService.instance
        if (capture != null && capture.isProjectionActive()) {
            capture.captureFrame { bitmap ->
                if (bitmap != null) {
                    deliverScreenshot(appContext, bitmap, region, requestId, force = false)
                } else {
                    service.onFrameSkipped()
                }
            }
        } else {
            service.onFrameSkipped()
        }
    }

    fun deliverScreenshot(context: Context,
                          bitmap: Bitmap,
                          region: Rect?,
                          requestId: String,
                          force: Boolean) {
        val appContext = context.applicationContext
        val now = System.currentTimeMillis()
        if (force && isLikelyBlackout(bitmap)) {
            val message = "当前页面禁止截屏（受保护内容），无法翻译。"
            QuickTranslateBridge.emitError("secure_screen", message)
            QuickTranslateOverlayService.instance?.showError(message)
            return
        }
        if (!force) {
            if (now - lastCaptureAt < 350) {
                QuickTranslateOverlayService.instance?.onFrameSkipped()
                return
            }
            val signature = signature(bitmap)
            val previous = lastSignature
            if (previous != null && frameDiff(previous, signature) < DIFF_THRESHOLD) {
                QuickTranslateOverlayService.instance?.onFrameSkipped()
                return
            }
            lastSignature = signature
        } else {
            lastSignature = signature(bitmap)
        }
        lastCaptureAt = now

        // 旧截图先释放，避免连续模式反复截屏导致内存增长。
        val oldBitmap = latestBitmap
        latestBitmap = bitmap
        if (oldBitmap != null && oldBitmap !== bitmap && !oldBitmap.isRecycled) {
            oldBitmap.recycle()
        }

        val path = saveScreenshot(appContext, bitmap)
        latestPath = path
        QuickTranslateOverlayService.instance?.setScreenshot(bitmap, path)
        QuickTranslateBridge.emitCapture(path, bitmap.width, bitmap.height, region, requestId)
    }

    fun clearLatest() {
        latestBitmap?.let { if (!it.isRecycled) it.recycle() }
        latestBitmap = null
        latestPath = null
        lastSignature = null
    }

    fun stopCapture(context: Context) {
        context.applicationContext.stopService(
            Intent(context.applicationContext, QuickTranslateCaptureService::class.java)
        )
        QuickTranslateCaptureService.instance?.stopSelf()
        clearLatest()
    }

    fun hasActiveProjection(): Boolean = QuickTranslateCaptureService.instance?.isProjectionActive() == true

    private fun saveScreenshot(context: Context, bitmap: Bitmap): String {
        val dir = File(context.cacheDir, "quick_translate")
        if (!dir.exists()) dir.mkdirs()
        // 只保留最近几张，防止缓存无限增长。
        val oldFiles = dir.listFiles()?.sortedByDescending { it.lastModified() } ?: emptyList()
        oldFiles.drop(3).forEach { runCatching { it.delete() } }
        val file = File(dir, "capture_${UUID.randomUUID()}.png")
        FileOutputStream(file).use { output ->
            bitmap.compress(Bitmap.CompressFormat.PNG, 100, output)
        }
        return file.absolutePath
    }

    /** 检测 FLAG_SECURE 导致的整屏纯黑截图（允许极少量系统栏像素）。 */
    private fun isLikelyBlackout(bitmap: Bitmap): Boolean {
        if (bitmap.width <= 0 || bitmap.height <= 0) return false
        val grid = 32
        var dark = 0
        var total = 0
        for (gy in 0 until grid) {
            val y = ((gy + 0.5f) * bitmap.height / grid).toInt().coerceIn(0, bitmap.height - 1)
            for (gx in 0 until grid) {
                val x = ((gx + 0.5f) * bitmap.width / grid).toInt().coerceIn(0, bitmap.width - 1)
                val color = bitmap.getPixel(x, y)
                val luma = 0.299 * Color.red(color) + 0.587 * Color.green(color) + 0.114 * Color.blue(color)
                if (luma < 8.0) dark++
                total++
            }
        }
        return total > 0 && dark.toDouble() / total >= 0.98
    }

    private fun signature(bitmap: Bitmap): DoubleArray {
        val small = Bitmap.createScaledBitmap(bitmap, HASH_SIZE, HASH_SIZE, true)
        val pixels = IntArray(HASH_SIZE * HASH_SIZE)
        small.getPixels(pixels, 0, HASH_SIZE, 0, 0, HASH_SIZE, HASH_SIZE)
        if (small !== bitmap) small.recycle()
        return DoubleArray(pixels.size) { index ->
            val color = pixels[index]
            (0.299 * ((color shr 16) and 0xFF) +
                0.587 * ((color shr 8) and 0xFF) +
                0.114 * (color and 0xFF)) / 255.0
        }
    }

    private fun frameDiff(lhs: DoubleArray, rhs: DoubleArray): Double {
        if (lhs.size != rhs.size) return Double.MAX_VALUE
        var total = 0.0
        for (index in lhs.indices) {
            total += abs(lhs[index] - rhs[index])
        }
        return total / lhs.size * 255.0
    }
}
