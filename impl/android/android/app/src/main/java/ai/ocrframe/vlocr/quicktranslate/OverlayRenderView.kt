package ai.ocrframe.vlocr.quicktranslate

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.text.Layout
import android.text.StaticLayout
import android.text.TextDirectionHeuristics
import android.text.TextPaint
import android.view.GestureDetector
import android.view.MotionEvent
import android.view.View
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sqrt

/**
 * 全局透明原位覆盖层绘制：
 *   · 背景色：bbox 外扩 2~4px 的边框环带像素中位数；
 *   · 前景色：框内与背景色差最大的像素簇均值；
 *   · 字号：二分搜索不溢出的最大字号，保留对齐与 RTL 方向；
 *   · 只画「背景擦除块 + 译文」，底层当前 App 仍可见（透明覆盖）。
 */
class OverlayRenderView(context: Context) : View(context) {

    interface Listener {
        fun onDismiss()
        fun onCopyText(text: String)
        fun onCompareChanged(comparing: Boolean)
    }

    private data class BlockStyle(val background: Int, val foreground: Int)

    var listener: Listener? = null

    private var bitmap: Bitmap? = null
    private var items: List<QuickOverlayItem> = emptyList()
    private var styles: List<BlockStyle> = emptyList()
    private var compareMode = false
    private var comparingByTouch = false
    private var scaleX = 1f
    private var scaleY = 1f

