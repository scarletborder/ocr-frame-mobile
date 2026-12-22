package ai.ocrframe.vlocr.quicktranslate

import android.animation.ValueAnimator
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.PixelFormat
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * 全局悬浮球 + 原位透明覆盖层服务（前台服务，type=specialUse）。
 *
 *  · 悬浮球：可拖动、松手吸附左右边缘；点击触发截屏翻译；长按打开菜单
 *    （翻译屏幕 / 框选翻译 / 连续翻译开关 / 切换目标语言 / 关闭悬浮球）。
 *  · 覆盖层：全屏透明 TYPE_APPLICATION_OVERLAY，只绘制「背景擦除块 + 译文」，
 *    底层当前 App 保持可见；支持点击译文复制、点击空白关闭、长按对比原文、滑动关闭。
 *  · 截屏前自动隐藏悬浮球 / 覆盖层 / 工具栏 / 提示，避免把自己截进画面。
 *  · 连续模式：覆盖层显示后按间隔触发下一帧；帧差分跳过时恢复上一帧覆盖层。
 */
class QuickTranslateOverlayService : Service() {

    companion object {
        private const val CHANNEL_ID = "quick_translate_overlay"
        private const val NOTIFICATION_ID = 4103
        private const val ACTION_STOP = "ai.ocrframe.vlocr.quicktranslate.STOP_OVERLAY"
        const val EXTRA_HIDE_BUBBLE = "hide_bubble"
        private const val CONTINUOUS_INTERVAL_MS = 2000L
        private const val SKIPPED_INTERVAL_MS = 1200L

        @Volatile
        var instance: QuickTranslateOverlayService? = null
            private set
    }

    private lateinit var windowManager: WindowManager
    private lateinit var prefs: QuickTranslatePrefs
    private val handler = Handler(Looper.getMainLooper())

    private var bubbleView: BubbleView? = null
    private var bubbleParams: WindowManager.LayoutParams? = null

    private var overlayView: OverlayRenderView? = null
    private var overlayParams: WindowManager.LayoutParams? = null

    private var toolbarView: LinearLayout? = null
    private var toolbarParams: WindowManager.LayoutParams? = null
    private var compareButton: TextView? = null

    private var messageView: TextView? = null
    private var messageParams: WindowManager.LayoutParams? = null
    private var messageIsError = false

    private var menuRoot: FrameLayout? = null
    private var regionSelectView: RegionSelectView? = null
    private var regionSelectParams: WindowManager.LayoutParams? = null

    private var lastBitmap: Bitmap? = null
    private var currentItems: List<QuickOverlayItem> = emptyList()
    private var hasOverlayContent = false
    private var overlayShown = false
    private var stopping = false

