package com.dsplayer.ds_player

import android.animation.ValueAnimator
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.PixelFormat
import android.graphics.RectF
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.hardware.camera2.CameraManager
import android.hardware.display.DisplayManager
import android.media.AudioAttributes
import android.media.AudioManager
import android.view.Display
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
import kotlin.math.sin

/**
 * 后台灵动岛悬浮窗（照系统灵动岛样子，xu 2026-12-17 截图定）：
 * 收起态是顶部摄像头处窄黑胶囊，吸附贴合摄像头黑区融为一体，
 * 左边小封面、中间歌名-演唱者跑马灯流动（播放时滚、暂停停）、右边声波；
 * 点按展开占满宽度的大卡片（左上封面、歌名歌手、进度条两边时间、
 * 底排应用图标/上一首/暂停播放/下一首/收藏），再点收回胶囊；
 * 拖动移动、松手吸附。控制动作经 [actionHandler] 回 Dart 接现有播放器/我喜欢。
 * 别的应用占用灵动岛时（录屏/投屏虚拟屏、通话、相机/麦克风占用、其他应用
 * 媒体播放，见 [detectOccupied]）胶囊缩成圆形小封面挪到摄像头旁边，占用结束
 * 回胶囊吸附；点圆形展开大卡照旧。导航/计时器/充电等系统岛状态 Android 无
 * 公开接口、其他应用媒体会话需通知使用权，均检测不到，不假装。
 * 暂停超过一分钟自动关闭由 Dart 侧计时（MusicController），恢复播放重新呈现。
 *
 * 位置：胶囊贴最上边摄像头正中间，但主体下沿露在状态栏下边——整条压进状态栏区
 * 时触摸被系统状态栏吃掉（0.0.65 真机拖不动点不动实锤）。
 * 需「显示在其他应用上层」权限；全部 UI 操作收口主线程。
 */
object IslandOverlay {
    private val main = Handler(Looper.getMainLooper())
    private val pool = java.util.concurrent.Executors.newSingleThreadExecutor()
    private var wm: WindowManager? = null
    private var appCtx: Context? = null
    private var root: FrameLayout? = null
    private var collapsedView: LinearLayout? = null
    private var circleView: FrameLayout? = null
    private var circleCover: ImageView? = null
    private var circleNote: TextView? = null
    private var cardView: LinearLayout? = null
    private var closeBtn: TextView? = null
    private var capsuleCover: ImageView? = null
    private var capsuleNote: TextView? = null
    private var waveView: WaveView? = null
    private var marqueeView: MarqueeView? = null
    private var cardCover: ImageView? = null
    private var titleView: TextView? = null
    private var artistView: TextView? = null
    private var playBtn: TextView? = null
    private var favBtn: TextView? = null
    private var progressBar: ProgressBar? = null
    private var posTimeView: TextView? = null
    private var durTimeView: TextView? = null
    /** 大卡片底排可点区（视图 → 动作）：点按由根触摸统一判定，拖动不误触 */
    private val hitTargets = mutableListOf<Pair<View, String>>()
    private var shown = false
    private var expanded = false
    private var playing = false
    private var posMs = 0L
    private var durMs = 0L
    private var requestedCover: String? = null
    private var loadedCover: String? = null
    private var coverInFlight = false
    private var coverFailCount = 0
    private var animator: ValueAnimator? = null
    /** 展开前胶囊锚点：收回时原样回位（贴边展开不飘中间） */
    private var anchorX = 0
    private var anchorY = 0
    private var expandCardX = 0
    private var expandCardY = 0
    private var tickCount = 0
    /** 别的应用占用灵动岛：收起态缩成圆形小封面挪到摄像头旁边 */
    private var occupied = false
    private var clearPolls = 0
    private val unavailableCameras = mutableSetOf<String>()
    private var cameraSince = 0L
    private var micSince = 0L
    private var cameraCallback: CameraManager.AvailabilityCallback? = null

    /** 控制动作回调（MainActivity 装配到 MethodChannel）：prev/play/next/fav */
    @JvmStatic
    var actionHandler: ((String) -> Unit)? = null

    private val coverRetry = Runnable {
        val url = requestedCover
        if (shown && url != null && url != loadedCover) loadCover(url)
    }

