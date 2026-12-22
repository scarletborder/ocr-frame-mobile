package ai.ocrframe.vlocr.quicktranslate

import android.graphics.RectF

data class QuickOverlayItem(
    val id: String,
    val bbox: RectF,
    val originalText: String,
    val translatedText: String,
    val direction: String,
    val alignment: String,
    val rotationRad: Float,
)

object QuickOverlayItemParser {

    fun parse(raw: List<*>): List<QuickOverlayItem> {
        val items = ArrayList<QuickOverlayItem>(raw.size)
        for (value in raw) {
            val map = value as? Map<*, *> ?: continue
            val bboxRaw = map["bbox"] as? List<*> ?: continue
            if (bboxRaw.size < 4) continue
            val x = (bboxRaw[0] as? Number)?.toFloat() ?: continue
            val y = (bboxRaw[1] as? Number)?.toFloat() ?: continue
            val w = (bboxRaw[2] as? Number)?.toFloat() ?: continue
            val h = (bboxRaw[3] as? Number)?.toFloat() ?: continue
            val text = (map["translatedText"] as? String)?.trim().orEmpty()
            if (text.isEmpty()) continue
            items.add(
                QuickOverlayItem(
                    id = (map["id"] as? String) ?: "item-${items.size}",
                    bbox = RectF(x, y, x + w, y + h),
                    originalText = (map["originalText"] as? String) ?: "",
                    translatedText = text,
                    direction = (map["direction"] as? String) ?: "ltr",
                    alignment = (map["alignment"] as? String) ?: "start",
                    rotationRad = (map["rotationRad"] as? Number)?.toFloat() ?: 0f,
                )
            )
        }
        return items
    }
}
