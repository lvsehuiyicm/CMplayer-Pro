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
import android.graphics.Rect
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
import android.media.MediaMetadataRetriever
import android.view.Display
import android.view.WindowInsets
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin

/**
 * 后台灵动岛悬浮窗（xu 2026-12-18 发图定版）：收起态就是系统灵动岛本身
 * 变长吸附在摄像头上——约 38% 屏宽黑岛，左边小封面、中间歌名-演唱者
 * 流动（播放时滚、暂停停）、右边蓝色声波；
 * 点按展开占满宽度的大卡片（左上封面、歌名歌手、进度条两边时间、
 * 底排应用图标/上一首/暂停播放/下一首/收藏，右上角关闭退出应用）；
 * 点卡片非按钮区或应用图标打开应用进正在播放页（不再点卡片收回）；
 * 拖动移动、松手吸附。控制动作经 [actionHandler] 回 Dart 接现有播放器/我喜欢。
 * 别的应用占用灵动岛时（录屏/投屏虚拟屏、通话、相机/麦克风占用、其他应用
 * 媒体播放，见 [detectOccupied]）胶囊缩成 32dp 圆形小封面、与占用岛同高
 * 紧挨其左侧，占用结束回胶囊吸附；点圆形展开大卡照旧。导航/计时器/充电等
 * 系统岛状态 Android 无公开接口、其他应用媒体会话需通知使用权，均检测不到，
 * 不假装。暂停超过一分钟自动关闭由 Dart 侧计时（MusicController），恢复播放
 * 重新呈现。本地歌经 localPath 传文件路径，原生抽内嵌封面/标题/歌手/时长
 * 元数据（缺失时文件名兜底清洗），胶囊/圆形/大卡三形态同步。
 *
 * 位置：视觉胶囊/圆形只有 32dp 高，真正贴进摄像头灵动岛黑区（顶边/高度与
 * 系统岛一致，见 [islandTopY]），不再为触摸把视觉放低悬在状态栏下边。
 * 点胶囊本身（xu 2026-12-18 真机：0.0.71 点胶囊没反应、点下边才有效）：
 * 普通悬浮窗 TYPE_APPLICATION_OVERLAY 层级在状态栏之下，状态栏区内的
 * 触摸归系统状态栏，扩大透明区只能让下边能点、胶囊本身永远点不到。
 * 开了无障碍服务（IslandAccessibilityService，只借层级不读屏）时窗口
 * 升 TYPE_ACCESSIBILITY_OVERLAY 盖在状态栏之上，点胶囊本身就展开；
 * 没开回落普通悬浮窗，窗口比视觉高得多（168dp、左右各扩 32dp），
 * 下边/两侧透明区露在状态栏下接点按/拖动。卡片展开时点卡片外区域
 * （FLAG_WATCH_OUTSIDE_TOUCH 的 ACTION_OUTSIDE）变回胶囊。
 * 全部 UI 操作收口主线程。
 */
object IslandOverlay {
    private val main = Handler(Looper.getMainLooper())
    private val pool = java.util.concurrent.Executors.newSingleThreadExecutor()
    private var wm: WindowManager? = null
    private var appCtx: Context? = null
    /** 已连接的无障碍服务：非空时窗口升无障碍悬浮层盖状态栏 */
    private var accessibilityService: IslandAccessibilityService? = null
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
    /** 本地歌文件路径（Dart 传）与元数据缓存：只留最近一首，换歌重抽 */
    private var requestedLocalPath: String? = null
    private var localMetaPath: String? = null
    private var localMetaTitle: String? = null
    private var localMetaArtist: String? = null
    private var localMetaDurMs = 0L
    private var localMetaBitmap: Bitmap? = null
    private val localMetaInFlight = mutableSetOf<String>()
    /** 文件名尾部数字 ID 段（如 -328566-2000 / _328566） */
    private val numericTailRegex = Regex("""^(.*?)\s*[-_]\s*(\d+)$""")
    /** 最近一次 Dart 推送（元数据抽完按原参数重渲染，不等下一次进度推送） */
    private var lastTitle = ""
    private var lastArtist = ""
    private var lastCover: String? = null
    private var lastPlaying = false
    private var lastFav = false
    private var lastPosMs = 0L
    private var lastDurMs = 0L
    /** 灵动岛黑区几何缓存（按屏幕尺寸失效，旋转/分屏重算） */
    private var islandGeomW = -1
    private var islandGeomH = -1
    private var islandTopCached = -1
    private var islandCenterXCached = -1
    /** 上次钳位时的屏幕尺寸（旋转/分屏变化时顶部吸附位重新贴岛） */
    private var lastEnsureW = -1
    private var lastEnsureH = -1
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
    /** 占用结束首个「已空」读数的时刻：连续确认还须跨够时间，
     *  show 每秒推送与 poll 每秒轮询背靠背读到同一瞬时空缺不算两拍 */
    private var clearSinceMs = 0L
    /** 手指正按着岛：占用翻转先挂起，松手再落，免得窗口在手指下
     *  变宽/挪位、拖动锚点与手指错位 */
    private var touchActive = false
    private var touchDownMs = 0L
    private var pendingOccupied: Boolean? = null
    private val unavailableCameras = mutableSetOf<String>()
    private var cameraSince = 0L
    private var micSince = 0L
    /** 其他媒体路数超阈值的起始时刻：持续够久才算占用（见 detectOccupied） */
    private var mediaSince = 0L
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

    /** 能画岛：悬浮窗权限或无障碍服务任一即可（无障碍层不需要悬浮窗权限） */
    fun isPermission(ctx: Context): Boolean =
        accessibilityService != null || Settings.canDrawOverlays(ctx)

    fun isAccessibilityEnabled(): Boolean = accessibilityService != null

    fun requestPermission(activity: Activity) {
        val i = Intent(
            Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
            Uri.parse("package:" + activity.packageName),
        )
        i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        activity.startActivity(i)
    }