    private val continuousRunnable = Runnable {
        if (!prefs.continuousEnabled) return@Runnable
        if (!overlayShown) return@Runnable
        QuickTranslateController.requestContinuousFrame(this)
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        prefs = QuickTranslatePrefs(this)
        windowManager = getSystemService(Context.WINDOW_SERVICE) as WindowManager
        createNotificationChannel()
        startOverlayNotification()
        addBubble()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (intent?.getBooleanExtra(EXTRA_HIDE_BUBBLE, false) == true) {
            bubbleView?.visibility = View.GONE
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        stopping = true
        cancelContinuous()
        handler.removeCallbacksAndMessages(null)
        removeViewSafely(menuRoot)
        menuRoot = null
        removeRegionSelect()
        removeViewSafely(regionSelectView)
        regionSelectView = null
        removeViewSafely(toolbarView)
        toolbarView = null
        removeViewSafely(overlayView)
        overlayView = null
        removeViewSafely(messageView)
        messageView = null
        removeViewSafely(bubbleView)
        bubbleView = null
        overlayShown = false
        hasOverlayContent = false
        currentItems = emptyList()
        lastBitmap = null
        QuickTranslateController.stopCapture(applicationContext)
        if (instance === this) instance = null
        QuickTranslateTileService.requestUpdate(applicationContext)
        super.onDestroy()
    }

    // ------------------------------------------------------------------
    // 供 QuickTranslateBridge / Controller / AccessibilityService 调用
    // ------------------------------------------------------------------

    fun isOverlayVisible(): Boolean = overlayShown

    /** 截屏前隐藏所有自身窗口，避免把悬浮球 / 覆盖层截进画面。 */
    fun prepareForCapture() {
        cancelContinuous()
        hideMenu()
        removeRegionSelect()
        bubbleView?.visibility = View.GONE
        overlayView?.visibility = View.GONE
        toolbarView?.visibility = View.GONE
        hideMessage()
        overlayShown = false
        QuickTranslateTileService.requestUpdate(applicationContext)
    }

    fun setScreenshot(bitmap: Bitmap, path: String) {
        lastBitmap = bitmap
    }

    fun showOverlay(requestId: String, items: List<QuickOverlayItem>) {
        val bitmap = lastBitmap ?: QuickTranslateController.currentBitmap()
        if (bitmap == null || bitmap.isRecycled) {
            showError("没有可用的屏幕截图，请重试。")
            return
        }
        if (items.isEmpty()) {
            showError("没有识别到可翻译的文字。")
            return
        }
        currentItems = items
        hasOverlayContent = true
        ensureOverlayView()
        val view = overlayView
        if (view == null) return
        view.setCompareMode(false)
        overlayView?.setData(bitmap, items)
        applyOverlayTouchability()
        overlayView?.visibility = View.VISIBLE
        showToolbar()
        hideMessage()
        hideMenu()
        bubbleView?.visibility = View.GONE
        overlayShown = true
        QuickTranslateTileService.requestUpdate(applicationContext)
        if (prefs.continuousEnabled) {
            scheduleContinuous(CONTINUOUS_INTERVAL_MS)
        }
    }

    fun showProgress(text: String) {
        if (text.isBlank()) return
        if (overlayShown) return
        showMessage(text, isError = false)
    }

    fun showError(message: String) {
        cancelContinuous()
        showMessage(message, isError = true)
        if (!overlayShown) {
            showBubble()
        }
    }

    fun setOverlayVisible(visible: Boolean) {
        if (visible) {
            if (!hasOverlayContent) return
            overlayView?.visibility = View.VISIBLE
            toolbarView?.visibility = View.VISIBLE
            bubbleView?.visibility = View.GONE
            overlayShown = true
        } else {
            overlayView?.visibility = View.GONE
            toolbarView?.visibility = View.GONE
            overlayShown = false
            showBubble()
        }
        QuickTranslateTileService.requestUpdate(applicationContext)
    }

    fun dismissOverlay() {
        cancelContinuous()
        overlayView?.setCompareMode(false)
        overlayView?.visibility = View.GONE
        toolbarView?.visibility = View.GONE
        hideMessage()
        hideMenu()
        overlayShown = false
        hasOverlayContent = false
        currentItems = emptyList()
        QuickTranslateController.stopCapture(applicationContext)
        showBubble()
        QuickTranslateTileService.requestUpdate(applicationContext)
    }

    fun onFrameSkipped() {
        if (!prefs.continuousEnabled) return
        if (overlayShown) {
            scheduleContinuous(SKIPPED_INTERVAL_MS)
            return
        }
        // prepareForCapture 已把覆盖层隐藏；帧未变化 / 截屏失败时恢复上一帧。
        if (hasOverlayContent) {
            overlayView?.visibility = View.VISIBLE
            toolbarView?.visibility = View.VISIBLE
            bubbleView?.visibility = View.GONE
            overlayShown = true
            scheduleContinuous(SKIPPED_INTERVAL_MS)
        }
    }

    fun onProjectionStopped() {
        cancelContinuous()
        if (overlayShown) {
            showMessage("屏幕捕获已停止，点击悬浮球可重新翻译。", isError = true)
        } else if (messageView == null) {
            showBubble()
        }
    }

    fun onForeignInteraction() {
        if (!prefs.autoHideOnScroll) return
        if (overlayShown) {
            dismissOverlay()
        } else if (menuRoot != null) {
            hideMenu()
        }
    }

    // ------------------------------------------------------------------
    // 悬浮球
    // ------------------------------------------------------------------

    private fun addBubble() {
        if (bubbleView != null) {
            bubbleView?.visibility = View.VISIBLE
            return
        }
        val size = dp(56)
        val screen = screenSize()
        val view = BubbleView(this)
        view.setOnBubbleListener(object : BubbleView.Listener {
            override fun onTap() {
                if (menuRoot != null) {
                    hideMenu()
                    return
                }
                QuickTranslateController.requestCapture(applicationContext, null)
            }

            override fun onLongPress() {
                showBubbleMenu()
            }

            override fun onDrag(dx: Float, dy: Float) {
                val params = bubbleParams ?: return
                val maxX = max(0, screen.first - size)
                val maxY = max(0, screen.second - size)
                params.x = (dragStartX + dx.toInt()).coerceIn(0, maxX)
                params.y = (dragStartY + dy.toInt()).coerceIn(0, maxY)
                updateBubbleLayout()
            }

            override fun onDragEnd() {
                snapBubbleToEdge()
            }

            override fun onDragStart() {
                dragStartX = bubbleParams?.x ?: 0
                dragStartY = bubbleParams?.y ?: 0
            }
        })
        val params = WindowManager.LayoutParams(
            size,
            size,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = max(0, screen.first - size - dp(4))
            y = (screen.second * 0.38f).toInt().coerceIn(0, max(0, screen.second - size))
        }
        bubbleView = view
        bubbleParams = params
        try {
            windowManager.addView(view, params)
        } catch (error: Exception) {
            bubbleView = null
            bubbleParams = null
            QuickTranslateBridge.emitError("overlay_add_failed", "无法显示悬浮球：${error.message}")
        }
    }

    private var dragStartX = 0
    private var dragStartY = 0

    private fun updateBubbleLayout() {
        val view = bubbleView ?: return
        val params = bubbleParams ?: return
        try {
            windowManager.updateViewLayout(view, params)
        } catch (_: Exception) {
            // 窗口已移除时忽略。
        }
    }

    private fun snapBubbleToEdge() {
        val view = bubbleView ?: return
        val params = bubbleParams ?: return
        val size = dp(56)
        val screenWidth = screenSize().first
        val targetX = if (params.x + size / 2 < screenWidth / 2) 0 else max(0, screenWidth - size)
        if (params.x == targetX) return
        val animator = ValueAnimator.ofInt(params.x, targetX).setDuration(180)
        animator.addUpdateListener { animation ->
            params.x = animation.animatedValue as Int
            updateBubbleLayout()
        }
        animator.start()
    }

    private fun showBubble() {
        if (bubbleView == null) {
            addBubble()
        } else {
            bubbleView?.visibility = View.VISIBLE
        }
    }

    private fun showBubbleMenu() {
        if (menuRoot != null) return
        val root = FrameLayout(this)
        val card = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = roundedBackground(Color.argb(238, 32, 32, 32), dp(14).toFloat())
            setPadding(dp(8), dp(6), dp(8), dp(6))
            isClickable = true
            setOnClickListener { /* 消费卡片内空白点击 */ }
        }
        fun addAction(label: String, action: () -> Unit) {
            val row = TextView(this).apply {
                text = label
                setTextColor(Color.WHITE)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
                setPadding(dp(14), dp(11), dp(14), dp(11))
                isClickable = true
                setOnClickListener {
                    hideMenu()
                    action()
                }
            }
            card.addView(row)
        }
        val continuousLabel = if (prefs.continuousEnabled) "连续翻译：开" else "连续翻译：关"
        addAction("翻译屏幕") { QuickTranslateController.requestCapture(applicationContext, null) }
        addAction("框选翻译") { startRegionSelect() }
        addAction(continuousLabel) {
            prefs.continuousEnabled = !prefs.continuousEnabled
            QuickTranslateBridge.emitConfigChange(
                prefs.targetLanguageCode,
                prefs.targetLanguageName,
                prefs.targetLanguageEnglishName,
                prefs.continuousEnabled,
            )
            if (prefs.continuousEnabled) {
                if (overlayShown) {
                    scheduleContinuous(CONTINUOUS_INTERVAL_MS)
                } else if (!QuickTranslateController.hasActiveProjection()) {
                    QuickTranslateController.requestCapture(applicationContext, null)
                }
            } else {
                cancelContinuous()
            }
            Toast.makeText(this,
                if (prefs.continuousEnabled) "连续翻译已开启" else "连续翻译已关闭",
                Toast.LENGTH_SHORT).show()
        }
        addAction("切换语言：${prefs.targetLanguageName}") {
            val next = prefs.cycleTargetLanguage()
            QuickTranslateBridge.emitConfigChange(
                next.first,
                next.second,
                next.third,
                prefs.continuousEnabled,
            )
            Toast.makeText(this, "目标语言：${next.second}", Toast.LENGTH_SHORT).show()
        }
        addAction("关闭悬浮球") {
            stopSelf()
        }
        val cardParams = FrameLayout.LayoutParams(
            FrameLayout.LayoutParams.WRAP_CONTENT,
            FrameLayout.LayoutParams.WRAP_CONTENT,
            Gravity.CENTER,
        )
        root.addView(card, cardParams)
        root.setOnClickListener { hideMenu() }
        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            if (Build.VERSION.SDK_INT >= 30) fitInsetsTypes = 0
        }
        menuRoot = root
        try {
            windowManager.addView(root, params)
        } catch (_: Exception) {
            menuRoot = null
        }
    }

    private fun hideMenu() {
        removeViewSafely(menuRoot)
        menuRoot = null
    }

    // ------------------------------------------------------------------
    // 框选翻译（P1）
    // ------------------------------------------------------------------

    private fun startRegionSelect() {
        if (regionSelectView != null) return
        hideMenu()
        bubbleView?.visibility = View.GONE
        val view = RegionSelectView(this)
        val params = fullScreenOverlayParams(WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE)
        view.setOnRegionListener(object : RegionSelectView.Listener {
            override fun onSelected(rect: Rect?) {
                removeRegionSelect()
                if (rect != null) {
                    QuickTranslateController.requestCapture(applicationContext, rect)
                } else {
                    showBubble()
                }
            }
        })
        regionSelectView = view
        regionSelectParams = params
        try {
            windowManager.addView(view, params)
        } catch (error: Exception) {
            regionSelectView = null
            regionSelectParams = null
            showBubble()
            QuickTranslateBridge.emitError("region_select_failed", "无法启动框选：${error.message}")
        }
    }

    private fun removeRegionSelect() {
        removeViewSafely(regionSelectView)
        regionSelectView = null
        regionSelectParams = null
    }

    // ------------------------------------------------------------------
    // 覆盖层 / 工具栏 / 提示
    // ------------------------------------------------------------------

    private fun ensureOverlayView() {
        if (overlayView != null) return
        val view = OverlayRenderView(this)
        view.listener = object : OverlayRenderView.Listener {
            override fun onDismiss() {
                dismissOverlay()
            }

            override fun onCopyText(text: String) {
                copyToClipboard(text)
            }

            override fun onCompareChanged(comparing: Boolean) {
                updateCompareLabel(comparing)
            }
        }
        val params = fullScreenOverlayParams(
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
        )
        overlayView = view
        overlayParams = params
        try {
            windowManager.addView(view, params)
        } catch (error: Exception) {
            overlayView = null
            overlayParams = null
            QuickTranslateBridge.emitError("overlay_add_failed", "无法显示翻译覆盖层：${error.message}")
            showError("无法显示翻译覆盖层。")
            return
        }
        view.visibility = View.GONE
    }

    private fun applyOverlayTouchability() {
        val view = overlayView ?: return
        val params = overlayParams ?: return
        val baseFlags = WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
            WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS
        params.flags = if (prefs.touchThrough) {
            baseFlags or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
        } else {
            baseFlags
        }
        try {
            windowManager.updateViewLayout(view, params)
        } catch (_: Exception) {
            // ignore
        }
    }

    private fun showToolbar() {
        if (toolbarView == null) {
            val bar = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                background = roundedBackground(Color.argb(235, 28, 28, 28), dp(22).toFloat())
                setPadding(dp(6), dp(4), dp(6), dp(4))
                gravity = Gravity.CENTER_VERTICAL
            }
            compareButton = toolbarButton("对比") {
                val view = overlayView ?: return@toolbarButton
                val next = !view.isComparing()
                view.setCompareMode(next)
                updateCompareLabel(next)
            }
            bar.addView(compareButton)
            bar.addView(toolbarButton("复制") {
                val text = currentItems.joinToString("\n") { it.translatedText }.trim()
                if (text.isNotEmpty()) {
                    copyToClipboard(text)
                } else {
                    Toast.makeText(this, "没有可复制的译文", Toast.LENGTH_SHORT).show()
                }
            })
            bar.addView(toolbarButton("关闭") { dismissOverlay() })
            val params = WindowManager.LayoutParams(
                WindowManager.LayoutParams.WRAP_CONTENT,
                WindowManager.LayoutParams.WRAP_CONTENT,
                WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                    WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
                PixelFormat.TRANSLUCENT,
            ).apply {
                gravity = Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL
                y = dp(36)
            }
            toolbarView = bar
            toolbarParams = params
            try {
                windowManager.addView(bar, params)
            } catch (_: Exception) {
                toolbarView = null
                toolbarParams = null
            }
        }
        updateCompareLabel(overlayView?.isComparing() == true)
        toolbarView?.visibility = View.VISIBLE
    }

    private fun toolbarButton(label: String, action: () -> Unit): TextView {
        return TextView(this).apply {
            text = label
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            setPadding(dp(16), dp(10), dp(16), dp(10))
            isClickable = true
            setOnClickListener { action() }
        }
    }

    private fun updateCompareLabel(comparing: Boolean) {
        compareButton?.text = if (comparing) "显示译文" else "对比"
    }

    private fun showMessage(text: String, isError: Boolean) {
        messageIsError = isError
        val view = messageView ?: TextView(this).apply {
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            gravity = Gravity.CENTER
            setPadding(dp(18), dp(12), dp(18), dp(12))
            maxWidth = dp(300)
            background = roundedBackground(Color.argb(238, 32, 32, 32), dp(14).toFloat())
            setOnClickListener { hideMessage() }
        }.also {
            messageView = it
        }
        val params = messageParams ?: WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.CENTER
            if (Build.VERSION.SDK_INT >= 30) fitInsetsTypes = 0
        }.also {
            messageParams = it
        }
        val baseFlags = WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN
        val desiredFlags = if (isError) baseFlags else baseFlags or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
        view.text = if (isError) "$text\n（点击关闭）" else text
        val attached = view.parent != null
        if (attached) {
            if (params.flags != desiredFlags) {
                params.flags = desiredFlags
                try {
                    windowManager.updateViewLayout(view, params)
                } catch (_: Exception) {
                    // ignore
                }
            }
        } else {
            params.flags = desiredFlags
            try {
                windowManager.addView(view, params)
            } catch (_: Exception) {
                messageView = null
                messageParams = null
            }
        }
    }

    private fun hideMessage() {
        removeViewSafely(messageView)
        messageView = null
        if (!overlayShown && !stopping) {
            showBubble()
        }
    }

    private fun copyToClipboard(text: String) {
        try {
            val manager = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            manager.setPrimaryClip(ClipData.newPlainText("译文", text))
            Toast.makeText(this, "已复制译文", Toast.LENGTH_SHORT).show()
        } catch (_: Exception) {
            Toast.makeText(this, "复制失败", Toast.LENGTH_SHORT).show()
        }
    }

    // ------------------------------------------------------------------
    // 连续模式
    // ------------------------------------------------------------------

    private fun scheduleContinuous(delayMs: Long) {
        cancelContinuous()
        if (!prefs.continuousEnabled) return
        handler.postDelayed(continuousRunnable, delayMs)
    }

    private fun cancelContinuous() {
        handler.removeCallbacks(continuousRunnable)
    }

    // ------------------------------------------------------------------
    // 窗口工具
    // ------------------------------------------------------------------

    private fun fullScreenOverlayParams(flags: Int): WindowManager.LayoutParams {
        return WindowManager.LayoutParams(
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            flags,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            if (Build.VERSION.SDK_INT >= 28) {
                layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
            if (Build.VERSION.SDK_INT >= 30) {
                fitInsetsTypes = 0
                layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
            }
        }
    }

    private fun screenSize(): Pair<Int, Int> {
        return if (Build.VERSION.SDK_INT >= 30) {
            val bounds = windowManager.currentWindowMetrics.bounds
            Pair(bounds.width(), bounds.height())
        } else {
            val metrics = resources.displayMetrics
            Pair(metrics.widthPixels, metrics.heightPixels)
        }
    }

    private fun removeViewSafely(view: View?) {
        if (view == null) return
        if (view.parent == null) return
        try {
            windowManager.removeView(view)
        } catch (_: Exception) {
            // ignore
        }
    }

    private fun dp(value: Int): Int = TypedValue.applyDimension(
        TypedValue.COMPLEX_UNIT_DIP,
        value.toFloat(),
        resources.displayMetrics,
    ).toInt()

    private fun roundedBackground(color: Int, radius: Float): GradientDrawable {
        return GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            setColor(color)
            cornerRadius = radius
        }
    }

    // ------------------------------------------------------------------
    // 前台通知
    // ------------------------------------------------------------------

    private fun createNotificationChannel() {
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val channel = NotificationChannel(
            CHANNEL_ID,
            "屏幕翻译",
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "悬浮球与屏幕翻译覆盖层运行中"
            setShowBadge(false)
        }
        manager.createNotificationChannel(channel)
    }

    private fun startOverlayNotification() {
        val openIntent = Intent(this, ai.ocrframe.vlocr.MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        }
        val openPending = PendingIntent.getActivity(
            this,
            10,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val stopIntent = Intent(this, QuickTranslateOverlayService::class.java).apply {
            action = ACTION_STOP
        }
        val stopPending = PendingIntent.getService(
            this,
            11,
            stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val notification = Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(ai.ocrframe.vlocr.R.drawable.ic_quick_translate)
            .setContentTitle("屏幕翻译")
            .setContentText("悬浮球已开启，点击悬浮球即可翻译当前屏幕")
            .setContentIntent(openPending)
            .addAction(Notification.Action.Builder(
                ai.ocrframe.vlocr.R.drawable.ic_quick_translate, "关闭悬浮球", stopPending).build())
            .setOngoing(true)
            .build()
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(NOTIFICATION_ID, notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    // ------------------------------------------------------------------
    // 悬浮球视图
    // ------------------------------------------------------------------

    private class BubbleView(context: Context) : View(context) {

        interface Listener {
            fun onTap()
            fun onLongPress()
            fun onDrag(dx: Float, dy: Float)
            fun onDragEnd()
            fun onDragStart()
        }

        private var listener: Listener? = null
        private val touchSlop = ViewConfiguration.get(context).scaledTouchSlop
        private val density = resources.displayMetrics.density
        private val shadowPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.argb(70, 0, 0, 0)
            setShadowLayer(6f * density, 0f, 2f * density, Color.argb(70, 0, 0, 0))
        }
        private val circlePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.rgb(31, 111, 235)
        }
        private val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            textAlign = Paint.Align.CENTER
            typeface = android.graphics.Typeface.DEFAULT_BOLD
        }
        private var downRawX = 0f
        private var downRawY = 0f
        private var dragging = false
        private var longPressed = false
        private val longPressRunnable = Runnable {
            if (!dragging && !longPressed) {
                longPressed = true
                listener?.onLongPress()
            }
        }

        init {
            setLayerType(View.LAYER_TYPE_SOFTWARE, null)
            isClickable = true
        }

        fun setOnBubbleListener(value: Listener?) {
            listener = value
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            val radius = min(width, height) / 2f - 4f * density
            val cx = width / 2f
            val cy = height / 2f
            canvas.drawCircle(cx, cy, radius, shadowPaint)
            canvas.drawCircle(cx, cy, radius, circlePaint)
            textPaint.textSize = radius * 0.9f
            val metrics = textPaint.fontMetrics
            val baseline = cy - (metrics.ascent + metrics.descent) / 2f
            canvas.drawText("译", cx, baseline, textPaint)
        }

        override fun onTouchEvent(event: MotionEvent): Boolean {
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downRawX = event.rawX
                    downRawY = event.rawY
                    dragging = false
                    longPressed = false
                    postDelayed(longPressRunnable, 480L)
                    return true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = event.rawX - downRawX
                    val dy = event.rawY - downRawY
                    if (!dragging && (abs(dx) > touchSlop || abs(dy) > touchSlop)) {
                        dragging = true
                        removeCallbacks(longPressRunnable)
                        listener?.onDragStart()
                    }
                    if (dragging) {
                        listener?.onDrag(dx, dy)
                    }
                    return true
                }
                MotionEvent.ACTION_UP -> {
                    removeCallbacks(longPressRunnable)
                    if (dragging) {
                        listener?.onDragEnd()
                    } else if (!longPressed) {
                        performClick()
                        listener?.onTap()
                    }
                    return true
                }
                MotionEvent.ACTION_CANCEL -> {
                    removeCallbacks(longPressRunnable)
                    if (dragging) listener?.onDragEnd()
                    return true
                }
            }
            return super.onTouchEvent(event)
        }

        override fun performClick(): Boolean {
            super.performClick()
            return true
        }
    }

    // ------------------------------------------------------------------
    // 框选视图
    // ------------------------------------------------------------------

    private class RegionSelectView(context: Context) : View(context) {

        interface Listener {
            fun onSelected(rect: Rect?)
        }

        private var listener: Listener? = null
        private val density = resources.displayMetrics.density
        private val dimPaint = Paint().apply { color = Color.argb(110, 0, 0, 0) }
        private val borderPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.rgb(31, 111, 235)
            style = Paint.Style.STROKE
            strokeWidth = 3f * density
        }
        private val hintPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            textSize = 15f * density
            textAlign = Paint.Align.CENTER
        }
        private val hintBackground = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.argb(190, 0, 0, 0)
        }
        private val selection = RectF()
        private var startX = 0f
        private var startY = 0f
        private var dragging = false

        fun setOnRegionListener(value: Listener?) {
            listener = value
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            val width = width.toFloat()
            val height = height.toFloat()
            if (selection.width() > 0f && selection.height() > 0f) {
                canvas.drawRect(0f, 0f, width, selection.top, dimPaint)
                canvas.drawRect(0f, selection.bottom, width, height, dimPaint)
                canvas.drawRect(0f, selection.top, selection.left, selection.bottom, dimPaint)
                canvas.drawRect(selection.right, selection.top, width, selection.bottom, dimPaint)
                canvas.drawRect(selection, borderPaint)
            } else {
                canvas.drawRect(0f, 0f, width, height, dimPaint)
            }
            val hint = "拖动框选要翻译的区域，松手开始"
            val textWidth = hintPaint.measureText(hint)
            val cx = width / 2f
            val cy = 96f * density
            canvas.drawRoundRect(
                RectF(cx - textWidth / 2f - 16f * density, cy - 22f * density,
                    cx + textWidth / 2f + 16f * density, cy + 14f * density),
                12f * density, 12f * density, hintBackground,
            )
            canvas.drawText(hint, cx, cy, hintPaint)
        }

        override fun onTouchEvent(event: MotionEvent): Boolean {
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    startX = event.x.coerceIn(0f, width.toFloat())
                    startY = event.y.coerceIn(0f, height.toFloat())
                    selection.set(startX, startY, startX, startY)
                    dragging = true
                    invalidate()
                    return true
                }
                MotionEvent.ACTION_MOVE -> {
                    if (dragging) {
                        val x = event.x.coerceIn(0f, width.toFloat())
                        val y = event.y.coerceIn(0f, height.toFloat())
                        selection.set(min(startX, x), min(startY, y), max(startX, x), max(startY, y))
                        invalidate()
                    }
                    return true
                }
                MotionEvent.ACTION_UP -> {
                    dragging = false
                    val minSize = 36f * density
                    if (selection.width() >= minSize && selection.height() >= minSize) {
                        listener?.onSelected(Rect(
                            selection.left.toInt(),
                            selection.top.toInt(),
                            selection.right.toInt(),
                            selection.bottom.toInt(),
                        ))
                    } else {
                        listener?.onSelected(null)
                    }
                    return true
                }
                MotionEvent.ACTION_CANCEL -> {
                    dragging = false
                    listener?.onSelected(null)
                    return true
                }
            }
            return super.onTouchEvent(event)
        }
    }
}