    private val backgroundPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
    }
    private val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 1.5f
    }

    private val gestureDetector = GestureDetector(context,
        object : GestureDetector.SimpleOnGestureListener() {
            override fun onDown(e: MotionEvent): Boolean = true

            override fun onSingleTapUp(e: MotionEvent): Boolean {
                val hit = itemAt(e.x, e.y)
                if (hit != null) {
                    listener?.onCopyText(hit.translatedText)
                } else {
                    listener?.onDismiss()
                }
                return true
            }

            override fun onLongPress(e: MotionEvent) {
                if (!compareMode) {
                    comparingByTouch = true
                    listener?.onCompareChanged(true)
                }
            }

            override fun onFling(e1: MotionEvent?, e2: MotionEvent, velocityX: Float, velocityY: Float): Boolean {
                if (abs(velocityY) > 1200f || abs(velocityX) > 1400f) {
                    listener?.onDismiss()
                    return true
                }
                return false
            }
        })

    fun setData(bitmap: Bitmap, items: List<QuickOverlayItem>) {
        this.bitmap = bitmap
        this.items = items
        this.styles = computeStyles(bitmap, items)
        invalidate()
    }

    fun updateItems(items: List<QuickOverlayItem>) {
        val current = bitmap ?: return
        this.items = items
        this.styles = computeStyles(current, items)
        invalidate()
    }

    fun setCompareMode(comparing: Boolean) {
        compareMode = comparing
        invalidate()
    }

    fun isComparing(): Boolean = compareMode || comparingByTouch

    private fun computeStyles(bitmap: Bitmap, items: List<QuickOverlayItem>): List<BlockStyle> {
        return items.map { item ->
            val rect = clampedRect(item.bbox, bitmap.width, bitmap.height)
            if (rect.isEmpty) {
                BlockStyle(Color.WHITE, Color.BLACK)
            } else {
                val background = sampleBackground(bitmap, rect)
                val foreground = sampleForeground(bitmap, rect, background)
                BlockStyle(background, foreground)
            }
        }
    }

    private fun clampedRect(rect: RectF, width: Int, height: Int): RectF {
        val left = floor(rect.left).toInt().coerceIn(0, width)
        val top = floor(rect.top).toInt().coerceIn(0, height)
        val right = ceil(rect.right).toInt().coerceIn(0, width)
        val bottom = ceil(rect.bottom).toInt().coerceIn(0, height)
        return RectF(left.toFloat(), top.toFloat(), right.toFloat(), bottom.toFloat())
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        super.onSizeChanged(w, h, oldw, oldh)
        updateScale()
    }

    private fun updateScale() {
        val bmp = bitmap ?: return
        if (bmp.width > 0 && bmp.height > 0 && width > 0 && height > 0) {
            scaleX = width.toFloat() / bmp.width.toFloat()
            scaleY = height.toFloat() / bmp.height.toFloat()
        }
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        if (compareMode || comparingByTouch) return
        val bmp = bitmap ?: return
        if (items.isEmpty() || styles.size != items.size) return
        updateScale()
        for (index in items.indices) {
            val item = items[index]
            val style = styles[index]
            val rect = RectF(item.bbox)
            rect.left *= scaleX
            rect.top *= scaleY
            rect.right *= scaleX
            rect.bottom *= scaleY
            val margin = max(2f, min(4f, min(rect.width(), rect.height()) * 0.05f))
            rect.inset(-margin, -margin)
            val radius = min(max(rect.height() * 0.12f, 2f), 8f)

            backgroundPaint.color = style.background
            canvas.drawRoundRect(rect, radius, radius, backgroundPaint)
            strokePaint.color = Color.argb(110, Color.red(style.background),
                Color.green(style.background), Color.blue(style.background))
            canvas.drawRoundRect(rect, radius, radius, strokePaint)

            drawTextBlock(canvas, item, rect, style.foreground)
        }
    }

    private fun drawTextBlock(canvas: Canvas, item: QuickOverlayItem, rect: RectF, foreground: Int) {
        val paddingX = max(2f, min(6f, rect.width() * 0.03f))
        val paddingY = max(1f, min(4f, rect.height() * 0.06f))
        val innerWidth = rect.width() - paddingX * 2
        val innerHeight = rect.height() - paddingY * 2
        if (innerWidth <= 4f || innerHeight <= 4f) return

        val paint = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
            color = foreground
            typeface = Typeface.DEFAULT
            isSubpixelText = true
        }
        val alignment = when (item.alignment) {
            "center" -> Layout.Alignment.ALIGN_CENTER
            "end" -> Layout.Alignment.ALIGN_OPPOSITE
            else -> Layout.Alignment.ALIGN_NORMAL
        }
        val direction = if (item.direction == "rtl") TextDirectionHeuristics.RTL else TextDirectionHeuristics.LTR

        var low = 6f
        var high = min(max(innerHeight, 8f), 180f)
        var best = 6f
        var iterations = 0
        while (low <= high && iterations < 16) {
            iterations++
            val mid = (low + high) / 2f
            paint.textSize = mid
            if (fits(item.translatedText, paint, innerWidth, innerHeight, alignment, direction)) {
                best = mid
                low = mid + 0.5f
            } else {
                high = mid - 0.5f
            }
        }
        paint.textSize = best
        val layout = buildLayout(item.translatedText, paint, innerWidth.toInt().coerceAtLeast(1), alignment, direction)
        val drawHeight = min(layout.height.toFloat(), innerHeight)

        canvas.save()
        canvas.clipRect(rect)
        if (abs(item.rotationRad) > 0.001f) {
            canvas.translate(rect.centerX(), rect.centerY())
            canvas.rotate(Math.toDegrees(item.rotationRad.toDouble()).toFloat())
            canvas.translate(-innerWidth / 2f, -drawHeight / 2f)
            layout.draw(canvas)
        } else {
            canvas.translate(rect.left + paddingX,
                rect.top + paddingY + max(0f, (innerHeight - drawHeight) / 2f))
            layout.draw(canvas)
        }
        canvas.restore()
    }

    private fun fits(text: String,
                     paint: TextPaint,
                     maxWidth: Float,
                     maxHeight: Float,
                     alignment: Layout.Alignment,
                     direction: android.text.TextDirectionHeuristic): Boolean {
        val layout = buildLayout(text, paint, maxWidth.toInt().coerceAtLeast(1), alignment, direction)
        if (layout.height.toFloat() > maxHeight + 0.5f) return false
        for (line in 0 until layout.lineCount) {
            if (layout.getLineWidth(line) > maxWidth + 1f) return false
        }
        return true
    }

    private fun buildLayout(text: String,
                            paint: TextPaint,
                            width: Int,
                            alignment: Layout.Alignment,
                            direction: android.text.TextDirectionHeuristic): StaticLayout {
        return StaticLayout.Builder.obtain(text, 0, text.length, paint, width)
            .setAlignment(alignment)
            .setTextDirection(direction)
            .setIncludePad(false)
            .setLineSpacing(0f, 1f)
            .setBreakStrategy(Layout.BREAK_STRATEGY_SIMPLE)
            .build()
    }

    private fun sampleBackground(bitmap: Bitmap, rect: RectF): Int {
        val x0 = rect.left.toInt().coerceIn(0, bitmap.width - 1)
        val y0 = rect.top.toInt().coerceIn(0, bitmap.height - 1)
        val x1 = (rect.right.toInt() - 1).coerceIn(0, bitmap.width - 1)
        val y1 = (rect.bottom.toInt() - 1).coerceIn(0, bitmap.height - 1)
        val margin = max(2, min(4, (min(rect.width(), rect.height()) * 0.05f).toInt()))
        val left = max(0, x0 - margin)
        val right = min(bitmap.width - 1, x1 + margin)
        val top = max(0, y0 - margin)
        val bottom = min(bitmap.height - 1, y1 + margin)

        val reds = IntArray(256)
        val greens = IntArray(256)
        val blues = IntArray(256)
        var total = 0
        val span = max(1, ((right - left) + (bottom - top)) / 120)
        fun add(x: Int, y: Int) {
            if (x < 0 || y < 0 || x >= bitmap.width || y >= bitmap.height) return
            val color = bitmap.getPixel(x, y)
            reds[Color.red(color)]++
            greens[Color.green(color)]++
            blues[Color.blue(color)]++
            total++
        }
        var x = left
        while (x <= right) {
            add(x, top)
            add(x, bottom)
            x += span
        }
        var y = top
        while (y <= bottom) {
            add(left, y)
            add(right, y)
            y += span
        }
        if (total == 0) {
            return bitmap.getPixel((x0 + x1) / 2, (y0 + y1) / 2)
        }
        return Color.rgb(median(reds, total), median(greens, total), median(blues, total))
    }

    private fun median(histogram: IntArray, total: Int): Int {
        val target = total / 2
        var accumulated = 0
        for (value in 0 until 256) {
            accumulated += histogram[value]
            if (accumulated > target) return value
        }
        return 255
    }

    private fun sampleForeground(bitmap: Bitmap, rect: RectF, background: Int): Int {
        val bgR = Color.red(background).toDouble()
        val bgG = Color.green(background).toDouble()
        val bgB = Color.blue(background).toDouble()
        val x0 = rect.left.toInt().coerceIn(0, bitmap.width - 1)
        val y0 = rect.top.toInt().coerceIn(0, bitmap.height - 1)
        val x1 = (rect.right.toInt() - 1).coerceIn(0, bitmap.width - 1)
        val y1 = (rect.bottom.toInt() - 1).coerceIn(0, bitmap.height - 1)
        val area = (x1 - x0 + 1) * (y1 - y0 + 1)
        val step = max(1, sqrt(area / 1500.0).toInt())
        val samples = ArrayList<FloatArray>(1600)
        var y = y0
        while (y <= y1) {
            var x = x0
            while (x <= x1) {
                val color = bitmap.getPixel(x, y)
                val dr = Color.red(color) - bgR
                val dg = Color.green(color) - bgG
                val db = Color.blue(color) - bgB
                samples.add(floatArrayOf((dr * dr + dg * dg + db * db).toFloat(),
                    Color.red(color).toFloat(), Color.green(color).toFloat(), Color.blue(color).toFloat()))
                x += step
            }
            y += step
        }
        if (samples.isEmpty()) return fallbackForeground(background)
        val maxDistance = samples.maxOf { it[0] }
        if (maxDistance < 18f * 18f) return fallbackForeground(background)
        samples.sortByDescending { it[0] }
        val take = max(1, min(samples.size, samples.size / 6))
        var sumR = 0f
        var sumG = 0f
        var sumB = 0f
        for (index in 0 until take) {
            sumR += samples[index][1]
            sumG += samples[index][2]
            sumB += samples[index][3]
        }
        return Color.rgb((sumR / take).toInt().coerceIn(0, 255),
            (sumG / take).toInt().coerceIn(0, 255),
            (sumB / take).toInt().coerceIn(0, 255))
    }

    private fun fallbackForeground(background: Int): Int {
        val luminance = (0.299 * Color.red(background) + 0.587 * Color.green(background) +
            0.114 * Color.blue(background)) / 255.0
        return if (luminance < 0.5) Color.WHITE else Color.BLACK
    }

    private fun itemAt(viewX: Float, viewY: Float): QuickOverlayItem? {
        if (scaleX <= 0f || scaleY <= 0f) return null
        val bx = viewX / scaleX
        val by = viewY / scaleY
        return items.firstOrNull { it.bbox.contains(bx, by) }
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        val handled = gestureDetector.onTouchEvent(event)
        if (event.action == MotionEvent.ACTION_UP || event.action == MotionEvent.ACTION_CANCEL) {
            if (comparingByTouch) {
                comparingByTouch = false
                listener?.onCompareChanged(false)
            }
        }
        return handled || true
    }
}
