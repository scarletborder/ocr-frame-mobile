package ai.ocrframe.vlocr.quicktranslate

import android.Manifest
import android.accessibilityservice.AccessibilityServiceInfo
import android.app.Activity
import android.app.NotificationManager
import android.app.StatusBarManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Rect
import android.graphics.drawable.Icon
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.view.accessibility.AccessibilityManager
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Flutter ↔ 原生桥接：
 *   · MethodChannel：Dart 调原生（同步配置、权限、启动悬浮球、回传译文项等）；
 *   · EventChannel：原生 → Dart（截图路径、目标语言变更、错误事件）。
 */
object QuickTranslateBridge {

    private const val METHOD_CHANNEL = "ai.ocrframe.vlocr/quick_translate"
    private const val EVENT_CHANNEL = "ai.ocrframe.vlocr/quick_translate_events"

    private val mainHandler = Handler(Looper.getMainLooper())
    private var attachedEngine: FlutterEngine? = null
    private var eventSink: EventChannel.EventSink? = null
    private val pendingEvents = ArrayDeque<Map<String, Any?>>()

    @Volatile
    var activityProvider: (() -> Activity?)? = null

    fun attachActivity(activity: Activity) {
        activityProvider = { activity }
    }

    fun detachActivity(activity: Activity) {
        if (activityProvider?.invoke() === activity) {
            activityProvider = null
        }
    }

    fun attach(context: Context, engine: FlutterEngine) {
        if (attachedEngine === engine) return
        attachedEngine = engine
        val appContext = context.applicationContext
        val messenger = engine.dartExecutor.binaryMessenger

        MethodChannel(messenger, METHOD_CHANNEL).setMethodCallHandler { call, result ->
            handleMethod(appContext, call, result)
        }
        EventChannel(messenger, EVENT_CHANNEL).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                eventSink = events
                val queued = pendingEvents.toList()
                pendingEvents.clear()
                queued.forEach { events?.success(it) }
            }

