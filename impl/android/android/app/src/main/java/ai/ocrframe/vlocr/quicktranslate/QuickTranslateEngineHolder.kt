package ai.ocrframe.vlocr.quicktranslate

import android.content.Context
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugins.GeneratedPluginRegistrant

/**
 * 单一常驻 FlutterEngine：MainActivity 与悬浮球 / 磁贴触发的后台翻译共用同一份引擎与 Dart 状态，
 * 不拉起第二个重型 FlutterEngine。Activity 销毁时也不销毁引擎（shouldDestroyEngineWithHost=false），
 * 保证离开 App 后悬浮球触发仍能把截图交给 Dart 管线。
 */
object QuickTranslateEngineHolder {

    @Volatile
    private var engine: FlutterEngine? = null

    fun getOrCreate(context: Context): FlutterEngine {
        engine?.let { return it }
        synchronized(this) {
            engine?.let { return it }
            val appContext = context.applicationContext
            val created = FlutterEngine(appContext)
            GeneratedPluginRegistrant.registerWith(created)
            created.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint.createDefault()
            )
            QuickTranslateBridge.attach(appContext, created)
            engine = created
            return created
        }
    }

    fun existing(): FlutterEngine? = engine
}
