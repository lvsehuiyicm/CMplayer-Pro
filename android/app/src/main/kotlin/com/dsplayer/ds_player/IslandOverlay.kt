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
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import java.io.File
import java.net.URL
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * 后台灵动岛悬浮窗（docs/music/MUSIC-BALL-FUSION-DESIGN.md §七，2026-09-12 用户定向）：
 * 形态=岛形胶囊且开关开时，app 退到后台/桌面在**最上边摄像头位置**保留黑胶囊岛（可拖动、松手吸附）
 * （歌名 + 封面 + 播放态），点击拉起本 app——与前台自绘岛（Flutter 版
 * IslandCapsule）同位同形，前后台视觉连续。
 *
 * 实现边界：
 * - TYPE_APPLICATION_OVERLAY + FLAG_LAYOUT_NO_LIMITS 使窗口可延伸进状态栏区域，
 *   贴顶居中即包裹居中挖孔摄像头；需「显示在其他应用上层」权限（跳系统授权页）。
 * - 挖孔位置取居中假设（K60 Ultra 等主流居中打孔机型命中）；非居中挖孔机型
 *   退化为顶部居中胶囊。
 * - 全部 UI 操作收口主线程 Handler；窗口随进程死亡自动消失，无 service 常驻。
 * - 封面网络加载走单线程池 + 就地缩放，仅更新匹配 URL（防旧图回填）。
 */
object IslandOverlay {
    private val main = Handler(Looper.getMainLooper())
    private val pool = java.util.concurrent.Executors.newSingleThreadExecutor()
    private var wm: WindowManager? = null
    private var appCtx: Context? = null
    private var root: LinearLayout? = null
    private var titleView: TextView? = null
    private var playView: TextView? = null
    private var coverView: ImageView? = null
    private var shown = false
    private var loadedCoverUrl: String? = null
    private var animator: ValueAnimator? = null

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
    fun show(ctx: Context, title: String, cover: String?, playing: Boolean) {
        if (!isPermission(ctx)) return
        main.post {
            try {
                val c = ctx.applicationContext
                appCtx = c
                if (root == null) build(c)
                apply(title, cover, playing)
                val manager = wm ?: c.getSystemService(Context.WINDOW_SERVICE) as WindowManager
                wm = manager
                if (!shown) {
                    val v = root ?: return@post
                    manager.addView(v, lp(c))
                    shown = true
                }
            } catch (_: Exception) {
                shown = false
            }
        }
    }

    /** 曲目/播放态变化跟随（未显示时 no-op） */
    @JvmStatic
    fun update(ctx: Context, title: String, cover: String?, playing: Boolean) {
        if (!shown) return
        main.post {
            if (shown) {
                try {
                    apply(title, cover, playing)
                } catch (_: Exception) {
                }
            }
        }
    }

    /** 回前台/清队列收岛 */
    @JvmStatic
    fun hide() {
        main.post {
            animator?.cancel()
            animator = null
            val v = root
            if (shown && v != null) {
                try {
                    wm?.removeView(v)
                } catch (_: Exception) {
                }
            }
            shown = false
        }
    }

    private fun islandW(ctx: Context): Int =
        (230 * ctx.resources.displayMetrics.density).toInt()

    private fun islandH(ctx: Context): Int =
        max(statusBarHeight(ctx), (34 * ctx.resources.displayMetrics.density).toInt())

    private fun screenW(ctx: Context): Int = ctx.resources.displayMetrics.widthPixels
    private fun screenH(ctx: Context): Int = ctx.resources.displayMetrics.heightPixels

    /** 默认位：最上边居中贴摄像头；拖过则用记住的位置 */
    private fun defaultPos(ctx: Context): Pair<Int, Int> {
        val prefs = ctx.getSharedPreferences("island_overlay", Context.MODE_PRIVATE)
        val x = prefs.getInt("x", Int.MIN_VALUE)
        val y = prefs.getInt("y", Int.MIN_VALUE)
        if (x == Int.MIN_VALUE || y == Int.MIN_VALUE) {
            return Pair((screenW(ctx) - islandW(ctx)) / 2, 0)
        }
        return Pair(
            x.coerceIn(0, max(0, screenW(ctx) - islandW(ctx))),
            y.coerceIn(0, max(0, screenH(ctx) - islandH(ctx))),
        )
    }