            override fun onCancel(arguments: Any?) {
                eventSink = null
            }
        })
    }

    fun emit(event: Map<String, Any?>) {
        mainHandler.post {
            val sink = eventSink
            if (sink == null) {
                if (pendingEvents.size > 16) pendingEvents.removeFirst()
                pendingEvents.addLast(event)
            } else {
                sink.success(event)
            }
        }
    }

    fun emitCapture(path: String, width: Int, height: Int, region: Rect?, requestId: String) {
        emit(mapOf(
            "type" to "capture",
            "path" to path,
            "width" to width,
            "height" to height,
            "region" to region?.let { listOf(it.left, it.top, it.right, it.bottom) },
            "requestId" to requestId,
        ))
    }

    fun emitError(code: String, message: String) {
        emit(mapOf("type" to "error", "code" to code, "message" to message))
    }

    fun emitConfigChange(code: String, name: String, englishName: String,
                         continuousEnabled: Boolean? = null) {
        val payload = mutableMapOf<String, Any?>(
            "type" to "config",
            "code" to code,
            "name" to name,
            "englishName" to englishName,
        )
        if (continuousEnabled != null) {
            payload["continuousEnabled"] = continuousEnabled
        }
        emit(payload)
    }

    fun openQuickControl(context: Context) {
        val intent = Intent(context, ai.ocrframe.vlocr.MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            putExtra("quick_control_open", true)
        }
        context.startActivity(intent)
    }

    private fun handleMethod(context: Context, call: MethodCall, result: MethodChannel.Result) {
        val prefs = QuickTranslatePrefs(context)
        when (call.method) {
            "syncConfig" -> {
                val code = call.argument<String>("targetLanguageCode") ?: prefs.targetLanguageCode
                val name = call.argument<String>("targetLanguageName") ?: prefs.targetLanguageName
                val english = call.argument<String>("targetLanguageEnglishName") ?: prefs.targetLanguageEnglishName
                prefs.updateTarget(code, name, english)
                call.argument<Boolean>("continuousEnabled")?.let { prefs.continuousEnabled = it }
                call.argument<Boolean>("autoHideOnScroll")?.let { prefs.autoHideOnScroll = it }
                call.argument<Boolean>("touchThrough")?.let { prefs.touchThrough = it }
                call.argument<Boolean>("useAccessibility")?.let { prefs.useAccessibility = it }
                call.argument<Boolean>("volumeKeyEnabled")?.let { prefs.volumeKeyEnabled = it }
                result.success(null)
            }
            "getConfig" -> result.success(configMap(prefs))
            "getPermissionStatus" -> result.success(permissionMap(context))
            "openOverlaySettings" -> {
                val intent = Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                    Uri.parse("package:${context.packageName}")).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                try {
                    context.startActivity(intent)
                    result.success(true)
                } catch (error: Exception) {
                    result.success(false)
                }
            }
            "openAppSettings" -> {
                val intent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.parse("package:${context.packageName}")).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                try {
                    context.startActivity(intent)
                    result.success(true)
                } catch (error: Exception) {
                    result.success(false)
                }
            }
            "requestNotificationPermission" -> {
                if (Build.VERSION.SDK_INT >= 33) {
                    val activity = activityProvider?.invoke()
                    if (activity != null) {
                        activity.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 4101)
                        result.success(true)
                    } else {
                        result.success(false)
                    }
                } else {
                    // Android 12 及以下没有运行时通知权限，只能到应用设置里修改。
                    result.success(false)
                }
            }
            "addQuickSettingsTile" -> addQuickSettingsTile(context, result)
            "startBubble" -> {
                if (!Settings.canDrawOverlays(context)) {
                    result.success(false)
                    return
                }
                val intent = Intent(context, QuickTranslateOverlayService::class.java)
                if (Build.VERSION.SDK_INT >= 26) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
                result.success(true)
            }
            "stopBubble" -> {
                context.stopService(Intent(context, QuickTranslateOverlayService::class.java))
                result.success(true)
            }
            "triggerCapture" -> {
                QuickTranslateController.requestCapture(context, null)
                result.success(true)
            }
            "dismissOverlay" -> {
                QuickTranslateOverlayService.instance?.dismissOverlay()
                result.success(true)
            }
            "openAccessibilitySettings" -> {
                try {
                    context.startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).apply {
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    })
                    result.success(true)
                } catch (error: Exception) {
                    result.success(false)
                }
            }
            "isAccessibilityEnabled" -> result.success(isAccessibilityServiceEnabled(context))
            "showOverlay" -> {
                val requestId = call.argument<String>("requestId") ?: ""
                val rawItems = call.argument<List<*>>("items") ?: emptyList<Any?>()
                val items = QuickOverlayItemParser.parse(rawItems)
                QuickTranslateOverlayService.instance?.showOverlay(requestId, items)
                result.success(true)
            }
            "showOverlayError" -> {
                val message = call.argument<String>("message") ?: "屏幕翻译失败。"
                QuickTranslateOverlayService.instance?.showError(message)
                result.success(true)
            }
            "updateProgress" -> {
                val text = call.argument<String>("text") ?: ""
                QuickTranslateOverlayService.instance?.showProgress(text)
                result.success(true)
            }
            "setOverlayVisible" -> {
                val visible = call.argument<Boolean>("visible") ?: true
                QuickTranslateOverlayService.instance?.setOverlayVisible(visible)
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    private fun configMap(prefs: QuickTranslatePrefs): Map<String, Any?> = mapOf(
        "targetLanguageCode" to prefs.targetLanguageCode,
        "targetLanguageName" to prefs.targetLanguageName,
        "targetLanguageEnglishName" to prefs.targetLanguageEnglishName,
        "continuousEnabled" to prefs.continuousEnabled,
        "autoHideOnScroll" to prefs.autoHideOnScroll,
        "touchThrough" to prefs.touchThrough,
        "useAccessibility" to prefs.useAccessibility,
        "volumeKeyEnabled" to prefs.volumeKeyEnabled,
    )

    private fun permissionMap(context: Context): Map<String, Any?> {
        val notifications = if (Build.VERSION.SDK_INT >= 33) {
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        } else {
            val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            manager.areNotificationsEnabled()
        }
        return mapOf(
            "overlay" to Settings.canDrawOverlays(context),
            "notifications" to notifications,
            "accessibility" to isAccessibilityServiceEnabled(context),
            "accessibilitySupported" to (Build.VERSION.SDK_INT >= 30),
            "tileSupported" to (Build.VERSION.SDK_INT >= 33),
            "bubbleRunning" to (QuickTranslateOverlayService.instance != null),
            "overlayVisible" to (QuickTranslateOverlayService.instance?.isOverlayVisible() == true),
            "captureActive" to QuickTranslateCaptureService.isActive(),
        )
    }

    private fun addQuickSettingsTile(context: Context, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < 33) {
            result.success(false)
            return
        }
        try {
            val manager = context.getSystemService(Context.STATUS_BAR_SERVICE) as StatusBarManager
            val component = ComponentName(context, QuickTranslateTileService::class.java)
            manager.requestAddTileService(
                component,
                "屏幕翻译",
                Icon.createWithResource(context, ai.ocrframe.vlocr.R.drawable.ic_quick_translate),
                context.mainExecutor,
            ) { code ->
                val added = code == StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_ADDED ||
                    code == StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_ALREADY_ADDED
                mainHandler.post { result.success(added) }
            }
        } catch (error: Exception) {
            result.success(false)
        }
    }

    fun isAccessibilityServiceEnabled(context: Context): Boolean {
        val expected = ComponentName(context, QuickTranslateAccessibilityService::class.java)
        val manager = context.getSystemService(Context.ACCESSIBILITY_SERVICE) as? AccessibilityManager
        val enabled = manager?.getEnabledAccessibilityServiceList(AccessibilityServiceInfo.FEEDBACK_ALL_MASK)
        if (enabled != null) {
            for (info in enabled) {
                val serviceInfo = info.resolveInfo.serviceInfo
                if (serviceInfo.packageName == expected.packageName &&
                    serviceInfo.name == expected.className) {
                    return true
                }
            }
        }
        val raw = Settings.Secure.getString(context.contentResolver,
            Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES) ?: return false
        return raw.split(':').any {
            val component = ComponentName.unflattenFromString(it)
            component != null && component.packageName == expected.packageName &&
                component.className == expected.className
        }
    }
}