    /** 跳无障碍设置页开启灵动岛服务（点胶囊本身需要盖过状态栏的层级） */
    fun requestAccessibility(activity: Activity) {
        try {
            val i = Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)
            i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            activity.startActivity(i)
        } catch (_: Exception) {
        }
    }

    fun onAccessibilityConnected(service: IslandAccessibilityService) {
        main.post {
            accessibilityService = service
            syncWindowLayer()
        }
    }

    fun onAccessibilityDisconnected(service: IslandAccessibilityService) {
        main.post {
            if (accessibilityService === service) {
                accessibilityService = null
                syncWindowLayer()
            }
        }
    }

    /** 当前应走的窗口层级：无障碍已连升无障碍悬浮层，否则普通悬浮窗 */
    private fun desiredType(): Int =
        if (accessibilityService != null) {
            WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY
        } else {
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        }

    /** 与层级配套的 WindowManager：无障碍层必须经服务上下文添加 */
    private fun managerFor(ctx: Context): WindowManager {
        val service = accessibilityService
        return if (service != null) {
            service.getSystemService(Context.WINDOW_SERVICE) as WindowManager
        } else {
            ctx.getSystemService(Context.WINDOW_SERVICE) as WindowManager
        }
    }

    /**
     * 层级变化时把已显示的岛换层重加（无障碍开关拨动当下生效，
     * 不等下次退后台）：位置/形态原样保留；回落普通悬浮窗且没
     * 悬浮窗权限时重加会失败，收岛等下次 show 再试，不留死窗。
     */
    private fun syncWindowLayer() {
        val ctx = appCtx ?: return
        val v = root ?: return
        if (!shown) return
        val p = v.layoutParams as? WindowManager.LayoutParams ?: return
        if (p.type == desiredType()) return
        val x = p.x
        val y = p.y
        try {
            wm?.removeView(v)
        } catch (_: Exception) {
        }
        val manager = managerFor(ctx)
        wm = manager
        val np = lp(ctx)
        np.x = x
        np.y = y
        try {
            manager.addView(v, np)
        } catch (_: Exception) {
            shown = false
            main.removeCallbacks(ticker)
        }
    }

    /** 退后台呈现（已显示则仅更新内容）；未授权静默跳过 */
    @JvmStatic
    fun show(
        ctx: Context, title: String, artist: String, cover: String?,
        playing: Boolean, fav: Boolean, posMs: Long, durMs: Long,
        localPath: String? = null,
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
                if (shown) {
                    // 已显示时 show 是每秒进度推送：占用更新与 pollOccupied
                    // 走同一套防闪烁确认，不许立即翻转把两拍确认清零绕过
                    applyOccupiedReading(c, nowOccupied)
                } else {
                    // 首次呈现没有旧形态可闪：直接按当前占用落形态/位置
                    occupied = nowOccupied
                    clearPolls = 0
                    clearSinceMs = 0L
                    touchActive = false
                    pendingOccupied = null
                    applyCollapsedForm()
                }
                apply(title, artist, cover, playing, fav, posMs, durMs, localPath)
                // 层级与配套 WindowManager 每拍对齐：无障碍刚开/刚关
                // 时已显示的岛换层重加，没显示时新加直接走对层级
                syncWindowLayer()
                val manager = managerFor(c)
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
        localPath: String? = null,
    ) {
        if (!shown) return
        main.post {
            if (shown) {
                try {
                    apply(title, artist, cover, playing, fav, posMs, durMs, localPath)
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
            wm = null // 下次 show 按当时层级重新取配套 WindowManager
            expanded = false
            occupied = false
            clearPolls = 0
            clearSinceMs = 0L
            touchActive = false
            pendingOccupied = null
            requestedLocalPath = null // 迟到的元数据抽取完成不再重渲染死岛
            collapsedView?.visibility = View.VISIBLE
            circleView?.visibility = View.GONE
            cardView?.visibility = View.GONE
            closeBtn?.visibility = View.GONE
        }
    }

    private fun dp(ctx: Context, v: Float): Int =
        (v * ctx.resources.displayMetrics.density).toInt()

    /** 黑岛宽约 38% 屏宽（xu 发图定版：系统岛变长吸附摄像头） */
    private fun capsuleW(ctx: Context): Int = (screenW(ctx) * 0.38f).toInt()
    /** 视觉高 32dp：胶囊与占用圆形同高，与状态栏灵动岛一致 */
    private fun visualH(ctx: Context): Int = dp(ctx, 32f)
    /** 收起态窗口高 168dp：视觉贴顶 32dp，下边 136dp 透明区接触摸，
     *  露到状态栏下约 120dp（0.0.70 的 88dp 窗口 xu 真机仍点不动：
     *  点岛本身在状态栏区被系统吃掉，可摸区必须大幅向下扩） */
    private fun touchH(ctx: Context): Int = dp(ctx, 168f)
    /** 胶囊触摸窗宽：视觉宽左右各扩 32dp 透明区，点岛边缘一带也摸得到 */
    private fun capsuleTouchW(ctx: Context): Int = capsuleW(ctx) + dp(ctx, 64f)
    private fun circleVisualD(ctx: Context): Int = dp(ctx, 32f)
    /** 圆形窗口宽 120dp：视觉 32dp 居中，两侧大块透明扩大触摸 */
    private fun circleTouchW(ctx: Context): Int = dp(ctx, 120f)
    private fun collapsedW(ctx: Context): Int =
        if (occupied) circleTouchW(ctx) else capsuleTouchW(ctx)
    private fun cardW(ctx: Context): Int = screenW(ctx) - dp(ctx, 16f)
    private fun cardH(ctx: Context): Int = dp(ctx, 184f)
    private fun curW(ctx: Context): Int = if (expanded) cardW(ctx) else collapsedW(ctx)
    private fun curH(ctx: Context): Int = if (expanded) cardH(ctx) else touchH(ctx)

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

    /**
     * 灵动岛黑区几何（顶边 y + 中心 x）：优先摄像头挖孔矩形——黑岛与挖孔
     * 同心、32dp 视觉高居中盖住挖孔，真正贴进黑区融为一体；挖孔不在
     * 屏幕中部（左上打孔机）或拿不到时，中心回屏幕正中，顶边按状态栏
     * 高度居中推算并钳在 6~12dp（系统岛顶边距的常见范围）。
     * 结果按屏幕尺寸缓存，旋转/分屏尺寸变自动重算。
     */
    private fun islandGeom(ctx: Context): Pair<Int, Int> {
        val w = screenW(ctx)
        val h = screenH(ctx)
        if (w == islandGeomW && h == islandGeomH && islandTopCached >= 0) {
            return Pair(islandTopCached, islandCenterXCached)
        }
        var centerX = w / 2
        var centerY: Int? = null
        var statusH = statusBarHeight(ctx)
        val manager = wm
        if (manager != null && Build.VERSION.SDK_INT >= 30) {
            try {
                val insets = manager.currentWindowMetrics.windowInsets
                val statusTop = insets.getInsets(WindowInsets.Type.statusBars()).top
                if (statusTop > 0) statusH = statusTop
                val rects: List<Rect> =
                    insets.displayCutout?.boundingRects ?: emptyList()
                // 取最靠近屏幕正中、且像顶部挖孔（贴顶边、高宽合理）的矩形
                val cut = rects
                    .filter {
                        !it.isEmpty && it.top <= dp(ctx, 16f) &&
                            it.height() in 1..dp(ctx, 64f) &&
                            it.width() in 1..w / 2
                    }
                    .minByOrNull { abs(it.centerX() - w / 2) }
                if (cut != null) {
                    if (abs(cut.centerX() - w / 2) <= w / 5) {
                        centerX = cut.centerX()
                    }
                    centerY = cut.centerY()
                }
            } catch (_: Exception) {
            }
        }
        val top = if (centerY != null) {
            (centerY - visualH(ctx) / 2)
                .coerceIn(dp(ctx, 4f), dp(ctx, 16f))
        } else {
            ((statusH - visualH(ctx)) / 2)
                .coerceIn(dp(ctx, 6f), dp(ctx, 12f))
        }
        islandGeomW = w
        islandGeomH = h
        islandTopCached = top
        islandCenterXCached = centerX
        return Pair(top, centerX)
    }

    /** 顶部吸附位 y：视觉黑岛顶边与系统灵动岛一致（窗口透明区在下边） */
    private fun topY(ctx: Context): Int = islandGeom(ctx).first

    private fun islandCenterX(ctx: Context): Int = islandGeom(ctx).second

    private fun minY(ctx: Context): Int = if (expanded) 0 else topY(ctx)

    /**
     * 默认位：黑岛吸附摄像头与灵动岛融为一体（中心对挖孔、顶边同高）；
     * 拖过则用记住的位置。v6 起视觉 32dp 贴岛高、宽约 38% 屏宽，旧坐标
     * （v5 152dp 宽悬状态栏下、更早 176/88dp）一律迁移：顶部吸附位按
     * 新几何重新贴岛（不沿用旧 y，否则还悬在状态栏下边），贴边位按
     * 所在侧换算到新宽度。占用态首现同理：顶部直接落占用岛左侧同高，
     * 贴边按所在侧落圆形位，不拿胶囊坐标硬套圆形。
     */
    private fun defaultPos(ctx: Context): Pair<Int, Int> {
        val prefs = ctx.getSharedPreferences("island_overlay", Context.MODE_PRIVATE)
        val centered = Pair(topCollapsedX(ctx), topY(ctx))
        val hasSaved = prefs.getBoolean("v6", false) ||
            prefs.getBoolean("v5", false) || prefs.getBoolean("v4", false) ||
            prefs.getBoolean("v3", false)
        if (!hasSaved) return centered
        val savedX = prefs.getInt("x", centered.first)
        val savedY = prefs.getInt("y", topY(ctx))
        if (!prefs.getBoolean("v6", false)) {
            // 旧版顶部吸附 y 在状态栏下边（旧 topY=status-14dp），
            // 64dp 内都算顶部吸附，迁移到新岛高重新居中
            val migrated = if (savedY <= dp(ctx, 64f)) {
                centered
            } else {
                val oldW = when {
                    prefs.getBoolean("v5", false) -> dp(ctx, 152f)
                    prefs.getBoolean("v4", false) -> dp(ctx, 88f)
                    else -> dp(ctx, 176f)
                }
                val wasRight = savedX + oldW / 2 > screenW(ctx) / 2
                Pair(
                    if (wasRight) screenW(ctx) - curW(ctx) else 0,
                    savedY.coerceIn(
                        topY(ctx), max(topY(ctx), screenH(ctx) - curH(ctx)),
                    ),
                )
            }
            if (!occupied) savePos(ctx, migrated.first, migrated.second)
            return migrated
        }
        if (savedY <= topY(ctx) + dp(ctx, 24f)) return centered
        // 贴边位：按保存时胶囊所在侧落当前形态（占用圆形/胶囊）同侧
        val wasRight = savedX + capsuleW(ctx) / 2 > screenW(ctx) / 2
        return Pair(
            if (wasRight) screenW(ctx) - curW(ctx) else 0,
            savedY.coerceIn(minY(ctx), max(minY(ctx), screenH(ctx) - curH(ctx))),
        )
    }

    private fun savePos(ctx: Context, x: Int, y: Int) {
        ctx.getSharedPreferences("island_overlay", Context.MODE_PRIVATE)
            .edit().putBoolean("v6", true).putInt("x", x).putInt("y", y).apply()
    }

    /**
     * 顶部收起态窗口 x：无占用黑岛中心对摄像头挖孔吸附；被占用时
     * 32dp 圆形与占用岛同高、紧挨其左侧——占用岛（录屏胶囊）约
     * 180dp 宽居中，圆形视觉右沿 = 岛中心-90dp-6dp 间隙，窗口
     * 再减左侧 4dp 透明扩大区。不再压左上角时间。
     */
    private fun topCollapsedX(ctx: Context): Int =
        if (occupied) {
            // 视觉左沿至少让开左上时间区（约 64dp），窄屏上宁可与
            // 占用岛边缘微叠，也不压住时间（0.0.69 截图压 10:41）
            val visualLeft = max(
                dp(ctx, 64f),
                islandCenterX(ctx) - dp(ctx, 90f) -
                    circleVisualD(ctx) - dp(ctx, 6f),
            )
            max(0, visualLeft - (circleTouchW(ctx) - circleVisualD(ctx)) / 2)
        } else {
            (islandCenterX(ctx) - capsuleTouchW(ctx) / 2)
                .coerceIn(0, max(0, screenW(ctx) - capsuleTouchW(ctx)))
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
        mediaSince = 0L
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
     * 是否录屏/投屏的虚拟屏（0.0.70 收紧，xu 真机误判实锤：开着 VPN
     * 没录屏，岛被误判占用缩成左上大黑圆压时间）：公开 SDK 没有
     * Display.FLAG_VIRTUAL，虚拟屏是 Display.TYPE_VIRTUAL(5)，但
     * getType()/TYPE_VIRTUAL 都是 @hide，只能反射读 type 比对数值 5。
     * 光是虚拟屏不够——VPN/分身/平行空间/系统流体云常驻虚拟屏不占岛，
     * 必须同时是「整屏级」尺寸（录屏镜像与本机同分辨率、投屏至少
     * 720p 级大画面）才算真占用；小尺寸虚拟屏一律不算。反射被系统
     * 拦时不再拿 FLAG_PRIVATE 兜底（常驻私有虚拟屏正是误判来源），
     * 只认整屏级尺寸的非默认屏。默认屏永不算。
     */
    private fun isVirtualDisplay(ctx: Context, display: Display): Boolean {
        if (display.displayId == Display.DEFAULT_DISPLAY) return false
        val name = (display.name ?: "").lowercase()
        if (name.contains("vpn") || name.contains("tun") ||
            name.contains("clone") || name.contains("parallel") ||
            name.contains("island") || name.contains("fluid")
        ) {
            return false
        }
        // 整屏级尺寸：与默认屏真实像素比，短边至少 720px 且面积
        // 至少默认屏四成（录屏同分辨率命中、投屏 720p/1080p 命中，
        // VPN/分身/流体云的小虚拟屏不命中）
        val dm = ctx.getSystemService(Context.DISPLAY_SERVICE) as DisplayManager
        val def = dm.getDisplay(Display.DEFAULT_DISPLAY) ?: return false
        val defSize = android.graphics.Point()
        @Suppress("DEPRECATION")
        def.getRealSize(defSize)
        val size = android.graphics.Point()
        @Suppress("DEPRECATION")
        display.getRealSize(size)
        if (size.x <= 0 || size.y <= 0) return false
        val shortSide = min(size.x, size.y)
        val areaRatio = (size.x.toLong() * size.y) /
            max(1L, defSize.x.toLong() * defSize.y).toDouble()
        if (shortSide < 720 || areaRatio < 0.4) return false
        try {
            val type = Display::class.java.getMethod("getType").invoke(display) as? Int
            if (type != null) return type == 5 // Display.TYPE_VIRTUAL（@hide）
        } catch (_: Exception) {
        }
        // 反射被拦：整屏级非默认屏本身已足够像录屏/投屏镜像
        return true
    }

    private fun detectOccupied(ctx: Context): Boolean {
        try {
            val dm = ctx.getSystemService(Context.DISPLAY_SERVICE) as DisplayManager
            if (dm.displays.any { isVirtualDisplay(ctx, it) }) {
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
            // 相机/麦克风短暂占用（人脸解锁、语音助手）不算，持续 4 秒才算
            // （0.0.70 收紧：1.5 秒太容易把常驻/短暂占用误判成占岛）
            if (cameraSince != 0L && now - cameraSince > 4000) return true
            if (am.activeRecordingConfigurations.isNotEmpty()) {
                if (micSince == 0L) micSince = now
                if (now - micSince > 4000) return true
            } else {
                micSince = 0L
            }
            if (Build.VERSION.SDK_INT < 26) return false
            val myUid = android.os.Process.myUid()
            val others = am.activePlaybackConfigurations.count { cfg ->
                // 自己那几路不算：getClientUid 是 @SystemApi，别人
                // 的配置匿名化为 -1、自己的保留真 uid，反射读得到就
                // 精确排除；读不到（-1/反射被拦）落回下面阈值+持续
                // 时间双保险，不把自己误判成别人（0.0.73，xu 退出
                // 再进岛又变圆形实锤：回前台收岛再退后台呈现那一拍，
                // 自己播放器+音频服务+残留配置叠到 3 路以上）
                val uid = try {
                    cfg.javaClass.getMethod("getClientUid")
                        .invoke(cfg) as? Int ?: -1
                } catch (_: Exception) {
                    -1
                }
                if (uid == myUid) {
                    false
                } else {
                    when (cfg.audioAttributes.usage) {
                        AudioAttributes.USAGE_MEDIA,
                        AudioAttributes.USAGE_GAME,
                        AudioAttributes.USAGE_ASSISTANCE_NAVIGATION_GUIDANCE,
                        AudioAttributes.USAGE_ALARM,
                        -> true
                        else -> false
                    }
                }
            }
            // 本应用自己播放就可能占 1~2 路配置（播放器+音频服务），
            // 暂停时配置也可能残留 1 路；阈值给足，宁可漏判别的软件
            // 单路播放，也不把自己误判成别人占岛缩成左上圆（0.0.70）。
            // 再加持续门槛：退出再进/切歌/缓冲那几秒自己新旧配置
            // 叠加的瞬时尖峰不算，超阈值持续 3 秒才真缩圆形；
            // 真占用（录屏/通话）走上面信号立即生效不受此限
            if (others > if (playing) 2 else 1) {
                if (mediaSince == 0L) mediaSince = now
                if (now - mediaSince > 3000) return true
            } else {
                mediaSince = 0L
            }
        } catch (_: Exception) {
        }
        return false
    }

    /** 每秒查一次占用，与 show 每秒推送共用 [applyOccupiedReading] */
    private fun pollOccupied() {
        val ctx = appCtx ?: return
        if (!shown) return
        // 松手事件万一丢失（窗口被系统回收等），按压标记不许永久
        // 挂起占用翻转：超 30 秒视为已松手，落挂起翻转
        if (touchActive &&
            System.currentTimeMillis() - touchDownMs > 30_000
        ) {
            touchActive = false
            applyPendingOccupied(ctx)
        }
        applyOccupiedReading(ctx, detectOccupied(ctx))
    }

    /**
     * 占用读数统一收口（poll 轮询与 show 每秒推送都走这里，防闪烁
     * 不被任一入口绕过）：占用出现立即缩圆形；占用结束须连续两次
     * 「已空」读数且跨够约一秒才回胶囊——show 与 poll 背靠背读到
     * 同一瞬时空缺只算一拍。手指正按着岛时确认照常累计、翻转先
     * 挂 [pendingOccupied]，松手由触摸处理落位，窗口不在手指下
     * 变宽/挪位；挂起期间读数翻回当前形态则取消挂起。
     */
    private fun applyOccupiedReading(ctx: Context, raw: Boolean) {
        if (raw == occupied) {
            clearPolls = 0
            clearSinceMs = 0L
            pendingOccupied = null
            return
        }
        if (raw) {
            clearPolls = 0
            clearSinceMs = 0L
            flipOccupied(ctx, true)
            return
        }
        val now = System.currentTimeMillis()
        if (clearPolls == 0) clearSinceMs = now
        clearPolls++
        if (clearPolls >= 2 && now - clearSinceMs >= 900) {
            clearPolls = 0
            clearSinceMs = 0L
            flipOccupied(ctx, false)
        }
    }

    /** 落占用翻转：拖动/按压中只挂起，松手再真翻（见触摸处理） */
    private fun flipOccupied(ctx: Context, value: Boolean) {
        if (touchActive) {
            pendingOccupied = value
        } else {
            pendingOccupied = null
            setOccupied(ctx, value)
        }
    }

    /** 松手落挂起的占用翻转（收岛后挂起已清，不复活死岛） */
    private fun applyPendingOccupied(ctx: Context) {
        val pending = pendingOccupied ?: return
        pendingOccupied = null
        if (shown && pending != occupied) setOccupied(ctx, pending)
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
            // 无障碍已连走无障碍悬浮层（盖状态栏，点胶囊本身有效），
            // 没开回落普通悬浮窗（点胶囊下边透明区展开）
            desiredType(),
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
                or WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL
                // 卡片展开时点卡片外区域收回胶囊（ACTION_OUTSIDE）
                or WindowManager.LayoutParams.FLAG_WATCH_OUTSIDE_TOUCH
                or WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS
                or WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT,
        )
        p.gravity = Gravity.TOP or Gravity.START
        // 窗口真进挖孔/状态栏区（默认模式会被系统避开挖孔、触摸区错位）
        if (Build.VERSION.SDK_INT >= 28) {
            p.layoutInDisplayCutoutMode =
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
        }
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
        val sw = screenW(ctx)
        val sh = screenH(ctx)
        val sizeChanged = lastEnsureW > 0 && (sw != lastEnsureW || sh != lastEnsureH)
        val wasRightEdge = lastEnsureW > 0 &&
            p.x + p.width >= lastEnsureW - dp(ctx, 2f)
        lastEnsureW = sw
        lastEnsureH = sh
        var nx = p.x.coerceIn(0, max(0, sw - w))
        var ny = p.y.coerceIn(minY(ctx), max(minY(ctx), sh - h))
        if (sizeChanged && !expanded && p.y <= dp(ctx, 64f)) {
            // 旋转/分屏后顶部吸附位按新屏宽重新贴岛（38% 宽随屏宽变），
            // 不留在旧屏的中心坐标上偏在一边；拖动中尺寸不变不触发
            nx = topCollapsedX(ctx)
            ny = topY(ctx)
        } else if (sizeChanged && !expanded && wasRightEdge) {
            nx = max(0, sw - w) // 贴右边位旋转后仍贴右边
        }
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

    /** 点按收起态展开大卡片（记住锚点）；大卡片点按走 open/按钮/关闭，不再收回 */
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
                // 展开期间占用状态可能已变（胶囊↔圆形宽度不同）：
                // 锚点原在右边就按当前形态宽度贴回右边，不悬在半空
                val anchorRight = anchorX + capsuleW(ctx) >=
                    screenW(ctx) - dp(ctx, 2f) ||
                    anchorX + circleTouchW(ctx) >= screenW(ctx) - dp(ctx, 2f)
                p.x = if (anchorRight) {
                    max(0, screenW(ctx) - p.width)
                } else {
                    anchorX.coerceIn(0, max(0, screenW(ctx) - p.width))
                }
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
        // ---- 收起态：系统岛变长黑岛（视觉 32dp 贴顶），左封面中歌名右声波 ----
        val capsule = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(ctx, 5f), 0, dp(ctx, 10f), 0)
            background = GradientDrawable().apply {
                setColor(Color.BLACK)
                cornerRadius = dp(ctx, 16f).toFloat()
            }
        }
        val coverBox = FrameLayout(ctx).apply {
            layoutParams = LinearLayout.LayoutParams(dp(ctx, 24f), dp(ctx, 24f))
        }
        val cCover = roundCover(ctx, dp(ctx, 24f), dp(ctx, 8f).toFloat())
        val note = fixedText(ctx, 12f, Color.WHITE).apply {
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
            layoutParams = LinearLayout.LayoutParams(0, dp(ctx, 18f), 1f).apply {
                marginStart = dp(ctx, 6f)
                marginEnd = dp(ctx, 4f)
            }
        }
        capsule.addView(marquee)
        val wave = WaveView(ctx).apply {
            layoutParams = LinearLayout.LayoutParams(dp(ctx, 26f), dp(ctx, 18f))
        }
        capsule.addView(wave)

        // ---- 占用避让态：32dp 圆形小封面与占用岛同高贴其左侧 ----
        // 外层是透明触摸窗（120x168dp），视觉圆 32dp 贴顶居中，
        // 下边/两侧大块透明区接触摸，不为触摸把圆放低放大
        val circle = FrameLayout(ctx).apply {
            visibility = View.GONE
        }
        val circleVisual = FrameLayout(ctx).apply {
            background = GradientDrawable().apply {
                setColor(Color.BLACK)
                shape = GradientDrawable.OVAL
            }
            layoutParams = FrameLayout.LayoutParams(
                circleVisualD(ctx), circleVisualD(ctx),
            ).apply { gravity = Gravity.TOP or Gravity.CENTER_HORIZONTAL }
        }
        val oCover = roundCover(ctx, dp(ctx, 28f), dp(ctx, 14f).toFloat())
        oCover.layoutParams = FrameLayout.LayoutParams(dp(ctx, 28f), dp(ctx, 28f)).apply {
            gravity = Gravity.CENTER
        }
        val oNote = fixedText(ctx, 13f, Color.WHITE).apply {
            text = "♪"
            gravity = Gravity.CENTER
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            )
        }
        circleVisual.addView(oCover)
        circleVisual.addView(oNote)
        circle.addView(circleVisual)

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
        val panel = TouchFrameLayout(ctx).apply {
            isClickable = true
            isFocusable = false
            setBackgroundColor(Color.TRANSPARENT)
        }
        // 胶囊视觉只占触摸窗顶部 32dp 贴岛高、水平居中（窗比视觉宽 64dp、
        // 高 168dp），下边/两侧大块透明区露在状态栏下接点按/拖动；
        // 圆形外层同理透明满窗、视觉贴顶居中
        panel.addView(
            capsule,
            FrameLayout.LayoutParams(
                capsuleW(ctx),
                visualH(ctx),
            ).apply { gravity = Gravity.TOP or Gravity.CENTER_HORIZONTAL },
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
        // 按下时所在卡片区（按钮动作或 null=非按钮区）：松手须同区才命中
        var downZone: String? = null
        // 根视图拦截全部触摸（子视图封面/跑马灯/声波/按钮都不截断），
        // 统一走下面点按/拖动判定；透明区点按同样展开
        panel.touchHandler = { e ->
            val p = panel.layoutParams as? WindowManager.LayoutParams
            if (p == null) {
                false
            } else {
            when (e.actionMasked) {
                MotionEvent.ACTION_OUTSIDE -> {
                    // 点在窗口外：卡片展开时变回胶囊（xu 2026-12-18 定）；
                    // 收起态忽略——外面点哪都收不到坐标（系统清零），
                    // 不拿它误判成点胶囊。拖动中不收（手势已在窗内开始，
                    // 外面这一拍不是新点按）
                    if (expanded && !touchActive) {
                        toggleExpanded(ctx)
                        applyPendingOccupied(ctx)
                    }
                    true
                }
                MotionEvent.ACTION_DOWN -> {
                    animator?.cancel()
                    touchActive = true
                    touchDownMs = System.currentTimeMillis()
                    downRawX = e.rawX
                    downRawY = e.rawY
                    startX = p.x
                    startY = p.y
                    dragged = false
                    downZone = if (expanded) hitAction(e.rawX, e.rawY) else null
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
                    touchActive = false
                    if (dragged) {
                        // 先落拖动中挂起的占用翻转，再按新形态尺寸吸附，
                        // 吸附目标不拿旧形态宽度算
                        applyPendingOccupied(ctx)
                        snap(ctx)
                    } else if (e.actionMasked == MotionEvent.ACTION_UP) {
                        // 按钮命中要求按下与松手同区：按在按钮上滑出
                        // 松手、或按在卡面滑进按钮松手，都不触发，
                        // 也不误落成点卡面打开应用
                        val upZone = if (expanded) hitAction(e.rawX, e.rawY) else null
                        val sameZone = !expanded || upZone == downZone
                        val action = if (sameZone) upZone else null
                        when {
                            !sameZone -> Unit
                            // 大卡片非按钮区/底排应用图标：打开应用进正在
                            // 播放页（xu 2026-12-18 定，不再点卡片收回岛）；
                            // Dart 收到 open 回前台时推播放页，原生拉起
                            // 应用并收岛（回前台本就要收）
                            expanded && (action == null || action == "open") -> {
                                pendingOccupied = null // hide 是异步的，先清挂起
                                actionHandler?.invoke("open")
                                openApp(ctx)
                                hide()
                            }
                            action == "close" -> {
                                pendingOccupied = null
                                actionHandler?.invoke(action)
                                hide()
                            }
                            action != null -> actionHandler?.invoke(action)
                            else -> toggleExpanded(ctx)
                        }
                        // 点按展开/按钮后落挂起翻转（open/close 已收岛
                        // 并清挂起，这里不会复活）；展开态只改形态标记，
                        // 收回时按新形态回位
                        applyPendingOccupied(ctx)
                    } else {
                        applyPendingOccupied(ctx)
                    }
                    true
                }
                else -> false
            }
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

    /** 坐标所在卡片区：命中底排按钮/关闭钮返回其动作，非按钮区返回 null。
     *  点按判定要求按下与松手同区（触摸处理比对 downZone/upZone） */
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
        localPath: String? = null,
    ) {
        lastTitle = title
        lastArtist = artist
        lastCover = cover
        lastPlaying = playing
        lastFav = fav
        lastPosMs = posMs
        lastDurMs = durMs
        this.playing = playing
        // 本地歌：元数据真歌名/歌手/时长优先，抽取未完先用文件名
        // 清洗兜底（不显「歌名-歌手-数字ID」文件名样子、总时长不挂 00:00）
        val lp = localPath?.takeIf { it.isNotBlank() }
        requestedLocalPath = lp
        var dispTitle = title
        var dispArtist = artist
        var dispDurMs = durMs
        if (lp != null) {
            val (cleanTitle, cleanArtist) = cleanLocalName(lp)
            if (localMetaPath == lp) {
                dispTitle = localMetaTitle?.takeIf { it.isNotBlank() } ?: cleanTitle
                dispArtist = localMetaArtist?.takeIf { it.isNotBlank() }
                    ?: cleanArtist.ifBlank { artist }
                if (dispDurMs <= 0) dispDurMs = localMetaDurMs
            } else {
                dispTitle = cleanTitle
                dispArtist = cleanArtist.ifBlank { artist }
                extractLocalMeta(lp)
            }
        }
        this.posMs = posMs
        this.durMs = dispDurMs
        titleView?.text = dispTitle
        artistView?.text = dispArtist
        playBtn?.text = if (playing) "❚❚" else "▶"
        favBtn?.text = if (fav) "♥" else "♡"
        favBtn?.setTextColor(
            if (fav) Color.parseColor("#FF4D6D") else Color.WHITE,
        )
        waveView?.playing = playing
        waveView?.invalidate()
        marqueeView?.setSong(dispTitle, dispArtist)
        renderProgress()
        // 本地内嵌封面就绪：胶囊/圆形/大卡三形态同步同一张
        if (lp != null && localMetaPath == lp && localMetaBitmap != null) {
            val key = "localmeta:$lp"
            if (loadedCover != key) {
                requestedCover = key
                loadedCover = key
                coverFailCount = 0
                main.removeCallbacks(coverRetry)
                capsuleCover?.setImageBitmap(localMetaBitmap)
                circleCover?.setImageBitmap(localMetaBitmap)
                cardCover?.setImageBitmap(localMetaBitmap)
                capsuleNote?.visibility = View.GONE
                circleNote?.visibility = View.GONE
            }
            return
        }
        if (cover.isNullOrEmpty()) {
            // 本地元数据抽取中/无内嵌封面：占位键防每秒推送反复清图，
            // 换歌（键变）才清旧封面显 ♪
            val pendingKey = if (lp != null) "localmeta:$lp" else null
            if (requestedCover != pendingKey) {
                requestedCover = pendingKey
                loadedCover = null
                coverFailCount = 0
                main.removeCallbacks(coverRetry)
                capsuleCover?.setImageDrawable(null)
                circleCover?.setImageDrawable(null)
                cardCover?.setImageDrawable(null)
                capsuleNote?.visibility = View.VISIBLE
                circleNote?.visibility = View.VISIBLE
            }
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

    /**
     * 本地文件元数据抽取（后台单线程，与封面下载共用 pool）：
     * 内嵌封面 embeddedPicture + 标题/歌手/时长。只缓存最近一首，
     * 同路径不重复抽；抽完若还是当前歌按最近推送重渲染三形态。
     * 文件不存在/格式不支持/无标签时缓存空结果，文件名兜底接管，
     * 不每秒重试抽同一首。
     */
    private fun extractLocalMeta(path: String) {
        if (localMetaPath == path || !localMetaInFlight.add(path)) return
        try {
            pool.execute {
                var metaTitle: String? = null
                var metaArtist: String? = null
                var metaDurMs = 0L
                var bmp: Bitmap? = null
                var retriever: MediaMetadataRetriever? = null
                try {
                    if (File(path).exists()) {
                        retriever = MediaMetadataRetriever()
                        retriever.setDataSource(path)
                        metaTitle = retriever
                            .extractMetadata(MediaMetadataRetriever.METADATA_KEY_TITLE)
                            ?.trim()?.takeIf { it.isNotEmpty() }
                            ?.let { cleanMetaTitle(it) }
                        metaArtist = (
                            retriever.extractMetadata(
                                MediaMetadataRetriever.METADATA_KEY_ARTIST,
                            ) ?: retriever.extractMetadata(
                                MediaMetadataRetriever.METADATA_KEY_ALBUMARTIST,
                            )
                            )?.trim()?.takeIf { it.isNotEmpty() }
                        metaDurMs = retriever
                            .extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
                            ?.toLongOrNull() ?: 0L
                        // 内嵌图先读 bounds 采样解码：一张超大内嵌封面
                        // 全尺寸解码 OOM 会连带堵死共用单线程池
                        val pic = retriever.embeddedPicture
                        if (pic != null) bmp = decodeSampledBytes(pic, 256)
                    }
                } catch (_: Throwable) {
                    // Error（OOM 等）也兜住：否则完成回调永不发、
                    // in-flight 标记永不复位，本地元数据再也抽不了
                } finally {
                    try {
                        retriever?.release()
                    } catch (_: Throwable) {
                    }
                }
                val resultTitle = metaTitle
                val resultArtist = metaArtist
                val resultDurMs = metaDurMs
                val resultBmp = bmp
                main.post {
                    localMetaInFlight.remove(path)
                    localMetaPath = path
                    localMetaTitle = resultTitle
                    localMetaArtist = resultArtist
                    localMetaDurMs = resultDurMs
                    localMetaBitmap = resultBmp
                    if (shown && requestedLocalPath == path) {
                        apply(
                            lastTitle, lastArtist, lastCover, lastPlaying,
                            lastFav, this.posMs, lastDurMs, path,
                        )
                    }
                }
            }
        } catch (_: Throwable) {
            localMetaInFlight.remove(path)
        }
    }

    /** 元数据标题清洗：下划线转空格、剥尾部数字 ID 段、压多余空格 */
    private fun cleanMetaTitle(raw: String): String? =
        stripNumericTails(raw.replace('_', ' '))
            .replace(Regex("\\s+"), " ").trim()
            .takeIf { it.isNotEmpty() }

    /**
     * 剥尾部 -数字ID 段（可多段）：如「一生不变-李克勤-328566-2000」
     * →「一生不变-李克勤」。剩余部分还含分隔符或数字段够长（≥4 位，
     * 像年份/ID）才剥，避免把「歌名-01」这类曲目号误剥成光歌名。
     */
    private fun stripNumericTails(name: String): String {
        var s = name.trim()
        while (true) {
            val m = numericTailRegex.matchEntire(s) ?: break
            val head = m.groupValues[1].trim()
            val digits = m.groupValues[2]
            if (head.isEmpty()) break
            if (!head.contains('-') && !head.contains('_') &&
                digits.length < 4
            ) {
                break
            }
            s = head
        }
        return s
    }

    /**
     * 本地文件名兜底清洗 → (歌名, 歌手)：剥目录/扩展名、剥尾部数字
     * ID 段、下划线转空格。带空格分隔「歌手 - 歌名」按既有本地登记
     * 约定拆；无空格「歌名-歌手」按最后一个 - 拆（后段为歌手）。
     * 拆不出歌手时歌手为空，调用方回落 Dart 侧 artist。
     */
    private fun cleanLocalName(path: String): Pair<String, String> {
        var name = path.substringAfterLast('/').substringAfterLast('\\')
        val dot = name.lastIndexOf('.')
        if (dot > 0) name = name.substring(0, dot)
        name = stripNumericTails(name)
            .replace('_', ' ')
            .replace(Regex("\\s+"), " ").trim()
        name = stripNumericTails(name)
        if (name.isEmpty()) return Pair("未知曲目", "")
        val spaced = name.indexOf(" - ")
        if (spaced > 0) {
            val artist = name.substring(0, spaced).trim()
            val title = name.substring(spaced + 3).trim()
            if (artist.isNotEmpty() && title.isNotEmpty()) {
                return Pair(title, artist)
            }
        }
        val last = name.lastIndexOf('-')
        if (last > 0 && last < name.length - 1) {
            val title = name.substring(0, last).trim()
            val artist = name.substring(last + 1).trim()
            // 尾段纯数字是曲目号/ID 残段，不是歌手，不拆
            if (title.isNotEmpty() && artist.isNotEmpty() &&
                !artist.all { it.isDigit() }
            ) {
                return Pair(title, artist)
            }
        }
        return Pair(name, "")
    }

    /** bounds 采样倍率：解码后长边落在 [maxDim, 2*maxDim)，不全尺寸解码 */
    private fun sampleSize(width: Int, height: Int, maxDim: Int): Int {
        var sample = 1
        while (max(width, height) / (sample * 2) >= maxDim) sample *= 2
        return sample
    }

    /** 字节图采样解码：先只读 bounds 再按倍率解，坏图/超大图不 OOM */
    private fun decodeSampledBytes(bytes: ByteArray, maxDim: Int): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
        val opts = BitmapFactory.Options().apply {
            inSampleSize = sampleSize(bounds.outWidth, bounds.outHeight, maxDim)
        }
        return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)
    }

    /** 文件图采样解码（同上，不把整文件读进内存） */
    private fun decodeSampledFile(path: String, maxDim: Int): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(path, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
        val opts = BitmapFactory.Options().apply {
            inSampleSize = sampleSize(bounds.outWidth, bounds.outHeight, maxDim)
        }
        return BitmapFactory.decodeFile(path, opts)
    }

    /**
     * 封面下载：连接/读超时齐全、体积封顶。封面与本地元数据共用
     * 单线程池，一张挂死的坏图不许把全部封面和元数据堵死；
     * 超时/超限按下载失败走既有退避重试。
     */
    private fun downloadCoverBytes(url: String): ByteArray? {
        var conn: HttpURLConnection? = null
        try {
            conn = URL(url).openConnection() as? HttpURLConnection ?: return null
            conn.connectTimeout = 5_000
            conn.readTimeout = 8_000
            conn.instanceFollowRedirects = true
            if (conn.responseCode !in 200..299) return null
            val maxBytes = 8 * 1024 * 1024
            // 读超时只管单次读停滞；慢滴漏再加总时限，池子不被一张图长期占住
            val deadlineMs = System.currentTimeMillis() + 20_000
            conn.inputStream.use { input ->
                val out = ByteArrayOutputStream()
                val buf = ByteArray(16 * 1024)
                while (true) {
                    val n = input.read(buf)
                    if (n < 0) break
                    if (out.size() + n > maxBytes) return null
                    if (System.currentTimeMillis() > deadlineMs) return null
                    out.write(buf, 0, n)
                }
                return out.toByteArray()
            }
        } finally {
            try {
                conn?.disconnect()
            } catch (_: Throwable) {
            }
        }
    }

    private fun loadCover(cover: String) {
        // localmeta: 是本地内嵌封面占位键，不是可下载/可读的封面地址
        if (cover.startsWith("localmeta:")) return
        if (coverInFlight || cover == loadedCover) return
        val c = appCtx ?: return
        coverInFlight = true
        try {
            pool.execute {
                var bmp: Bitmap? = null
                try {
                    val raw = when {
                        cover.startsWith("http://") || cover.startsWith("https://") ->
                            downloadCoverBytes(cover)?.let {
                                decodeSampledBytes(it, 256)
                            }
                        cover.startsWith("file://") ->
                            decodeSampledFile(Uri.parse(cover).path ?: "", 256)
                        else -> decodeSampledFile(File(cover).absolutePath, 256)
                    }
                    if (raw != null) {
                        val size = min(max(dp(c, 64f) * 2, 1), 256)
                        bmp = Bitmap.createScaledBitmap(raw, size, size, true)
                        if (bmp !== raw) raw.recycle()
                    }
                } catch (_: Throwable) {
                    // Error（OOM 等）也兜住并走到下面复位：否则
                    // coverInFlight 永真，之后全部封面都不再下载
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
        } catch (_: Throwable) {
            coverInFlight = false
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

    /** 根触摸窗：拦截全部触摸统一判定，子视图不截断点按/拖动 */
    class TouchFrameLayout(ctx: Context) : FrameLayout(ctx) {
        var touchHandler: ((MotionEvent) -> Boolean)? = null
        override fun onInterceptTouchEvent(ev: MotionEvent): Boolean = true
        override fun onTouchEvent(event: MotionEvent): Boolean =
            touchHandler?.invoke(event) ?: super.onTouchEvent(event)
    }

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
            color = Color.parseColor("#2E9BFF")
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
