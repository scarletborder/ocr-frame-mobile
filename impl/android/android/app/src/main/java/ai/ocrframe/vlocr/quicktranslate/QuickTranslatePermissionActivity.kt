package ai.ocrframe.vlocr.quicktranslate

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.graphics.Rect
import android.media.projection.MediaProjectionManager
import android.os.Bundle

/**
 * 透明授权页：悬浮球/磁贴从 Service 触发时，由它调起系统 MediaProjection 授权弹窗，
 * 把 resultCode + data 交给前台 CaptureService。
 * Android 14+ 的授权 token 单次有效，每次触发都重新走这里。
 */
class QuickTranslatePermissionActivity : Activity() {

    companion object {
        const val EXTRA_REGION = "region"
        private const val REQUEST_CAPTURE = 3201
    }

    private var region: Rect? = null
    private var requested = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        region = intent?.getParcelableExtra(EXTRA_REGION)
        if (savedInstanceState == null) requestCapture()
    }

    private fun requestCapture() {
        if (requested) return
        requested = true
        try {
            val manager = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
            @Suppress("DEPRECATION")
            startActivityForResult(manager.createScreenCaptureIntent(), REQUEST_CAPTURE)
        } catch (error: Exception) {
            QuickTranslateBridge.emitError("projection_unavailable", "系统不支持屏幕捕获：${error.message}")
            QuickTranslateOverlayService.instance?.showError("系统不支持屏幕捕获。")
            finish()
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQUEST_CAPTURE) return
        if (resultCode == RESULT_OK && data != null) {
            QuickTranslateController.onProjectionResult(applicationContext, resultCode, data, region)
        } else {
            QuickTranslateBridge.emitError("permission_denied", "已取消屏幕录制授权。")
            QuickTranslateOverlayService.instance?.showError("已取消屏幕录制授权。")
        }
        finish()
        overridePendingTransition(0, 0)
    }
}