    private fun savePos(ctx: Context, x: Int, y: Int) {
        ctx.getSharedPreferences("island_overlay", Context.MODE_PRIVATE)
            .edit().putInt("x", x).putInt("y", y).apply()
    }

    private fun lp(ctx: Context): WindowManager.LayoutParams {
        val (x, y) = defaultPos(ctx)
        val p = WindowManager.LayoutParams(
            islandW(ctx),
            islandH(ctx),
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

    /** 松手吸附：上边区域回顶部居中摄像头位，其余吸附最近左/右边 */
    private fun snap(ctx: Context) {
        val v = root ?: return
        val p = v.layoutParams as? WindowManager.LayoutParams ?: return
        val w = islandW(ctx)
        val h = islandH(ctx)
        val centerY = p.y + h / 2
        val (tx, ty) = if (centerY < screenH(ctx) * 0.18f) {
            Pair((screenW(ctx) - w) / 2, 0)
        } else {
            val left = p.x + w / 2 < screenW(ctx) / 2
            Pair(
                if (left) 0 else screenW(ctx) - w,
                p.y.coerceIn(0, max(0, screenH(ctx) - h)),
            )
        }
        savePos(ctx, tx, ty)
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

    private fun build(ctx: Context) {
        val d = ctx.resources.displayMetrics.density
        val barH = islandH(ctx)
        val pad = (6 * d).toInt()
        val coverSize = barH - pad * 2
        val panel = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(pad * 2, 0, pad * 2, 0)
            background = GradientDrawable().apply {
                setColor(Color.parseColor("#0B0B0C"))
                cornerRadius = barH / 2f
            }
        }
        // 直接拖动移动（不用长按），没拖动算点按拉起本 app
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
                                .coerceIn(0, max(0, screenW(ctx) - islandW(ctx))),
                            (startY + dy).toInt()
                                .coerceIn(0, max(0, screenH(ctx) - islandH(ctx))),
                        )
                    }
                    true
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    if (dragged) {
                        snap(ctx)
                    } else if (e.actionMasked == MotionEvent.ACTION_UP) {
                        try {
                            val i = Intent(ctx, MainActivity::class.java)
                            i.addFlags(
                                Intent.FLAG_ACTIVITY_NEW_TASK
                                    or Intent.FLAG_ACTIVITY_SINGLE_TOP
                            )
                            ctx.startActivity(i)
                        } catch (_: Exception) {
                        }
                    }
                    true
                }
                else -> false
            }
        }
        val iv = ImageView(ctx).apply {
            layoutParams = LinearLayout.LayoutParams(coverSize, coverSize).apply {
                marginEnd = pad
            }
            clipToOutline = true
            outlineProvider = object : android.view.ViewOutlineProvider() {
                override fun getOutline(view: View, outline: android.graphics.Outline) {
                    outline.setOval(0, 0, view.width, view.height)
                }
            }
            scaleType = ImageView.ScaleType.CENTER_CROP
        }
        val tv = TextView(ctx).apply {
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            layoutParams = LinearLayout.LayoutParams(
                0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f,
            )
        }
        val play = TextView(ctx).apply {
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { marginStart = pad }
        }
        panel.addView(iv)
        panel.addView(tv)
        panel.addView(play)
        root = panel
        coverView = iv
        titleView = tv
        playView = play
    }

    private fun apply(title: String, cover: String?, playing: Boolean) {
        titleView?.text = title
        playView?.text = if (playing) "❚❚" else "▶"
        val iv = coverView
        if (iv == null || cover.isNullOrEmpty()) {
            loadedCoverUrl = null
            iv?.setImageDrawable(null)
            return
        }
        if (cover == loadedCoverUrl) return // 封面未变不重拉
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
                val size = min(max(islandH(c) * 2, 1), 256)
                val bmp = Bitmap.createScaledBitmap(
                    raw, size, size, true,
                )
                main.post {
                    // 就绪时 URL 又变了（快速切歌）→ 丢弃旧图
                    if (shown && cover == loadedCoverUrl) {
                        coverView?.setImageBitmap(bmp)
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

    /** 回前台强制收岛（MainActivity.onResume 直调兜底：Dart 侧生命周期
     *  回调可能时序错后，实测热启动下岛残留叠在前台内容上） */
    @JvmStatic
    fun forceHideIfShowing() = hide()
}
