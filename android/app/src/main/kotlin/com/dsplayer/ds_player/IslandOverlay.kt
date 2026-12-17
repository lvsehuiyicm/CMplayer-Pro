package com.dsplayer.ds_player

import android.animation.ValueAnimator
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import java.io.File
import java.net.URL
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * 后台灵动岛悬浮窗（照酷我样子，xu 2026-12-17 定）：
 * 退后台顶部摄像头正中间小圆封面，点按展开大卡片（封面/歌名歌手/进度条时间/
 * 上一首/暂停播放/下一首/收藏），再点卡片收回小圆；拖动移动、松手吸附。
 * 控制动作经 [actionHandler] 回 Dart 接现有播放器/我喜欢。
 *
 * 位置：小圆贴最上边摄像头正中间，但主体下沿露在状态栏下边——整条压进状态栏区
 * 时触摸被系统状态栏吃掉（0.0.65 真机拖不动点不动实锤）。
 * 需「显示在其他应用上层」权限；全部 UI 操作收口主线程。
 */
object IslandOverlay {
    private val main = Handler(Looper.getMainLooper())
    private val pool = java.util.concurrent.Executors.newSingleThreadExecutor()
    private var wm: WindowManager? = null
    private var appCtx: Context? = null
    private var root: FrameLayout? = null
    private var collapsedView: FrameLayout? = null
    private var cardView: LinearLayout? = null
    private var circleCover: ImageView? = null
    private var circleNote: TextView? = null
    private var cardCover: ImageView? = null
    private var titleView: TextView? = null
    private var artistView: TextView? = null
    private var playBtn: TextView? = null
    private var favBtn: TextView? = null
    private var progressBar: ProgressBar? = null
    private var timeView: TextView? = null
    private var shown = false
    private var expanded = false
    private var playing = false
    private var posMs = 0L
    private var durMs = 0L
    private var loadedCoverUrl: String? = null
    private var coverBmp: Bitmap? = null
    private var animator: ValueAnimator? = null

    /** 控制动作回调（MainActivity 装配到 MethodChannel）：prev/play/next/fav */
    @JvmStatic
    var actionHandler: ((String) -> Unit)? = null

    private val ticker = object : Runnable {
        override fun run() {
            if (!shown) return
            if (expanded) {
                if (playing && durMs > 0) posMs = min(durMs, posMs + 500)
                renderProgress()
            }
            main.postDelayed(this, 500)
        }
    }

    fun isPermission(ctx: Context): Boolean = Settings.canDrawOverlays(ctx)

    fun requestPermission(activity: Activity) {
        val i = Intent(
            Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
            Uri.parse("package:" + activity.packageName),
        )
        i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        activity.startActivity(i)
    }

    /** 退后台呈现（已显示则仅更新内容）；未授权静默跳过 */
    @JvmStatic
    fun show(
        ctx: Context, title: String, artist: String, cover: String?,
        playing: Boolean, fav: Boolean, posMs: Long, durMs: Long,
    ) {
        if (!isPermission(ctx)) return
        main.post {
            try {
                val c = ctx.applicationContext
                appCtx = c
                if (root == null) build(c)
                apply(title, artist, cover, playing, fav, posMs, durMs)
                val manager = wm ?: c.getSystemService(Context.WINDOW_SERVICE) as WindowManager
                wm = manager
                if (!shown) {
                    val v = root ?: return@post
                    manager.addView(v, lp(c))
                    shown = true
                    main.removeCallbacks(ticker)
                    main.postDelayed(ticker, 500)
                }
            } catch (_: Exception) {
                shown = false
            }
        }
    }

    /** 曲目/播放态/进度跟随（未显示时 no-op） */
    @JvmStatic
    fun update(
        ctx: Context, title: String, artist: String, cover: String?,
        playing: Boolean, fav: Boolean, posMs: Long, durMs: Long,
    ) {
        if (!shown) return
        main.post {
            if (shown) {
                try {
                    apply(title, artist, cover, playing, fav, posMs, durMs)
                } catch (_: Exception) {
                }
            }
        }
    }

    /** 回前台/清队列收岛（下次退后台回小圆形态） */
    @JvmStatic
    fun hide() {
        main.post {
            animator?.cancel()
            animator = null
            main.removeCallbacks(ticker)
            val v = root
            if (shown && v != null) {
                try {
                    wm?.removeView(v)
                } catch (_: Exception) {
                }
            }
            shown = false
            expanded = false
            collapsedView?.visibility = View.VISIBLE
            cardView?.visibility = View.GONE
        }
    }

