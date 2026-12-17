package com.n1g31.z3nf113

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.text.SpannableStringBuilder
import android.text.Spanned
import android.text.style.ForegroundColorSpan
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * Desktop lyrics floating window management service
 *
 * Use [WindowManager] to display a single-line lyrics floating window at the system level,
 * Supports word-by-word highlighting (SpannableStringBuilder), dragging to adjust position,
 * Drag the lower right corner to resize the window and click to switch play/pause.
 *
 * Must be obtained through [checkOverlayPermission] / [requestOverlayPermission] before use
 * [Settings.canDrawOverlays] permissions (i.e. SYSTEM_ALERT_WINDOW).
 */
object DesktopLyricService {

    private const val TAG = "DesktopLyricService"

    /** MethodChannel name, registered in MainActivity */
    const val CHANNEL = "com.n1g31.z3nf113/desktop_lyric"

    private var windowManager: WindowManager? = null
    private var rootView: FrameLayout? = null
    private var container: LinearLayout? = null
    private var lyricTextView: TextView? = null
    private var resizeHandle: View? = null
    private var layoutParams: WindowManager.LayoutParams? = null

    /** Whether the floating window is currently displayed */
    private var isShowing = false

    /** Initial position of floating window */
    private var initX = 0
    private var initY = 200

    /** Current window width (px), can be dragged and scaled by the user */
    private var windowWidthPx: Int = 0

    /** Current text size (sp), scaled proportionally with window width */
    private var textSizeSp: Float = 16f

    /** Default min/max text size */
    private val minTextSizeSp = 12f
    private val maxTextSizeSp = 36f

    /** Default window width (ratio of screen width) */
    private val defaultWidthRatio = 0.85f

    /** MethodChannel reference, used to send click events on the floating window back to Flutter */
    private var channel: MethodChannel? = null

    /** Holds Activity reference for permission requests and WindowManager operations */
    private var hostActivity: Activity? = null

    /** Current highlight color (sung part) */
    private var highlightColor = 0xFFFF8800.toInt()

    /** Current normal color (unsung part) */
    private var normalColor = 0xCCFFFFFF.toInt()

    /** "Failed to display floating window" Toast template (`%s` is replaced by exception information). Passed in by Dart side-clicking the in-app language,
     * Fall back to Chinese when you can't get it - to prevent the user-visible copy here from being written in a single language. */
    private var overlayErrorTemplate: String = "Failed to display floating window: %s"

    /** Current lyrics text */
    private var currentText: String = ""

    /** Number of characters currently highlighted (highlighted character by character) */
    private var currentHighlightLen: Int = 0

