package ai.ocrframe.vlocr.quicktranslate

import android.content.Context
import android.content.SharedPreferences

/**
 * 屏幕翻译配置：由 Flutter 通过 MethodChannel 同步目标语言与开关，
 * 原生悬浮球 / 磁贴 / 覆盖层读取同一份配置。
 */
class QuickTranslatePrefs(context: Context) {

    private val prefs: SharedPreferences =
        context.applicationContext.getSharedPreferences("quick_translate", Context.MODE_PRIVATE)

    var targetLanguageCode: String
        get() = prefs.getString(KEY_TARGET_CODE, "zh") ?: "zh"
        set(value) = prefs.edit().putString(KEY_TARGET_CODE, value).apply()

    var targetLanguageName: String
        get() = prefs.getString(KEY_TARGET_NAME, "中文") ?: "中文"
        set(value) = prefs.edit().putString(KEY_TARGET_NAME, value).apply()

    var targetLanguageEnglishName: String
        get() = prefs.getString(KEY_TARGET_ENGLISH, "Chinese") ?: "Chinese"
        set(value) = prefs.edit().putString(KEY_TARGET_ENGLISH, value).apply()

    var continuousEnabled: Boolean
        get() = prefs.getBoolean(KEY_CONTINUOUS, false)
        set(value) = prefs.edit().putBoolean(KEY_CONTINUOUS, value).apply()

    var autoHideOnScroll: Boolean
        get() = prefs.getBoolean(KEY_AUTO_HIDE, true)
        set(value) = prefs.edit().putBoolean(KEY_AUTO_HIDE, value).apply()

    var touchThrough: Boolean
        get() = prefs.getBoolean(KEY_TOUCH_THROUGH, false)
        set(value) = prefs.edit().putBoolean(KEY_TOUCH_THROUGH, value).apply()

    var useAccessibility: Boolean
        get() = prefs.getBoolean(KEY_USE_ACCESSIBILITY, false)
        set(value) = prefs.edit().putBoolean(KEY_USE_ACCESSIBILITY, value).apply()

    var volumeKeyEnabled: Boolean
        get() = prefs.getBoolean(KEY_VOLUME_KEY, false)
        set(value) = prefs.edit().putBoolean(KEY_VOLUME_KEY, value).apply()

    fun updateTarget(code: String, name: String, englishName: String) {
        prefs.edit()
            .putString(KEY_TARGET_CODE, code)
            .putString(KEY_TARGET_NAME, name)
            .putString(KEY_TARGET_ENGLISH, englishName)
            .apply()
    }

    /** 悬浮球长按菜单里循环切换的常用目标语言。 */
    fun cycleTargetLanguage(): Triple<String, String, String> {
        val current = targetLanguageCode
        val index = COMMON_LANGUAGES.indexOfFirst { it.first == current }
        val next = COMMON_LANGUAGES[(index + 1).mod(COMMON_LANGUAGES.size)]
        updateTarget(next.first, next.second, next.third)
        return next
    }

    companion object {
        private const val KEY_TARGET_CODE = "target_code"
        private const val KEY_TARGET_NAME = "target_name"
        private const val KEY_TARGET_ENGLISH = "target_english"
        private const val KEY_CONTINUOUS = "continuous"
        private const val KEY_AUTO_HIDE = "auto_hide"
        private const val KEY_TOUCH_THROUGH = "touch_through"
        private const val KEY_USE_ACCESSIBILITY = "use_accessibility"
        private const val KEY_VOLUME_KEY = "volume_key"

        /** code, 中文名, 英文名（写进翻译提示词）。 */
        val COMMON_LANGUAGES = listOf(
            Triple("zh", "中文", "Chinese"),
            Triple("en", "英语", "English"),
            Triple("ja", "日语", "Japanese"),
            Triple("ko", "韩语", "Korean"),
            Triple("ar", "阿拉伯语", "Arabic"),
            Triple("fa", "波斯语", "Persian"),
            Triple("fr", "法语", "French"),
            Triple("de", "德语", "German"),
            Triple("es", "西班牙语", "Spanish"),
            Triple("ru", "俄语", "Russian"),
        )
    }
}