    private val ticker = object : Runnable {
        override fun run() {
            if (!shown) return
            tickCount++
            // 转横屏/分屏后屏幕尺寸变：每拍把岛钳回屏内并同步形态尺寸，
            // 不再整颗跑出屏幕外同一次后台回不来
            ensureOnScreen()
            if (tickCount % 10 == 0) pollOccupied()
            if (!expanded && !occupied && playing) {
                waveView?.advance()
                marqueeView?.advance()
            }
            if (expanded && tickCount % 5 == 0) {
                if (playing && durMs > 0) posMs = min(durMs, posMs + 500)
                renderProgress()
            }
            main.postDelayed(this, 100)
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
                registerCameraWatch(c)
                this.playing = playing // 先同步播放态，免得把自己那一路算成别人占用
                val nowOccupied = detectOccupied(c)
                clearPolls = 0
                if (shown && nowOccupied != occupied) {
                    setOccupied(c, nowOccupied)
                } else {
                    occupied = nowOccupied
                    applyCollapsedForm()
                }
                apply(title, artist, cover, playing, fav, posMs, durMs)
                val manager = wm ?: c.getSystemService(Context.WINDOW_SERVICE) as WindowManager
                wm = manager
                if (!shown) {
                    val v = root ?: return@post
                    manager.addView(v, lp(c))
                    shown = true
                    main.removeCallbacks(ticker)
                    main.postDelayed(ticker, 100)
                } else {
                    ensureOnScreen()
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
                    ensureOnScreen()
                } catch (_: Exception) {
                }
            }
        }
    }

    /** 回前台/清队列/暂停超时收岛（下次退后台回胶囊形态） */
    @JvmStatic
    fun hide() {
        main.post {
            unregisterCameraWatch()
            animator?.cancel()
            animator = null
            main.removeCallbacks(ticker)
            main.removeCallbacks(coverRetry)
            val v = root
            if (shown && v != null) {
                try {
                    wm?.removeView(v)
                } catch (_: Exception) {
                }
            }
            shown = false
            expanded = false
            occupied = false
            clearPolls = 0
            collapsedView?.visibility = View.VISIBLE
            circleView?.visibility = View.GONE
            cardView?.visibility = View.GONE
            closeBtn?.visibility = View.GONE
        }
    }

    private fun dp(ctx: Context, v: Float): Int =
        (v * ctx.resources.displayMetrics.density).toInt()

    private fun capsuleW(ctx: Context): Int = dp(ctx, 152f)
    private fun capsuleH(ctx: Context): Int = dp(ctx, 46f)
    private fun circleD(ctx: Context): Int = dp(ctx, 46f)
    private fun collapsedW(ctx: Context): Int =
        if (occupied) circleD(ctx) else capsuleW(ctx)
    private fun cardW(ctx: Context): Int = screenW(ctx) - dp(ctx, 16f)
    private fun cardH(ctx: Context): Int = dp(ctx, 184f)
    private fun curW(ctx: Context): Int = if (expanded) cardW(ctx) else collapsedW(ctx)
    private fun curH(ctx: Context): Int = if (expanded) cardH(ctx) else capsuleH(ctx)

    private fun screenW(ctx: Context): Int {
        val manager = wm
        if (manager != null && Build.VERSION.SDK_INT >= 30) {
            return manager.currentWindowMetrics.bounds.width()
        }
        return ctx.resources.displayMetrics.widthPixels
    }

    private fun screenH(ctx: Context): Int {
        val manager = wm
        if (manager != null && Build.VERSION.SDK_INT >= 30) {
            return manager.currentWindowMetrics.bounds.height()
        }
        return ctx.resources.displayMetrics.heightPixels
    }

    /** 胶囊顶部吸附位 y：上沿叠进状态栏、下沿露在状态栏下边，触摸摸得到 */
    private fun topY(ctx: Context): Int =
        max(0, statusBarHeight(ctx) - dp(ctx, 14f))

    private fun minY(ctx: Context): Int = if (expanded) 0 else topY(ctx)

    /**
     * 默认位：吸附到最上边摄像头正中间与灵动岛融为一体（水平居中贴顶）；
     * 拖过则用记住的位置（v5 起带歌名胶囊坐标）。旧坐标（v3 176dp/v4 88dp）：
     * 顶部吸附位按新宽度重新居中贴摄像头，贴边位按所在侧换算到新宽度，
     * 不沿用旧 x（否则胶囊会偏在摄像头一边）。
     */
    private fun defaultPos(ctx: Context): Pair<Int, Int> {
        val prefs = ctx.getSharedPreferences("island_overlay", Context.MODE_PRIVATE)
        val centered = Pair(topCollapsedX(ctx), topY(ctx))
        if (!prefs.getBoolean("v5", false)) {
            if (!prefs.getBoolean("v4", false) && !prefs.getBoolean("v3", false)) return centered
            val oldX = prefs.getInt("x", centered.first)
            val oldY = prefs.getInt("y", topY(ctx))
            val migrated = if (oldY <= topY(ctx) + dp(ctx, 24f)) {
                centered
            } else {
                val oldCenter = oldX + dp(ctx, if (prefs.getBoolean("v4", false)) 88f else 176f) / 2
                Pair(
                    if (oldCenter < screenW(ctx) / 2) 0
                    else screenW(ctx) - capsuleW(ctx),
                    oldY.coerceIn(
                        topY(ctx), max(topY(ctx), screenH(ctx) - capsuleH(ctx)),
                    ),
                )
            }
            savePos(ctx, migrated.first, migrated.second)
            return migrated
        }
        val x = prefs.getInt("x", centered.first)
        val y = prefs.getInt("y", topY(ctx))
        return Pair(
            x.coerceIn(0, max(0, screenW(ctx) - curW(ctx))),
            y.coerceIn(minY(ctx), max(minY(ctx), screenH(ctx) - curH(ctx))),
        )
    }

    private fun savePos(ctx: Context, x: Int, y: Int) {
        ctx.getSharedPreferences("island_overlay", Context.MODE_PRIVATE)
            .edit().putBoolean("v5", true).putInt("x", x).putInt("y", y).apply()
    }

    /** 顶部收起态 x：无占用胶囊居中吸附摄像头；被占用圆形挪到摄像头左边（照录屏） */
    private fun topCollapsedX(ctx: Context): Int =
        if (occupied) {
            max(0, screenW(ctx) / 2 - dp(ctx, 112f) - circleD(ctx) / 2)
        } else {
            (screenW(ctx) - capsuleW(ctx)) / 2
        }

    private fun applyCollapsedForm() {
        if (expanded) return
        collapsedView?.visibility = if (occupied) View.GONE else View.VISIBLE
        circleView?.visibility = if (occupied) View.VISIBLE else View.GONE
    }

    private fun registerCameraWatch(ctx: Context) {
        if (cameraCallback != null) return
        try {
            val cm = ctx.getSystemService(Context.CAMERA_SERVICE) as CameraManager
            val cb = object : CameraManager.AvailabilityCallback() {
                override fun onCameraUnavailable(cameraId: String) {
                    if (unavailableCameras.add(cameraId) && cameraSince == 0L) {
                        cameraSince = System.currentTimeMillis()
                    }
                }

                override fun onCameraAvailable(cameraId: String) {
                    unavailableCameras.remove(cameraId)
                    if (unavailableCameras.isEmpty()) cameraSince = 0L
                }
            }
            cameraCallback = cb
            cm.registerAvailabilityCallback(cb, main)
        } catch (_: Exception) {
            cameraCallback = null
        }
    }

    private fun unregisterCameraWatch() {
        val ctx = appCtx
        val cb = cameraCallback
        cameraCallback = null
        unavailableCameras.clear()
        cameraSince = 0L
        micSince = 0L
        if (ctx != null && cb != null) {
            try {
                (ctx.getSystemService(Context.CAMERA_SERVICE) as CameraManager)
                    .unregisterAvailabilityCallback(cb)
            } catch (_: Exception) {
            }
        }
    }

    /**
     * 别的应用是否占用灵动岛（能检测的信号，全部无需新权限）：
     * 录屏/投屏的虚拟屏、通话音频模式、相机被打开、麦克风在录音、
     * 其他应用在播媒体/导航语音（活跃播放配置数超过本应用自己那一路；
     * 普通应用拿到的是匿名配置，看不到是谁，只能数个数）。
     * 检测不到：导航/计时器/充电/外卖等系统岛状态无公开接口；
     * 其他应用媒体会话要通知使用权（本应用没有，不为这个索权）。
     */
    /**
     * 是否虚拟屏：公开 SDK 没有 Display.FLAG_VIRTUAL，虚拟屏是
     * Display.TYPE_VIRTUAL(5)，但 getType()/TYPE_VIRTUAL 都是 @hide，
     * 不在 compileSdk 的公开 stub 里，只能反射读 type 比对数值 5；
     * 反射被系统拦时退回公开 flag：非默认屏带 FLAG_PRIVATE
     * （虚拟屏默认私有）也算。默认屏永不算。
     */
    private fun isVirtualDisplay(display: Display): Boolean {
        if (display.displayId == Display.DEFAULT_DISPLAY) return false
        try {
            val type = Display::class.java.getMethod("getType").invoke(display) as? Int
            if (type != null) return type == 5 // Display.TYPE_VIRTUAL（@hide）
        } catch (_: Exception) {
        }
        return (display.flags and Display.FLAG_PRIVATE) != 0
    }

    private fun detectOccupied(ctx: Context): Boolean {
        try {
            val dm = ctx.getSystemService(Context.DISPLAY_SERVICE) as DisplayManager
            if (dm.displays.any { isVirtualDisplay(it) }) {
                return true
            }
        } catch (_: Exception) {
        }
        try {
            val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            if (am.mode == AudioManager.MODE_IN_CALL ||
                am.mode == AudioManager.MODE_IN_COMMUNICATION
            ) {
                return true
            }
            val now = System.currentTimeMillis()
            // 相机/麦克风短暂占用（人脸解锁、语音助手）不算，持续 1.5 秒才算
            if (cameraSince != 0L && now - cameraSince > 1500) return true
            if (am.activeRecordingConfigurations.isNotEmpty()) {
                if (micSince == 0L) micSince = now
                if (now - micSince > 1500) return true
            } else {
                micSince = 0L
            }
            if (Build.VERSION.SDK_INT < 26) return false
            val others = am.activePlaybackConfigurations.count {
                when (it.audioAttributes.usage) {
                    AudioAttributes.USAGE_MEDIA,
                    AudioAttributes.USAGE_GAME,
                    AudioAttributes.USAGE_ASSISTANCE_NAVIGATION_GUIDANCE,
                    AudioAttributes.USAGE_ALARM,
                    -> true
                    else -> false
                }
            }
            if (others > if (playing) 1 else 0) return true
        } catch (_: Exception) {
        }
        return false
    }

    /** 每秒查一次占用：占用立即缩圆形，结束连续两拍确认才回胶囊（防闪烁） */
    private fun pollOccupied() {
        val ctx = appCtx ?: return
        if (!shown) return
        val raw = detectOccupied(ctx)
        if (raw) {
            clearPolls = 0
            if (!occupied) setOccupied(ctx, true)
        } else if (occupied) {
            clearPolls++
            if (clearPolls >= 2) {
                clearPolls = 0
                setOccupied(ctx, false)
            }
        }
    }

    private fun setOccupied(ctx: Context, value: Boolean) {
        occupied = value
        applyCollapsedForm()
        if (expanded) return
        val v = root ?: return
        val p = v.layoutParams as? WindowManager.LayoutParams ?: return
        val wasRight = p.x + p.width >= screenW(ctx) - dp(ctx, 2f)
        p.width = curW(ctx)
        p.height = curH(ctx)
        if (p.y <= topY(ctx) + dp(ctx, 24f)) {
            // 在顶部：占用挪摄像头旁边，结束回胶囊吸附正中间
            p.y = topY(ctx)
            try {
                wm?.updateViewLayout(v, p)
            } catch (_: Exception) {
            }
            animateTo(topCollapsedX(ctx), p.y)
        } else {
            if (wasRight) p.x = screenW(ctx) - p.width
            try {
                wm?.updateViewLayout(v, p)
            } catch (_: Exception) {
            }
        }
        ensureOnScreen()
    }

    private fun animateTo(tx: Int, ty: Int) {
        val v = root ?: return
        val p = v.layoutParams as? WindowManager.LayoutParams ?: return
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

    /** 尺寸/位置钳回当前屏幕（旋转、分屏、形态切换后统一收口） */
    private fun ensureOnScreen() {
        val ctx = appCtx ?: return
        val v = root ?: return
        if (!shown) return
        val p = v.layoutParams as? WindowManager.LayoutParams ?: return
        val w = curW(ctx)
        val h = curH(ctx)
        val nx = p.x.coerceIn(0, max(0, screenW(ctx) - w))
        val ny = p.y.coerceIn(minY(ctx), max(minY(ctx), screenH(ctx) - h))
        if (p.width != w || p.height != h || p.x != nx || p.y != ny) {
            p.width = w
            p.height = h
            p.x = nx
            p.y = ny
            try {
                wm?.updateViewLayout(v, p)
            } catch (_: Exception) {
            }
        }
    }

    /** 点按切换胶囊/大卡片：展开记住胶囊锚点，收回原样回位 */
    private fun toggleExpanded(ctx: Context) {
        val v = root ?: return
        val p = v.layoutParams as? WindowManager.LayoutParams ?: return
        if (!expanded) {
            anchorX = p.x
            anchorY = p.y
            expanded = true
            collapsedView?.visibility = View.GONE
            circleView?.visibility = View.GONE
            cardView?.visibility = View.VISIBLE
            closeBtn?.visibility = View.VISIBLE
            p.width = curW(ctx)
            p.height = curH(ctx)
            p.x = (screenW(ctx) - p.width) / 2
            // 顶部胶囊展开：卡片贴最上边（照截图）；贴边胶囊展开：就近钳回屏内
            p.y = if (anchorY <= topY(ctx) + dp(ctx, 24f)) {
                dp(ctx, 6f)
            } else {
                anchorY.coerceIn(0, max(0, screenH(ctx) - p.height))
            }
            expandCardX = p.x
            expandCardY = p.y
            renderProgress()
        } else {
            val cardMoved = p.x != expandCardX || p.y != expandCardY
            expanded = false
            applyCollapsedForm()
            cardView?.visibility = View.GONE
            closeBtn?.visibility = View.GONE
            p.width = curW(ctx)
            p.height = curH(ctx)
            if (cardMoved) {
                // 卡片被拖走过：胶囊落到卡片所在侧/高度，不回旧锚点
                val centerX = p.x + cardW(ctx) / 2
                p.x = when {
                    p.y <= dp(ctx, 24f) -> topCollapsedX(ctx)
                    centerX < screenW(ctx) / 2 -> 0
                    else -> screenW(ctx) - p.width
                }
                p.y = if (p.y <= dp(ctx, 24f)) {
                    topY(ctx)
                } else {
                    p.y.coerceIn(topY(ctx), max(topY(ctx), screenH(ctx) - p.height))
                }
                if (!occupied) savePos(ctx, p.x, p.y)
            } else if (anchorY <= topY(ctx) + dp(ctx, 24f)) {
                // 顶部展开的：占用状态可能已变，按当前形态回位（圆形旁边/胶囊正中间）
                p.x = topCollapsedX(ctx)
                p.y = topY(ctx)
            } else {
                p.x = anchorX.coerceIn(0, max(0, screenW(ctx) - p.width))
                p.y = anchorY.coerceIn(
                    topY(ctx), max(topY(ctx), screenH(ctx) - p.height),
                )
            }
        }
        try {
            wm?.updateViewLayout(v, p)
        } catch (_: Exception) {
        }
    }

    /** 松手吸附：上边区域回顶部正中间，其余吸附最近左/右边 */
    private fun snap(ctx: Context) {
        val v = root ?: return
        val p = v.layoutParams as? WindowManager.LayoutParams ?: return
        val w = curW(ctx)
        val h = curH(ctx)
        val centerY = p.y + h / 2
        val (tx, ty) = if (centerY < screenH(ctx) * 0.18f) {
            Pair(
                if (expanded) (screenW(ctx) - w) / 2 else topCollapsedX(ctx),
                if (expanded) dp(ctx, 6f) else topY(ctx),
            )
        } else {
            val left = p.x + w / 2 < screenW(ctx) / 2
            Pair(
                if (left) 0 else screenW(ctx) - w,
                p.y.coerceIn(minY(ctx), max(minY(ctx), screenH(ctx) - h)),
            )
        }
        if (!expanded && !occupied) savePos(ctx, tx, ty) // 圆形避让位不记，免得污染胶囊位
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

    /** 固定 dp 字号：系统字体放大不撑裁卡片按钮（审计小项） */
    private fun fixedText(ctx: Context, sizeDp: Float, color: Int): TextView =
        TextView(ctx).apply {
            setTextColor(color)
            setTextSize(TypedValue.COMPLEX_UNIT_DIP, sizeDp)
            isClickable = false
            isFocusable = false
        }

    private fun ctrlBtn(ctx: Context, text: String, action: String, sizeDp: Float): TextView =
        fixedText(ctx, sizeDp, Color.WHITE).apply {
            this.text = text
            gravity = Gravity.CENTER
            layoutParams = LinearLayout.LayoutParams(
                0, LinearLayout.LayoutParams.MATCH_PARENT, 1f,
            )
            hitTargets.add(this to action)
        }

    private fun build(ctx: Context) {
        val d = ctx.resources.displayMetrics.density
        // ---- 收起态：黑胶囊，左小封面右声波 ----
        val capsule = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(ctx, 6f), 0, dp(ctx, 8f), 0)
            background = GradientDrawable().apply {
                setColor(Color.BLACK)
                cornerRadius = dp(ctx, 23f).toFloat()
            }
        }
        val coverBox = FrameLayout(ctx).apply {
            layoutParams = LinearLayout.LayoutParams(dp(ctx, 26f), dp(ctx, 26f))
        }
        val cCover = roundCover(ctx, dp(ctx, 26f), dp(ctx, 7f).toFloat())
        val note = fixedText(ctx, 13f, Color.WHITE).apply {
            text = "♪"
            gravity = Gravity.CENTER
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            )
        }
        coverBox.addView(cCover)
        coverBox.addView(note)
        capsule.addView(coverBox)
        val marquee = MarqueeView(ctx).apply {
            layoutParams = LinearLayout.LayoutParams(0, dp(ctx, 20f), 1f).apply {
                marginStart = dp(ctx, 6f)
                marginEnd = dp(ctx, 4f)
            }
        }
        capsule.addView(marquee)
        val wave = WaveView(ctx).apply {
            layoutParams = LinearLayout.LayoutParams(dp(ctx, 28f), dp(ctx, 20f))
        }
        capsule.addView(wave)

        // ---- 占用避让态：圆形小封面（别的应用占灵动岛时挪到摄像头旁边）----
        val circle = FrameLayout(ctx).apply {
            visibility = View.GONE
            background = GradientDrawable().apply {
                setColor(Color.BLACK)
                shape = GradientDrawable.OVAL
            }
        }
        val oCover = roundCover(ctx, dp(ctx, 40f), dp(ctx, 20f).toFloat())
        oCover.layoutParams = FrameLayout.LayoutParams(dp(ctx, 40f), dp(ctx, 40f)).apply {
            gravity = Gravity.CENTER
        }
        val oNote = fixedText(ctx, 16f, Color.WHITE).apply {
            text = "♪"
            gravity = Gravity.CENTER
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            )
        }
        circle.addView(oCover)
        circle.addView(oNote)

        // ---- 大卡片形态：占满宽度 ----
        val card = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            visibility = View.GONE
            setPadding(dp(ctx, 20f), dp(ctx, 18f), dp(ctx, 20f), dp(ctx, 10f))
            background = GradientDrawable(
                GradientDrawable.Orientation.TOP_BOTTOM,
                intArrayOf(Color.BLACK, Color.parseColor("#0C2B2B")),
            ).apply { cornerRadius = dp(ctx, 32f).toFloat() }
        }
        val topRow = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val kCover = roundCover(ctx, dp(ctx, 64f), dp(ctx, 12f).toFloat())
        kCover.layoutParams = LinearLayout.LayoutParams(dp(ctx, 64f), dp(ctx, 64f))
        val textCol = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f,
            ).apply { marginStart = dp(ctx, 14f); marginEnd = dp(ctx, 34f) }
        }
        val tv = fixedText(ctx, 20f, Color.WHITE).apply {
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            typeface = android.graphics.Typeface.DEFAULT_BOLD
        }
        val av = fixedText(ctx, 14f, Color.parseColor("#B9B9BE")).apply {
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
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
                dp(ctx, 22f),
            ).apply { topMargin = dp(ctx, 12f) }
        }
        val posTime = fixedText(ctx, 12f, Color.parseColor("#D8D8DC")).apply {
            layoutParams = LinearLayout.LayoutParams(dp(ctx, 44f), LinearLayout.LayoutParams.WRAP_CONTENT)
        }
        val bar = ProgressBar(ctx, null, android.R.attr.progressBarStyleHorizontal).apply {
            max = 1000
            isClickable = false
            progressTintList = android.content.res.ColorStateList.valueOf(Color.WHITE)
            progressBackgroundTintList = android.content.res.ColorStateList.valueOf(
                Color.parseColor("#4A4A4E"),
            )
            layoutParams = LinearLayout.LayoutParams(
                0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f,
            )
        }
        val durTime = fixedText(ctx, 12f, Color.parseColor("#D8D8DC")).apply {
            gravity = Gravity.END
            layoutParams = LinearLayout.LayoutParams(dp(ctx, 44f), LinearLayout.LayoutParams.WRAP_CONTENT)
        }
        progRow.addView(posTime)
        progRow.addView(bar)
        progRow.addView(durTime)
        card.addView(progRow)

        val ctrlRow = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(ctx, 52f),
            ).apply { topMargin = dp(ctx, 4f) }
        }
        // 底排左下应用图标（点按拉起 app），其后上一首/暂停播放/下一首/收藏
        val iconBox = FrameLayout(ctx).apply {
            layoutParams = LinearLayout.LayoutParams(
                0, LinearLayout.LayoutParams.MATCH_PARENT, 1f,
            )
            isClickable = false
        }
        val appIcon = ImageView(ctx).apply {
            isClickable = false
            val size = dp(ctx, 40f)
            layoutParams = FrameLayout.LayoutParams(size, size).apply {
                gravity = Gravity.CENTER
            }
            clipToOutline = true
            outlineProvider = object : android.view.ViewOutlineProvider() {
                override fun getOutline(view: View, outline: android.graphics.Outline) {
                    outline.setRoundRect(0, 0, view.width, view.height, dp(ctx, 10f).toFloat())
                }
            }
            try {
                setImageDrawable(ctx.packageManager.getApplicationIcon(ctx.packageName))
            } catch (_: Exception) {
            }
        }
        iconBox.addView(appIcon)
        hitTargets.add(iconBox to "open")
        ctrlRow.addView(iconBox)
        val prev = ctrlBtn(ctx, "⏮", "prev", 24f)
        val play = ctrlBtn(ctx, "❚❚", "play", 28f)
        val next = ctrlBtn(ctx, "⏭", "next", 24f)
        val fav = ctrlBtn(ctx, "♡", "fav", 26f)
        ctrlRow.addView(prev)
        ctrlRow.addView(play)
        ctrlRow.addView(next)
        ctrlRow.addView(fav)
        card.addView(ctrlRow)

        // ---- 根：拖动/点按统一判定（按钮不自己消费，从按钮排起手拖不误切歌）----
        val panel = FrameLayout(ctx).apply {
            isClickable = true
            isFocusable = false
        }
        panel.addView(
            capsule,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ),
        )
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
        // 大卡片右上角关闭按钮：退出应用、停音乐（Dart 走 AppShutdown）
        val close = fixedText(ctx, 15f, Color.WHITE).apply {
            text = "✕"
            gravity = Gravity.CENTER
            visibility = View.GONE
            background = GradientDrawable().apply {
                setColor(Color.parseColor("#33FFFFFF"))
                shape = GradientDrawable.OVAL
            }
        }
        panel.addView(
            close,
            FrameLayout.LayoutParams(dp(ctx, 34f), dp(ctx, 34f)).apply {
                gravity = Gravity.TOP or Gravity.END
                topMargin = dp(ctx, 10f)
                marginEnd = dp(ctx, 12f)
            },
        )
        hitTargets.add(close to "close")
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
                                    minY(ctx),
                                    max(minY(ctx), screenH(ctx) - curH(ctx)),
                                ),
                        )
                    }
                    true
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    if (dragged) {
                        snap(ctx)
                    } else if (e.actionMasked == MotionEvent.ACTION_UP) {
                        val action = if (expanded) hitAction(e.rawX, e.rawY) else null
                        if (action != null) {
                            if (action == "open") {
                                openApp(ctx)
                            } else if (action == "close") {
                                actionHandler?.invoke(action)
                                hide()
                            } else {
                                actionHandler?.invoke(action)
                            }
                        } else {
                            toggleExpanded(ctx)
                        }
                    }
                    true
                }
                else -> false
            }
        }
        root = panel
        collapsedView = capsule
        circleView = circle
        circleCover = oCover
        circleNote = oNote
        cardView = card
        closeBtn = close
        capsuleCover = cCover
        capsuleNote = note
        waveView = wave
        marqueeView = marquee
        cardCover = kCover
        titleView = tv
        artistView = av
        playBtn = play
        favBtn = fav
        progressBar = bar
        posTimeView = posTime
        durTimeView = durTime
    }

    /** 点按落点命中底排按钮才算按钮动作（起手与松手同区、未拖动时才走到这里） */
    private fun hitAction(rawX: Float, rawY: Float): String? {
        val loc = IntArray(2)
        for ((view, action) in hitTargets) {
            if (!view.isShown) continue
            view.getLocationOnScreen(loc)
            if (rawX >= loc[0] && rawX < loc[0] + view.width &&
                rawY >= loc[1] && rawY < loc[1] + view.height
            ) {
                return action
            }
        }
        return null
    }

    private fun openApp(ctx: Context) {
        try {
            val i = ctx.packageManager.getLaunchIntentForPackage(ctx.packageName)
            i?.addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP,
            )
            if (i != null) ctx.startActivity(i)
        } catch (_: Exception) {
        }
    }

    private fun fmt(ms: Long): String {
        val s = max(0L, ms / 1000)
        return "%02d:%02d".format(s / 60, s % 60)
    }

    private fun renderProgress() {
        progressBar?.progress =
            if (durMs > 0) (posMs * 1000 / durMs).toInt().coerceIn(0, 1000) else 0
        posTimeView?.text = fmt(posMs)
        durTimeView?.text = fmt(durMs)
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
        waveView?.playing = playing
        waveView?.invalidate()
        marqueeView?.setSong(title, artist)
        renderProgress()
        if (cover.isNullOrEmpty()) {
            requestedCover = null
            loadedCover = null
            coverFailCount = 0
            main.removeCallbacks(coverRetry)
            capsuleCover?.setImageDrawable(null)
            circleCover?.setImageDrawable(null)
            cardCover?.setImageDrawable(null)
            capsuleNote?.visibility = View.VISIBLE
            circleNote?.visibility = View.VISIBLE
            return
        }
        if (cover == loadedCover) return
        if (cover != requestedCover) {
            // 换歌先清旧封面：新封面没下来显 ♪，不再一直挂上一首的
            requestedCover = cover
            loadedCover = null
            coverFailCount = 0
            main.removeCallbacks(coverRetry)
            capsuleCover?.setImageDrawable(null)
            circleCover?.setImageDrawable(null)
            cardCover?.setImageDrawable(null)
            capsuleNote?.visibility = View.VISIBLE
            circleNote?.visibility = View.VISIBLE
        }
        loadCover(cover)
    }

    private fun loadCover(cover: String) {
        if (coverInFlight || cover == loadedCover) return
        val c = appCtx ?: return
        coverInFlight = true
        pool.execute {
            var bmp: Bitmap? = null
            try {
                val raw = when {
                    cover.startsWith("http://") || cover.startsWith("https://") ->
                        BitmapFactory.decodeStream(URL(cover).openStream())
                    cover.startsWith("file://") ->
                        BitmapFactory.decodeFile(Uri.parse(cover).path ?: "")
                    else -> BitmapFactory.decodeFile(File(cover).absolutePath)
                }
                if (raw != null) {
                    val size = min(max(dp(c, 64f) * 2, 1), 256)
                    bmp = Bitmap.createScaledBitmap(raw, size, size, true)
                }
            } catch (_: Exception) {
                bmp = null
            }
            val result = bmp
            main.post {
                coverInFlight = false
                if (cover != requestedCover) {
                    // 加载期间换了歌：接着下新封面，不等下一次进度推送
                    requestedCover?.let { loadCover(it) }
                    return@post
                }
                if (result != null) {
                    loadedCover = cover
                    coverFailCount = 0
                    capsuleCover?.setImageBitmap(result)
                    circleCover?.setImageBitmap(result)
                    cardCover?.setImageBitmap(result)
                    capsuleNote?.visibility = View.GONE
                    circleNote?.visibility = View.GONE
                } else if (shown) {
                    // 下载失败退避重试（4/8/16/30 秒），不再一次失败永久挂旧图/空图
                    coverFailCount++
                    val delay = min(30_000L, 4_000L shl min(coverFailCount - 1, 3))
                    main.removeCallbacks(coverRetry)
                    main.postDelayed(coverRetry, delay)
                }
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

    /**
     * 胶囊中间歌名-演唱者跑马灯：文字比胶囊中间区宽时流动滚动（两份文字首尾相接
     * 无缝循环），放得下时居中静止；advance 只在播放时由 ticker 调用，暂停停在原处。
     */
    class MarqueeView(ctx: Context) : View(ctx) {
        private var text: String = ""
        private var offset = 0f
        private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            textSize = 11f * ctx.resources.displayMetrics.density
        }
        private val gap = 28f * ctx.resources.displayMetrics.density
        private val step = 0.9f * ctx.resources.displayMetrics.density

        fun setSong(title: String, artist: String) {
            val t = listOf(title.trim(), artist.trim())
                .filter { it.isNotEmpty() }.joinToString(" - ")
            if (t != text) {
                text = t
                offset = 0f
                invalidate()
            }
        }

        fun advance() {
            if (text.isEmpty() || width == 0) return
            val tw = paint.measureText(text)
            if (tw <= width) return
            offset += step
            if (offset >= tw + gap) offset -= tw + gap
            invalidate()
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            if (text.isEmpty()) return
            val tw = paint.measureText(text)
            val fm = paint.fontMetrics
            val y = height / 2f - (fm.ascent + fm.descent) / 2f
            if (tw <= width) {
                canvas.drawText(text, (width - tw) / 2f, y, paint)
            } else {
                canvas.drawText(text, -offset, y, paint)
                canvas.drawText(text, -offset + tw + gap, y, paint)
            }
        }
    }

    /** 声波：播放时柱高起伏，暂停静止（照截图右侧声波） */
    class WaveView(ctx: Context) : View(ctx) {
        var playing: Boolean = false
        private var phase = 0f
        private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.parseColor("#2EE6A8")
            style = Paint.Style.FILL
        }

        fun advance() {
            phase += 0.55f
            invalidate()
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            val bars = 5
            val barW = width * 0.11f
            val gap = (width - barW * bars) / (bars - 1)
            val still = floatArrayOf(0.35f, 0.65f, 1f, 0.6f, 0.4f)
            for (i in 0 until bars) {
                val frac = if (playing) {
                    0.3f + 0.7f * abs(sin(phase + i * 1.15f))
                } else {
                    still[i]
                }
                val h = max(barW, height * frac)
                val left = i * (barW + gap)
                val top = (height - h) / 2f
                canvas.drawRoundRect(
                    RectF(left, top, left + barW, top + h),
                    barW / 2f, barW / 2f, paint,
                )
            }
        }
    }
}
