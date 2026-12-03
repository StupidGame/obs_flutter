package io.github.stupidgame.obs_flutter

import android.content.Context
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.text.TextUtils
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowInsets
import android.view.WindowManager
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import kotlin.math.roundToInt

internal class ScreenStudioOverlay(
    private val context: Context,
    private val onAction: (String) -> Unit,
) {
    private val windows = context.getSystemService(WindowManager::class.java)
    private val background = 0xF0192428.toInt()
    private val accent = 0xFF83EFC9.toInt()
    private val info = label(12, Color.WHITE, 2)
    private val stream = button("配信開始", "stream")
    private val record = button("録画開始", "record")
    private val mic = button("マイク", "mute")
    private val chatStatus = label(12, accent, 2)
    private val comments = List(4) { label(12, Color.WHITE, 2) }
    private val layout = WindowManager.LayoutParams(
        dp(316).coerceAtMost(availableWidth() - dp(12)).coerceAtLeast(dp(172)),
        WindowManager.LayoutParams.WRAP_CONTENT,
        WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
        WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL,
        PixelFormat.TRANSLUCENT,
    ).apply {
        gravity = Gravity.TOP or Gravity.LEFT
        x = dp(8)
        y = dp(56)
    }
    private val root = LinearLayout(context).apply {
        orientation = LinearLayout.VERTICAL
        setPadding(dp(8), dp(4), dp(8), dp(8))
        elevation = dp(6).toFloat()
        background = GradientDrawable().apply {
            setColor(this@ScreenStudioOverlay.background)
            cornerRadius = dp(12).toFloat()
            setStroke(dp(1), 0xFF33444A.toInt())
        }
        addView(LinearLayout(context).apply {
            gravity = Gravity.CENTER_VERTICAL
            addView(label(13, accent, 1).apply {
                text = "OBS Flutter"
                setTypeface(typeface, Typeface.BOLD)
                minHeight = dp(42)
                gravity = Gravity.CENTER_VERTICAL
                contentDescription = "OBS Flutter 操作パネル。ドラッグで移動"
                setOnTouchListener(::dragPanel)
            }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
            addView(button("開く", "open"))
            addView(button("閉じる", "close"))
        })
        addView(info)
        addView(LinearLayout(context).apply {
            for (item in listOf(stream, record, mic)) {
                addView(item, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
            }
        })
        addView(chatStatus)
        for (comment in comments) addView(comment)
    }
    private var dragX = 0f
    private var dragY = 0f
    private var startX = 0
    private var startY = 0
    private var added = false

    fun show(visible: Boolean) {
        setVisible(visible)
        if (!added) {
            windows.addView(root, layout)
            added = true
        }
    }

    fun setVisible(visible: Boolean) {
        root.visibility = if (visible) View.VISIBLE else View.GONE
    }

    fun close() {
        if (added) {
            added = false
            runCatching { windows.removeViewImmediate(root) }
        }
    }

    fun update(state: Map<*, *>) {
        val streamState = state["stream"] as? String ?: "idle"
        val recording = state["recording"] == true
        val muted = state["muted"] == true
        val busy = state["busy"] == true
        val canStartStream = state["canStartStream"] == true
        val status = buildList {
            if (streamState == "live") add("LIVE")
            if (streamState == "connecting") add("配信に接続中")
            if (streamState == "stopping") add("配信を停止中")
            if (recording) add("録画中")
            if (muted) add("ミュート")
        }.joinToString("  ·  ").ifEmpty { "画面共有中" }
        info.showText((state["notice"] as? String)?.takeIf { it.isNotBlank() } ?: status)
        stream.text = when {
            streamState == "stopping" -> "停止中"
            streamState != "idle" -> "配信停止"
            canStartStream -> "配信開始"
            else -> "配信設定"
        }
        stream.isEnabled = !busy && streamState != "stopping"
        stream.setOnClickListener {
            onAction(if (streamState == "idle" && !canStartStream) "open" else "stream")
        }
        record.text = if (recording) "録画停止" else "録画開始"
        mic.text = if (muted) "ミュート解除" else "ミュート"
        record.isEnabled = !busy
        mic.isEnabled = !busy

        chatStatus.showText(state["chatStatus"] as? String)
        val messages = state["messages"] as? List<*>
        comments.forEachIndexed { index, view -> view.showText(messages?.getOrNull(index) as? String) }
    }

    private fun TextView.showText(value: String?) {
        text = value
        visibility = if (value.isNullOrBlank()) View.GONE else View.VISIBLE
    }

    private fun label(size: Int, color: Int, lines: Int) = TextView(context).apply {
        textSize = size.toFloat()
        setTextColor(color)
        maxLines = lines
        ellipsize = TextUtils.TruncateAt.END
        setPadding(dp(4), dp(2), dp(4), dp(2))
    }

    private fun button(label: String, action: String) = Button(
        context, null, android.R.attr.borderlessButtonStyle,
    ).apply {
        text = label
        textSize = 12f
        isAllCaps = false
        minWidth = dp(44)
        minimumWidth = dp(44)
        minHeight = dp(44)
        minimumHeight = dp(44)
        setPadding(dp(3), 0, dp(3), 0)
        setTextColor(accent)
        setOnClickListener { onAction(action) }
    }

    private fun dragPanel(view: View, event: MotionEvent): Boolean {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                dragX = event.rawX
                dragY = event.rawY
                startX = layout.x
                startY = layout.y
            }
            MotionEvent.ACTION_MOVE -> {
                layout.x = (startX + (event.rawX - dragX).roundToInt())
                    .coerceIn(0, (availableWidth() - root.width).coerceAtLeast(0))
                layout.y = (startY + (event.rawY - dragY).roundToInt())
                    .coerceIn(0, (availableHeight() - root.height).coerceAtLeast(0))
                if (added) windows.updateViewLayout(root, layout)
            }
            MotionEvent.ACTION_UP -> view.performClick()
        }
        return true
    }

    private fun availableWidth(): Int = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
        val metrics = windows.maximumWindowMetrics
        val insets = metrics.windowInsets.getInsetsIgnoringVisibility(WindowInsets.Type.systemBars())
        metrics.bounds.width() - insets.left - insets.right
    } else {
        context.resources.displayMetrics.widthPixels
    }

    private fun availableHeight(): Int = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
        val metrics = windows.maximumWindowMetrics
        val insets = metrics.windowInsets.getInsetsIgnoringVisibility(WindowInsets.Type.systemBars())
        metrics.bounds.height() - insets.top - insets.bottom
    } else {
        context.resources.displayMetrics.heightPixels
    }

    private fun dp(value: Int): Int = (value * context.resources.displayMetrics.density).roundToInt()
}