    /**
     * Called in [MainActivity.configureFlutterEngine], register all methods.
     */
    fun register(activity: Activity, messenger: BinaryMessenger) {
        hostActivity = activity
        val ch = MethodChannel(messenger, CHANNEL)
        channel = ch
        ch.setMethodCallHandler { call, rawResult ->
            val result = rawResult.replyOnce()
            when (call.method) {
                "checkPermission" -> result.success(checkOverlayPermission(activity))
                "requestPermission" -> {
                    requestOverlayPermission(activity)
                    result.success(true)
                }
                "show" -> {
                    val text = call.argument<String>("text") ?: ""
                    val x = (call.argument<Number>("x")?.toInt()) ?: 0
                    val y = (call.argument<Number>("y")?.toInt()) ?: 200
                    (call.argument<Number>("highlightColor")?.toInt())?.let { highlightColor = it }
                    (call.argument<Number>("normalColor")?.toInt())?.let { normalColor = it }
                    call.argument<String>("errorTemplate")?.let { overlayErrorTemplate = it }
                    initX = x
                    initY = y
                    show(activity, text)
                    result.success(true)
                }
                "hide" -> {
                    hide()
                    result.success(true)
                }
                "updateLyric" -> {
                    val text = call.argument<String>("text") ?: ""
                    val highlightLen = (call.argument<Number>("highlightLen")?.toInt()) ?: 0
                    (call.argument<Number>("highlightColor")?.toInt())?.let { highlightColor = it }
                    (call.argument<Number>("normalColor")?.toInt())?.let { normalColor = it }
                    updateLyric(text, highlightLen)
                    result.success(true)
                }
                "isShowing" -> result.success(isShowing)
                "setPosition" -> {
                    val x = (call.argument<Number>("x")?.toInt()) ?: 0
                    val y = (call.argument<Number>("y")?.toInt()) ?: 200
                    initX = x
                    initY = y
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }

    /** Called in MainActivity.onDestroy to clean up references */
    fun unregister() {
        hide()
        hostActivity = null
        channel = null
    }

    // ─── Permission related ─────────────────────────────────────────────────────

    /** Have you obtained the floating window permission? */
    fun checkOverlayPermission(context: Context): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            Settings.canDrawOverlays(context)
        } else {
            true
        }
    }

    /** Jump to the system "Show on top of other applications" settings page */
    fun requestOverlayPermission(activity: Activity) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            if (!Settings.canDrawOverlays(activity)) {
                val intent = Intent(
                    Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                    Uri.parse("package:${activity.packageName}")
                )
                intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                activity.startActivity(intent)
                // The prompt has been displayed by the Flutter side through L10n, and the native layer no longer pops up the hard-coded Toast.
            }
        }
    }

    // ─── Show/hide floating window ───────────────────────────────────────────

    /** Show floating window. Only updates the text if it is already displayed. */
    @Synchronized
    fun show(context: Context, text: String) {
        if (isShowing) {
            updateLyric(text, 0)
            return
        }
        // Defense: Clean up the old View that may remain (when the rootView is still not null after system detach)
        if (rootView != null) {
            try {
                rootView?.let { windowManager?.removeView(it) }
            } catch (_: Exception) {
            }
            rootView = null
            container = null
            lyricTextView = null
            resizeHandle = null
            layoutParams = null
        }
        if (!checkOverlayPermission(context)) {
            // Permission prompts are uniformly handled by Flutter side through L10n
            return
        }

        currentText = text
        currentHighlightLen = 0

        windowManager = context.getSystemService(Context.WINDOW_SERVICE) as WindowManager

        // Calculate default window width
        val displayMetrics = context.resources.displayMetrics
        val screenWidth = displayMetrics.widthPixels
        windowWidthPx = (screenWidth * defaultWidthRatio).toInt().coerceAtLeast(200)

        val overlayType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        } else {
            @Suppress("DEPRECATION")
            WindowManager.LayoutParams.TYPE_PHONE
        }

        // Root container: FrameLayout, including lyrics container + zoom handle
        rootView = FrameLayout(context).apply {
            background = createRoundedBackground()
        }

        // Lyrics container: LinearLayout is arranged horizontally and contains a TextView
        container = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(28, 14, 28, 14)
            gravity = Gravity.CENTER_VERTICAL
        }

        lyricTextView = TextView(context).apply {
            setText(buildSpannableText(text, currentHighlightLen))
            textSize = textSizeSp
            typeface = Typeface.DEFAULT_BOLD
            setShadowLayer(6f, 1f, 1f, Color.BLACK)
            maxLines = 1
            isSingleLine = true
            ellipsize = android.text.TextUtils.TruncateAt.END
            gravity = Gravity.CENTER
        }
        container?.addView(
            lyricTextView,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply { gravity = Gravity.CENTER_VERTICAL }
        )

        // Zoom handle: small square in the lower right corner
        resizeHandle = View(context).apply {
            background = createResizeHandleDrawable()
            visibility = View.GONE  // Hidden by default, shown when long press
        }
        val handleSize = (24 * displayMetrics.density).toInt()

        // Add lyrics container to FrameLayout (full)
        rootView?.addView(
            container,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.CENTER
            )
        )

        // Add a zoom handle to the bottom right corner of the FrameLayout
        rootView?.addView(
            resizeHandle,
            FrameLayout.LayoutParams(handleSize, handleSize, Gravity.BOTTOM or Gravity.END)
        )

        val params = WindowManager.LayoutParams(
            windowWidthPx,
            WindowManager.LayoutParams.WRAP_CONTENT,
            overlayType,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS or
                WindowManager.LayoutParams.FLAG_HARDWARE_ACCELERATED,
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = initX
            y = initY
        }
        layoutParams = params

        // Drag + click + zoom events
        setupTouchListener(rootView!!, params, context)
        setupResizeListener(resizeHandle!!, rootView!!, params, context)

        // Monitoring View being accidentally detached by WindowManager (system recycling, memory pressure, etc.),
        // At this time, isShowing is automatically reset, allowing the Flutter side heartbeat to be detected and restored.
        rootView?.addOnAttachStateChangeListener(object : View.OnAttachStateChangeListener {
            override fun onViewAttachedToWindow(v: View) {}
            override fun onViewDetachedFromWindow(v: View) {
                // System active detach (not triggered by hide()) → reset state
                if (isShowing) {
                    isShowing = false
                    // Do not actively empty rootView, etc., to avoid hide() throwing exceptions in the second removeView
                    // Next time show() will clean and then rebuild
                }
            }
        })

        try {
            windowManager?.addView(rootView, params)
            isShowing = true
        } catch (e: Exception) {
            // Clean up residual references when addView fails to avoid misjudgment next time show()
            rootView = null
            container = null
            lyricTextView = null
            resizeHandle = null
            layoutParams = null
            Toast.makeText(
                context,
                overlayErrorTemplate.replace("%s", e.message ?: ""),
                Toast.LENGTH_SHORT
            ).show()
        }
    }

    /** Hide and destroy floating windows */
    @Synchronized
    fun hide() {
        if (!isShowing && rootView == null) {
            // Completely cleaned, only the bottom line
            isShowing = false
            return
        }
        try {
            rootView?.let { windowManager?.removeView(it) }
        } catch (_: Exception) {
        }
        rootView = null
        container = null
        lyricTextView = null
        resizeHandle = null
        layoutParams = null
        windowManager = null
        isShowing = false
    }

    /** Updated lyric text and word-by-word highlight positions */
    @Synchronized
    fun updateLyric(text: String, highlightLen: Int) {
        currentText = text
        currentHighlightLen = highlightLen
        // Defense: If the floating window has been recycled by the system, do not perform meaningless operations and let Flutter's heartbeat detect and restore it.
        if (!isShowing || rootView == null) return
        lyricTextView?.let { tv ->
            tv.post {
                tv.setText(buildSpannableText(text, highlightLen))
            }
        }
    }

    // ─── Private: Construct Spannable text (highlighted verbatim) ────────────────────────────

    /**
     * Build [SpannableStringBuilder] with the first [highlightLen] characters highlighted,
     * Use normal colors for the rest. Achieve verbatim karaoke effect.
     */
    private fun buildSpannableText(text: String, highlightLen: Int): SpannableStringBuilder {
        if (text.isEmpty()) return SpannableStringBuilder("")
        val ssb = SpannableStringBuilder(text)
        val safeLen = highlightLen.coerceIn(0, text.length)

        if (safeLen > 0) {
            ssb.setSpan(
                ForegroundColorSpan(highlightColor),
                0, safeLen,
                Spanned.SPAN_EXCLUSIVE_EXCLUSIVE
            )
        }
        if (safeLen < text.length) {
            ssb.setSpan(
                ForegroundColorSpan(normalColor),
                safeLen, text.length,
                Spanned.SPAN_EXCLUSIVE_EXCLUSIVE
            )
        }
        return ssb
    }

    // ─── Private: Create a rounded background ────────────────────────────────────────────

    private fun createRoundedBackground(): GradientDrawable {
        return GradientDrawable().apply {
            cornerRadius = 28f
            setColor(Color.parseColor("#80000000"))
            setStroke(1, Color.parseColor("#33FFFFFF"))
        }
    }

    private fun createResizeHandleDrawable(): GradientDrawable {
        return GradientDrawable().apply {
            cornerRadius = 6f
            setColor(Color.parseColor("#66FFFFFF"))
        }
    }

    // ─── Private: Drag and click monitoring ──────────────────────────────────────────

    /**
     * Touch event:
     * - Click (not dragged) → Notify Flutter to switch play/pause
     * - Long press → Show zoom handles
     * - Drag → move the floating window position
     */
    private fun setupTouchListener(
        view: View,
        params: WindowManager.LayoutParams,
        context: Context
    ) {
        var initialX = 0
        var initialY = 0
        var initialTouchX = 0f
        var initialTouchY = 0f
        var hasMoved = false
        var downTime = 0L

        view.setOnTouchListener { _, event ->
            when (event.action) {
                MotionEvent.ACTION_DOWN -> {
                    initialX = params.x
                    initialY = params.y
                    initialTouchX = event.rawX
                    initialTouchY = event.rawY
                    hasMoved = false
                    downTime = System.currentTimeMillis()
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = event.rawX - initialTouchX
                    val dy = event.rawY - initialTouchY
                    if (dx > 4 || dy > 4) hasMoved = true
                    params.x = initialX + dx.toInt()
                    params.y = initialY + dy.toInt()
                    windowManager?.updateViewLayout(view, params)
                    true
                }
                MotionEvent.ACTION_UP -> {
                    val elapsed = System.currentTimeMillis() - downTime
                    if (!hasMoved) {
                        if (elapsed > 500) {
                            // Long press: Toggle zoom handle visibility
                            resizeHandle?.visibility = if (resizeHandle?.visibility == View.VISIBLE) View.GONE else View.VISIBLE
                        } else {
                            // Click: Notify Flutter to switch play/pause
                            channel?.invokeMethod("onLyricClick", null)
                        }
                    }
                    true
                }
                else -> false
            }
        }
    }

    // ─── Private: Zoom handle drag monitoring ────────────────────────────────────────

    /**
     * Drag the zoom handle: change the window width and text size proportionally.
     */
    private fun setupResizeListener(
        handle: View,
        root: View,
        params: WindowManager.LayoutParams,
        context: Context
    ) {
        var startWidth = 0
        var startTextSize = 0f
        var startTouchX = 0f

        handle.setOnTouchListener { _, event ->
            when (event.action) {
                MotionEvent.ACTION_DOWN -> {
                    startWidth = params.width
                    startTextSize = textSizeSp
                    startTouchX = event.rawX
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = event.rawX - startTouchX
                    val newWidth = (startWidth + dx).toInt().coerceAtLeast(180)

                    // Text size scales proportionally to width
                    val ratio = newWidth.toFloat() / startWidth.toFloat()
                    val newTextSize = (startTextSize * ratio).coerceIn(minTextSizeSp, maxTextSizeSp)

                    params.width = newWidth
                    windowWidthPx = newWidth
                    textSizeSp = newTextSize

                    lyricTextView?.setTextSize(TypedValue.COMPLEX_UNIT_SP, newTextSize)
                    windowManager?.updateViewLayout(root, params)
                    true
                }
                MotionEvent.ACTION_UP -> {
                    // Re-render to update truncation
                    lyricTextView?.let { tv ->
                        tv.post {
                            tv.text = buildSpannableText(currentText, currentHighlightLen)
                        }
                    }
                    true
                }
                else -> false
            }
        }
    }
}
