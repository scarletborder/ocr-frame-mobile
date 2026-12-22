package ai.ocrframe.vlocr.quicktranslate

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.PixelFormat
import android.graphics.Rect
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.Image
import android.media.ImageReader
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.IBinder
import android.util.DisplayMetrics
import android.view.WindowManager

/**
 * MediaProjection 截屏服务（前台服务，type=mediaProjection）：
 *   · Android 14+ 授权 token 单次有效，每次用户触发都重新走 PermissionActivity 授权；
 *   · 连续模式下保持同一 VirtualDisplay 会话，按需抓帧（同一会话内可多次抓帧）；
 *   · 抓帧前由 OverlayService 隐藏悬浮球与覆盖层，避免把自身截进去。
 */
class QuickTranslateCaptureService : Service() {

    companion object {
        const val EXTRA_RESULT_CODE = "result_code"
        const val EXTRA_RESULT_DATA = "result_data"
        const val EXTRA_REQUEST_ID = "request_id"
        const val EXTRA_REGION = "region"
        private const val ACTION_STOP = "ai.ocrframe.vlocr.quicktranslate.STOP_CAPTURE"
        private const val CHANNEL_ID = "quick_translate_capture"
        private const val NOTIFICATION_ID = 4102

        @Volatile
        var instance: QuickTranslateCaptureService? = null

        fun isActive(): Boolean = instance?.isProjectionActive() == true
    }

    private var projection: MediaProjection? = null
    private var virtualDisplay: VirtualDisplay? = null
    private var imageReader: ImageReader? = null
    private var handlerThread: HandlerThread? = null
    private var handler: Handler? = null
    private var captureWidth = 0
    private var captureHeight = 0
    private var pendingCallback: ((Bitmap?) -> Unit)? = null
    private var requestId = ""
    private var region: Rect? = null
    private var active = false
    private var initialCaptured = false

