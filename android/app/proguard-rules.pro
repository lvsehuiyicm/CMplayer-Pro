# DsPlayer R8 规则（docs/infra/APK-SIZE-20MB.md §4.3 微优化）
# Dart AOT 走 libapp.so，不经过 R8；此处仅覆盖 Android 宿主层（插件 Java/Kotlin + JNI 入口）。

# media_kit 系：native 层（libmediakitandroidhelper.so / libmedia_kit_native_event_loop.so，
# 本体打包剔除、由 MPV 插件 APK 提供）会按类名 JNI 回调 Java 侧；保守保留防止插件路径回退时断链。
-keep class com.alexmercerind.mediakit.** { *; }
-keep class com.alexmercerind.mediakit_native_event_loop.** { *; }

# audio_service（docs/music/MUSIC-PLAYER-DESIGN.md §八）：媒体通知/媒体会话/
# 控制栏全链。fork 无 consumer proguard 规则，R8 改名+裁剪后 release 实锤
# 媒体会话不建立、媒体通知不发布（仅 release 暴露，debug 不混淆正常）。
# 图标资源另见 res/raw/keep.xml（getIdentifier 字符串引用，shrinkResources 误删）。
-keep class com.ryanheise.audioservice.** { *; }

# LibRtmp 拉流客户端（io.antmedia:rtmp-client，RtmpDataSource 经 native JNI
# 按类名注册）：R8 改名会断 JNI 绑定，整包 keep
-keep class io.antmedia.rtmp_client.** { *; }

# Flutter 插件注册表通过反射创建插件（AGP 自带 rules 之外兜底）
-keep class io.flutter.plugin.** { *; }
-keep class io.flutter.plugins.** { *; }

# 桥接式内核插件（docs/player/BRIDGE-KERNEL-DESIGN.md）：IKernelBridge/
# IKernelEventSink 是本体↔插件 dex 的跨包契约接口，插件 stub 按原名
# implements。R8 混淆改名后插件 PathClassLoader 委派 parent 找不到原名，
# 会在插件 dex 内自载 stub 接口 → 与本体的接口成为两个 Class →
# `as IKernelBridge` 抛 ClassCastException（荣耀 release 实锤；debug 不混淆
# 无此问题）。必须保留原名。
-keep class com.dsplayer.ds_player.kernel_bridge.** { *; }

# FongMi media3 fork 的 ffmpeg 软解（plugin_ffmpeg）：DefaultRenderersFactory 经
# Class.forName 反射挂载 FfmpegVideo/AudioRenderer，代码无静态引用——R8 缺 keep
# 会整类删除 → release 静默回落 MediaCodec（仅 release 暴露，debug 不混淆）。
-keep class androidx.media3.decoder.ffmpeg.** { *; }

# IJK 内核（Stage 5c 内置，GSY ijkplayer）：libijksdl.so 的 JNI_OnLoad 按类名
# FindClass（IjkMediaPlayer / IAndroidIO / IMediaDataSource 等），R8 缺 keep
# 会删掉或改名仅 native 侧引用的类 → JNI_OnLoad 失败，之后再切 IJK 都报
# “JNI_OnLoad failed on a previous attempt”（仅 release 暴露，debug 不混淆）。
# 2026-12-02 1.1.0 真机实锤。整包 keep。
-keep class tv.danmaku.ijk.media.player.** { *; }

# media_kit / video_player 事件通过 Platform Channel 直连，无需额外规则；
# flutter_inappwebview 自带 consumer rules（AGP 自动合并）。

# FongMi fork 的 media3-datasource 带 Smb* 数据源类（SMB 播放栈）：
# 2.2.49 起 smbj 是 :catvod 显式声明的蜘蛛宿主库并整包 keep（见下方
# 宿主库 keep 段），Smb* 类的 smbj 引用能正常链接，不再需要 dontwarn
# 兜底（此前 hierynomus 被 app 工程 configurations.all exclude 断掉，
# 2.2.49 核对修复已删该排除）。

# zxing（扫码登录二维码）：蜘蛛载荷经宿主 classloader 按原名解析
# com.google.zxing.* 生成二维码，R8 改名后载荷报
# "Failed resolution of: Lcom/google/zxing/EncodeHintType;"
# （2.2.47 真机实锤：点扫码登录即报错、二维码出不来）。整包 keep。
-keep class com.google.zxing.** { *; }

# 2.2.49 蜘蛛宿主库整包 keep：jar 蜘蛛载荷按原名解析 material /
# appcompat 控件画自己的弹框（网盘开关的 MaterialSwitch 等），也按
# 原名解析 jsoup / snakeyaml。R8 改名后载荷找不到类、开关画不出来
# （2.2.48 真机实锤：网盘开关/线路开关只剩纯行；trace 实锤
# snakeyaml LoaderOptions NOT-FOUND）。catvod 侧的宿主库 keep 在
# android/catvod/consumer-rules.pro。
-keep class com.google.android.material.** { *; }
-keep class androidx.appcompat.** { *; }
-keep class org.jsoup.** { *; }
-keep class org.yaml.snakeyaml.** { *; }
# catvod 侧宿主库的 keep 也放 app 层：2.2.49 首包核对发现写在
# catvod consumer-rules.pro 的 keep 没保住 smbj（dex 只剩 12 个
# hierynomus 类、asn-one/slf4j 为 0；guava/logger 等是靠 catvod
# 源码引用可达才活下来）。app 层 keep 已实锤有效（zxing/material/
# jsoup/snakeyaml 均整包保留）。sardine 的实际包名是
# com.thegrizzlylabs.sardineandroid（此前 consumer 规则写错包名，
# 靠其 AAR 自带规则才活）。smbj 的传递依赖 asn-one/slf4j/mbassador/
# bcprov 一并 keep，缺了它们 R8 会连带裁掉 smbj 类。
-keep class com.hierynomus.** { *; }
-keep class com.thegrizzlylabs.sardineandroid.** { *; }
-keep class com.google.common.** { *; }
-keep class com.orhanobut.logger.** { *; }
-keep class org.brotli.** { *; }
-keep class org.mozilla.universalchardet.** { *; }
-keep class org.slf4j.** { *; }
-keep class net.engio.mbassy.** { *; }
-keep class org.bouncycastle.** { *; }
# snakeyaml 的 Bean 内省引用桌面 Java 的 java.beans.*（Android 无此
# 包），R8 缺类报错拦截构建（2.2.49 构建 #185 实锤
# :app:minifyReleaseWithR8 FAILED）。蜘蛛用 snakeyaml 解析 YAML
# 配置走的是解析器路径、不碰 Bean 内省，豁免警告即可。
-dontwarn java.beans.**
# 3.0.3：kxml2 是 Exo DASH 清单解析的 XmlPullParserFactory 实现，
# 经 META-INF/services 按类名字符串实例化——整包 keep 防 R8 改名/
# 裁剪后服务注册失效（trace_18 哔哩 DASH 播放失败实锤）。
-keep class org.kxml2.** { *; }
-keep class org.xmlpull.** { *; }

# Node 兜底引擎：libdshengine.so 按 JNI 符号名
# Java_io_github_jackwener_dsh_engine_NodeRuntime_nativeStart
# 绑定，R8 改类名/方法名即 UnsatisfiedLinkError；:node 服务类
# 经 Manifest 按原名实例化。整包 keep（仅 release 暴露）。
-keep class io.github.jackwener.dsh.engine.** { *; }
-keep class com.dsplayer.ds_player.node.** { *; }