    private fun dp(ctx: Context, v: Float): Int =
        (v * ctx.resources.displayMetrics.density).toInt()

    private fun circleSize(ctx: Context): Int = dp(ctx, 46f)
    private fun cardW(ctx: Context): Int = min(screenW(ctx) - dp(ctx, 24f), dp(ctx, 360f))
    private fun cardH(ctx: Context): Int = dp(ctx, 158f)
    private fun curW(ctx: Context): Int = if (expanded) cardW(ctx) else circleSize(ctx)
    private fun curH(ctx: Context): Int = if (expanded) cardH(ctx) else circleSize(ctx)
    private fun screenW(ctx: Context): Int = ctx.resources.displayMetrics.widthPixels
    private fun screenH(ctx: Context): Int = ctx.resources.displayMetrics.heightPixels

    /** 顶部吸附位 y：上沿叠进状态栏、中心露在状态栏下边，触摸摸得到 */
    private fun topY(ctx: Context): Int =
        max(0, statusBarHeight(ctx) - dp(ctx, 14f))

    /** 默认位：最上边摄像头正中间（水平居中）；拖过则用记住的位置（v2 起小圆坐标） */
    private fun defaultPos(ctx: Context): Pair<Int, Int> {
        val prefs = ctx.getSharedPreferences("island_overlay", Context.MODE_PRIVATE)
        if (!prefs.getBoolean("v2", false)) {
            return Pair((screenW(ctx) - circleSize(ctx)) / 2, topY(ctx))
        }
        val x = prefs.getInt("x", (screenW(ctx) - circleSize(ctx)) / 2)
        val y = prefs.getInt("y", topY(ctx))
        return Pair(
            x.coerceIn(0, max(0, screenW(ctx) - curW(ctx))),
            y.coerceIn(topY(ctx), max(topY(ctx), screenH(ctx) - curH(ctx))),
        )
    }

    private fun savePos(ctx: Context, x: Int, y: Int) {
        ctx.getSharedPreferences("island_overlay", Context.MODE_PRIVATE)
            .edit().putBoolean("v2", true).putInt("x", x).putInt("y", y).apply()
    }

    private fun lp(ctx: Context): WindowManager.LayoutParams {
        val (x, y) = defaultPos(ctx)
        val p = WindowManager.LayoutParams(
            curW(ctx),
            curH(ctx),
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
                or WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL
                or WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS
                or WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT,
        )
        p.gravity = Gravity.TOP or Gravity.START
        p.x = x
        p.y = y
        return p
    }

    private fun moveTo(x: Int, y: Int) {
        val v = root ?: return
        val p = v.layoutParams as? WindowManager.LayoutParams ?: return
        p.x = x
        p.y = y
        try {
            wm?.updateViewLayout(v, p)
        } catch (_: Exception) {
        }
    }

    /** 点按切换小圆/大卡片：窗口尺寸跟着变，位置钳回屏内 */
    private fun toggleExpanded(ctx: Context) {
        expanded = !expanded
        collapsedView?.visibility = if (expanded) View.GONE else View.VISIBLE
        cardView?.visibility = if (expanded) View.VISIBLE else View.GONE
        val v = root ?: return
        val p = v.layoutParams as? WindowManager.LayoutParams ?: return
        val cx = p.x + p.width / 2
        p.width = curW(ctx)
        p.height = curH(ctx)
        p.x = (cx - p.width / 2).coerceIn(0, max(0, screenW(ctx) - p.width))
        p.y = p.y.coerceIn(topY(ctx), max(topY(ctx), screenH(ctx) - p.height))
        try {
            wm?.updateViewLayout(v, p)
        } catch (_: Exception) {
        }
        if (expanded) renderProgress()
    }

    /** 松手吸附：上边区域回顶部正中间（小圆回摄像头正中间/卡片居中），其余吸附最近左/右边 */
    private fun snap(ctx: Context) {
        val v = root ?: return
        val p = v.layoutParams as? WindowManager.LayoutParams ?: return
        val w = curW(ctx)
        val h = curH(ctx)
        val centerY = p.y + h / 2
        val (tx, ty) = if (centerY < screenH(ctx) * 0.18f) {
            val x = (screenW(ctx) - w) / 2
            Pair(x, topY(ctx))
        } else {
            val left = p.x + w / 2 < screenW(ctx) / 2
            Pair(
                if (left) 0 else screenW(ctx) - w,
                p.y.coerceIn(topY(ctx), max(topY(ctx), screenH(ctx) - h)),
            )
        }
        if (!expanded) savePos(ctx, tx, ty)
        val sx = p.x
        val sy = p.y
        animator?.cancel()
        animator = ValueAnimator.ofFloat(0f, 1f).apply {
            duration = 220
            addUpdateListener { a ->
                val t = a.animatedValue as Float
                moveTo((sx + (tx - sx) * t).toInt(), (sy + (ty - sy) * t).toInt())
            }
            start()
        }
    }