    private val projectionCallback = object : MediaProjection.Callback() {
        override fun onStop() {
            active = false
            pendingCallback?.invoke(null)
            pendingCallback = null
            QuickTranslateBridge.emitError("projection_stopped", "屏幕捕获已停止。")
            QuickTranslateOverlayService.instance?.onProjectionStopped()
            stopSelf()
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        createNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (intent == null) {
            stopSelf()
            return START_NOT_STICKY
        }
        val resultCode = intent.getIntExtra(EXTRA_RESULT_CODE, 0)
        val data: Intent? = intent.getParcelableExtra(EXTRA_RESULT_DATA)
        requestId = intent.getStringExtra(EXTRA_REQUEST_ID) ?: ""
        region = intent.getParcelableExtra(EXTRA_REGION)
        if (data == null) {
            QuickTranslateBridge.emitError("permission_denied", "缺少屏幕录制授权结果。")
            QuickTranslateOverlayService.instance?.showError("缺少屏幕录制授权结果。")
            stopSelf()
            return START_NOT_STICKY
        }

        startCaptureNotification()
        if (projection == null) {
            val manager = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
            try {
                projection = manager.getMediaProjection(resultCode, data)
            } catch (error: Exception) {
                QuickTranslateBridge.emitError("projection_failed", "无法创建屏幕捕获：${error.message}")
                QuickTranslateOverlayService.instance?.showError("无法创建屏幕捕获。")
                stopSelf()
                return START_NOT_STICKY
            }
            projection?.registerCallback(projectionCallback, Handler(mainLooper))
            setupVirtualDisplay()
        }
        initialCaptured = false
        // 授权弹窗 / 透明授权页完全退出后再抓首帧，避免截到系统弹窗残影。
        handler?.postDelayed({
            captureFrame { bitmap ->
                if (initialCaptured) return@captureFrame
                initialCaptured = true
                if (bitmap == null) {
                    QuickTranslateOverlayService.instance?.showError("无法获取屏幕画面，请重试。")
                    QuickTranslateBridge.emitError("capture_failed", "无法获取屏幕画面。")
                    stopSelf()
                    return@captureFrame
                }
                val prefs = QuickTranslatePrefs(this)
                val currentRegion = region
                val currentRequestId = requestId
                Thread {
                    QuickTranslateController.deliverScreenshot(
                        applicationContext,
                        bitmap,
                        currentRegion,
                        currentRequestId,
                        force = true,
                    )
                    if (!prefs.continuousEnabled) {
                        stopSelf()
                    }
                }.start()
            }
        }, 260L)
        return START_NOT_STICKY
    }

    private fun setupVirtualDisplay() {
        val windowManager = getSystemService(Context.WINDOW_SERVICE) as WindowManager
        val width: Int
        val height: Int
        if (Build.VERSION.SDK_INT >= 30) {
            val bounds = windowManager.currentWindowMetrics.bounds
            width = bounds.width()
            height = bounds.height()
        } else {
            val metrics = DisplayMetrics()
            @Suppress("DEPRECATION")
            windowManager.defaultDisplay.getRealMetrics(metrics)
            width = metrics.widthPixels
            height = metrics.heightPixels
        }
        if (width <= 0 || height <= 0) {
            QuickTranslateOverlayService.instance?.showError("无法读取屏幕尺寸。")
            stopSelf()
            return
        }
        captureWidth = width
        captureHeight = height
        val thread = HandlerThread("quick-translate-capture").also { it.start() }
        handlerThread = thread
        val captureHandler = Handler(thread.looper)
        handler = captureHandler

        val reader = ImageReader.newInstance(width, height, PixelFormat.RGBA_8888, 2)
        imageReader = reader
        reader.setOnImageAvailableListener({
            if (pendingCallback != null) {
                deliverLatestImage()
            } else {
                runCatching { reader.acquireLatestImage()?.close() }
            }
        }, captureHandler)

        val density = resources.displayMetrics.densityDpi
        virtualDisplay = projection?.createVirtualDisplay(
            "QuickTranslateCapture",
            width,
            height,
            density,
            DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
            reader.surface,
            null,
            captureHandler,
        )
        active = true
    }

    fun isProjectionActive(): Boolean = active && projection != null

    fun captureFrame(callback: (Bitmap?) -> Unit) {
        handler?.post {
            if (!active || imageReader == null) {
                callback(null)
                return@post
            }
            pendingCallback = callback
            deliverLatestImage()
        } ?: callback(null)
    }

    private fun deliverLatestImage() {
        val reader = imageReader ?: return
        val callback = pendingCallback ?: return
        val image = try {
            reader.acquireLatestImage()
        } catch (error: Exception) {
            null
        }
        if (image == null) return
        pendingCallback = null
        val bitmap = imageToBitmap(image, captureWidth, captureHeight)
        image.close()
        callback(bitmap)
    }

    private fun imageToBitmap(image: Image, width: Int, height: Int): Bitmap? {
        val plane = image.planes.firstOrNull() ?: return null
        val buffer = plane.buffer
        val pixelStride = plane.pixelStride
        val rowStride = plane.rowStride
        val rowPadding = rowStride - pixelStride * width
        val paddedWidth = width + rowPadding / pixelStride
        val padded = Bitmap.createBitmap(paddedWidth, height, Bitmap.Config.ARGB_8888)
        padded.copyPixelsFromBuffer(buffer)
        if (paddedWidth == width) return padded
        val cropped = Bitmap.createBitmap(padded, 0, 0, width, height)
        padded.recycle()
        return cropped
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT < 26) return
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val channel = NotificationChannel(
            CHANNEL_ID,
            "屏幕翻译截屏",
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "屏幕翻译抓取屏幕画面时显示"
            setShowBadge(false)
        }
        manager.createNotificationChannel(channel)
    }

    private fun startCaptureNotification() {
        val openIntent = Intent(this, ai.ocrframe.vlocr.MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        }
        val pending = PendingIntent.getActivity(
            this,
            0,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val notification = Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(ai.ocrframe.vlocr.R.drawable.ic_quick_translate)
            .setContentTitle("屏幕翻译")
            .setContentText("正在抓取屏幕画面…")
            .setContentIntent(pending)
            .setOngoing(true)
            .build()
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(NOTIFICATION_ID, notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    override fun onDestroy() {
        active = false
        pendingCallback = null
        runCatching { virtualDisplay?.release() }
        virtualDisplay = null
        runCatching { imageReader?.close() }
        imageReader = null
        runCatching { projection?.unregisterCallback(projectionCallback) }
        runCatching { projection?.stop() }
        projection = null
        handlerThread?.quitSafely()
        handlerThread = null
        handler = null
        if (instance === this) instance = null
        super.onDestroy()
    }
}