    private fun roundCover(ctx: Context, size: Int, radius: Float): ImageView =
        ImageView(ctx).apply {
            isClickable = false
            isFocusable = false
            layoutParams = FrameLayout.LayoutParams(size, size)
            clipToOutline = true
            outlineProvider = object : android.view.ViewOutlineProvider() {
                override fun getOutline(view: View, outline: android.graphics.Outline) {
                    outline.setRoundRect(0, 0, view.width, view.height, radius)
                }
            }
            scaleType = ImageView.ScaleType.CENTER_CROP
        }

    private fun ctrlBtn(ctx: Context, text: String, action: String): TextView =
        TextView(ctx).apply {
            this.text = text
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 22f)
            gravity = Gravity.CENTER
            val pad = dp(ctx, 14f)
            setPadding(pad, dp(ctx, 6f), pad, dp(ctx, 6f))
            isClickable = true
            setOnClickListener { actionHandler?.invoke(action) }
        }

    private fun build(ctx: Context) {
        val d = ctx.resources.displayMetrics.density
        // ---- 小圆形态 ----
        val circle = FrameLayout(ctx).apply {
            background = GradientDrawable().apply {
                setColor(Color.parseColor("#0B0B0C"))
                shape = GradientDrawable.OVAL
            }
        }
        val cCover = roundCover(ctx, circleSize(ctx) - dp(ctx, 4f), circleSize(ctx) / 2f)
        (cCover.layoutParams as FrameLayout.LayoutParams).gravity = Gravity.CENTER
        val note = TextView(ctx).apply {
            text = "♪"
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f)
            gravity = Gravity.CENTER
            isClickable = false
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            )
        }
        circle.addView(cCover)
        circle.addView(note)

        // ---- 大卡片形态 ----
        val card = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            visibility = View.GONE
            val pad = dp(ctx, 14f)
            setPadding(pad, pad, pad, dp(ctx, 8f))
            background = GradientDrawable().apply {
                setColor(Color.parseColor("#141416"))
                cornerRadius = dp(ctx, 24f).toFloat()
            }
        }
        val topRow = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val kCover = roundCover(ctx, dp(ctx, 54f), dp(ctx, 10f).toFloat())
        kCover.layoutParams = LinearLayout.LayoutParams(dp(ctx, 54f), dp(ctx, 54f))
        val textCol = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f,
            ).apply { marginStart = dp(ctx, 12f) }
        }
        val tv = TextView(ctx).apply {
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            isClickable = false
        }
        val av = TextView(ctx).apply {
            setTextColor(Color.parseColor("#9A9AA0"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            isClickable = false
        }
        textCol.addView(tv)
        textCol.addView(av)
        topRow.addView(kCover)
        topRow.addView(textCol)
        card.addView(topRow)

        val progRow = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(ctx, 10f) }
        }
        val bar = ProgressBar(ctx, null, android.R.attr.progressBarStyleHorizontal).apply {
            max = 1000
            isClickable = false
            progressTintList = android.content.res.ColorStateList.valueOf(
                Color.parseColor("#F5C518"),
            )
            progressBackgroundTintList = android.content.res.ColorStateList.valueOf(
                Color.parseColor("#3A3A3E"),
            )
            layoutParams = LinearLayout.LayoutParams(
                0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f,
            )
        }
        val time = TextView(ctx).apply {
            setTextColor(Color.parseColor("#9A9AA0"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            isClickable = false
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { marginStart = dp(ctx, 10f) }
        }
        progRow.addView(bar)
        progRow.addView(time)
        card.addView(progRow)

        val ctrlRow = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(ctx, 4f) }
        }
        val prev = ctrlBtn(ctx, "⏮", "prev")
        val play = ctrlBtn(ctx, "❚❚", "play")
        val next = ctrlBtn(ctx, "⏭", "next")
        val fav = ctrlBtn(ctx, "♡", "fav")
        ctrlRow.addView(prev)
        ctrlRow.addView(play)
        ctrlRow.addView(next)
        ctrlRow.addView(fav)
        card.addView(ctrlRow)

        // ---- 根：拖动/点按切换（按钮自己消费点按，不触发切换）----
        val panel = FrameLayout(ctx).apply {
            isClickable = true
            isFocusable = false
        }
        panel.addView(
            circle,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ),
        )
        panel.addView(
            card,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ),
        )
        var downRawX = 0f
        var downRawY = 0f
        var startX = 0
        var startY = 0
        var dragged = false
        panel.setOnTouchListener { v, e ->
            val p = v.layoutParams as? WindowManager.LayoutParams
                ?: return@setOnTouchListener false
            when (e.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    animator?.cancel()
                    downRawX = e.rawX
                    downRawY = e.rawY
                    startX = p.x
                    startY = p.y
                    dragged = false
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = e.rawX - downRawX
                    val dy = e.rawY - downRawY
                    if (abs(dx) > 8 * d || abs(dy) > 8 * d) dragged = true
                    if (dragged) {
                        moveTo(
                            (startX + dx).toInt()
                                .coerceIn(0, max(0, screenW(ctx) - curW(ctx))),
                            (startY + dy).toInt()
                                .coerceIn(
                                    topY(ctx),
                                    max(topY(ctx), screenH(ctx) - curH(ctx)),
                                ),
                        )
                    }
                    true
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    if (dragged) {
                        snap(ctx)
                    } else if (e.actionMasked == MotionEvent.ACTION_UP) {
                        toggleExpanded(ctx)
                    }
                    true
                }
                else -> false
            }
        }
        root = panel
        collapsedView = circle
        cardView = card
        circleCover = cCover
        circleNote = note
        cardCover = kCover
        titleView = tv
        artistView = av
        playBtn = play
        favBtn = fav
        progressBar = bar
        timeView = time
    }

    private fun fmt(ms: Long): String {
        val s = max(0L, ms / 1000)
        return "%d:%02d".format(s / 60, s % 60)
    }

    private fun renderProgress() {
        progressBar?.progress =
            if (durMs > 0) (posMs * 1000 / durMs).toInt().coerceIn(0, 1000) else 0
        timeView?.text = "${fmt(posMs)} / ${fmt(durMs)}"
    }

    private fun apply(
        title: String, artist: String, cover: String?,
        playing: Boolean, fav: Boolean, posMs: Long, durMs: Long,
    ) {
        this.playing = playing
        this.posMs = posMs
        this.durMs = durMs
        titleView?.text = title
        artistView?.text = artist
        playBtn?.text = if (playing) "❚❚" else "▶"
        favBtn?.text = if (fav) "♥" else "♡"
        favBtn?.setTextColor(
            if (fav) Color.parseColor("#FF4D6D") else Color.WHITE,
        )
        renderProgress()
        if (cover.isNullOrEmpty()) {
            loadedCoverUrl = null
            coverBmp = null
            circleCover?.setImageDrawable(null)
            cardCover?.setImageDrawable(null)
            circleNote?.visibility = View.VISIBLE
            return
        }
        if (cover == loadedCoverUrl) {
            coverBmp?.let {
                circleCover?.setImageBitmap(it)
                cardCover?.setImageBitmap(it)
                circleNote?.visibility = View.GONE
            }
            return
        }
        loadedCoverUrl = cover
        val c = appCtx ?: return
        pool.execute {
            try {
                val raw = when {
                    cover.startsWith("http://") || cover.startsWith("https://") ->
                        BitmapFactory.decodeStream(URL(cover).openStream())
                    cover.startsWith("file://") ->
                        BitmapFactory.decodeFile(Uri.parse(cover).path ?: "")
                    else -> BitmapFactory.decodeFile(File(cover).absolutePath)
                } ?: return@execute
                val size = min(max(dp(c, 54f) * 2, 1), 256)
                val bmp = Bitmap.createScaledBitmap(raw, size, size, true)
                main.post {
                    if (shown && cover == loadedCoverUrl) {
                        coverBmp = bmp
                        circleCover?.setImageBitmap(bmp)
                        cardCover?.setImageBitmap(bmp)
                        circleNote?.visibility = View.GONE
                    }
                }
            } catch (_: Exception) {
            }
        }
    }

    private fun statusBarHeight(ctx: Context): Int {
        val id = ctx.resources.getIdentifier("status_bar_height", "dimen", "android")
        return if (id > 0) ctx.resources.getDimensionPixelSize(id)
        else (24 * ctx.resources.displayMetrics.density).toInt()
    }

    /** 回前台强制收岛（MainActivity.onResume 直调兜底） */
    @JvmStatic
    fun forceHideIfShowing() = hide()
}
