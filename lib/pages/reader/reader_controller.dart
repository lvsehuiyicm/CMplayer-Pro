import 'dart:async' show Timer, TimeoutException, unawaited;
import 'dart:convert' show jsonEncode;
import 'dart:io' show File;

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/pages/detail/detail_controller.dart';
import 'package:ds_player/services/book/legado_book_service.dart';
import 'package:ds_player/services/book/legado_media.dart';
import 'package:ds_player/services/book/legado_rule.dart';
import 'package:ds_player/services/book/legado_source_service.dart';
import 'package:ds_player/services/book/legado_state_store.dart';
import 'package:ds_player/services/book/legado_webview.dart';
import 'package:ds_player/services/history_service.dart';
import 'package:ds_player/services/site/local_source_limits.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:ds_player/services/media/reader_font_service.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/media/traffic_stat.dart';
import 'package:ds_player/services/t4/play_resolver.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/reader_theme.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:flutter/widgets.dart'
    show AppLifecycleState, WidgetsBinding, debugPrint;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

/// 翻页模式（docs/reader/READER-UPGRADE-DESIGN.md §六）：顺序即落盘 index。
/// 仅全屏沉浸生效；内嵌预览恒滚动（§6.1.1，窄条高度下一页只装几行字）。
/// simul = **Pro 预留口子**（2026-10-02 拍板裁撤实现，UI 置灰带 PRO 角标）：
/// 枚举值保留——落盘 index 兼容 + 未来恢复入口；存量值命中按 cover 回落。
enum ReaderPageMode { scroll, horizontal, cover, simul }

/// 小说阅读设置（docs/reader/READER-DESIGN.md §4.3 + 升级稿 §四模型扩展）：
/// 即改即存 setting box（key readerNovelSettings）。新字段 fromJson 缺失
/// 回退默认值，数值一律 clamp 到面板范围（防旧版数据/手改 JSON 越界）。
class NovelReaderSettings {
  final ReaderThemeMode theme;
  final double fontSize; // 14–48，默认 20
  final bool bold; // 默认 false
  final String fontFamily; // '' = 系统默认（P2 接入霞鹜文楷）
  final double lineHeight; // 1.2–2.6，默认 1.7
  final double letterSpacing; // 0–2.0，默认 0（逻辑像素）
  final double paraSpacing; // 0–3.0，默认 0.6（段间距 = fontSize × 值）
  final double pageMargin; // 左右边距 8–48，默认 20（存量字段语义收窄）
  final double vMarginTop; // 8–48，默认 16
  final double vMarginBottom; // 8–48，默认 16
  final ReaderPageMode pageMode; // 默认 scroll（仅全屏沉浸生效）
  final bool keepAwake; // 屏幕常亮（阅读路由内）
  final bool showClock; // 页脚时间
  final bool showProgress; // 页脚章内进度
  final bool showBattery; // 页脚电量（P2 随依赖亮出面板开关）
  final bool autoScroll; // 自动滚动（仅滚动模式；触摸/按键即关）
  final double autoScrollSpeed; // 1–100，默认 50
  final double dimLevel; // 阅读亮度遮罩 0–0.5，默认 0（遮罩法，勿碰系统亮度）
  final bool toSimplified; // 繁转简（Pro 0.0.23）
  final bool dualPage; // 横屏双页（Pro 0.0.23，原版阅读 CSS 双栏）
  final bool firstLineIndent; // 首行缩进两字（Pro 0.0.24）
  final bool volumeKeyPage; // 音量键翻页（Pro 0.0.24）

  const NovelReaderSettings({
    this.theme = ReaderThemeMode.adaptive,
    this.fontSize = 20,
    this.bold = false,
    this.fontFamily = '',
    this.lineHeight = 1.7,
    this.letterSpacing = 0,
    this.paraSpacing = 0.6,
    this.pageMargin = 20,
    this.vMarginTop = 16,
    this.vMarginBottom = 16,
    this.pageMode = ReaderPageMode.scroll,
    this.keepAwake = false,
    this.showClock = true,
    this.showProgress = true,
    this.showBattery = true,
    this.autoScroll = false,
    this.autoScrollSpeed = 50,
    this.dimLevel = 0,
    this.toSimplified = false,
    this.dualPage = false,
    this.firstLineIndent = true,
    this.volumeKeyPage = false,
  });

  /// 版心之外固定占用的页脚行高：三开关全关时为 0（纯沉浸不占位）。
  /// 滚动模式正文 padding、翻页模式排版版心高度共用此值。
  double footerHeight() =>
      (showClock || showProgress || showBattery) ? 24 : 0;

  NovelReaderSettings copyWith({
    ReaderThemeMode? theme,
    double? fontSize,
    bool? bold,
    String? fontFamily,
    double? lineHeight,
    double? letterSpacing,
    double? paraSpacing,
    double? pageMargin,
    double? vMarginTop,
    double? vMarginBottom,
    ReaderPageMode? pageMode,
    bool? keepAwake,
    bool? showClock,
    bool? showProgress,
    bool? showBattery,
    bool? autoScroll,
    double? autoScrollSpeed,
    double? dimLevel,
    bool? toSimplified,
    bool? dualPage,
    bool? firstLineIndent,
    bool? volumeKeyPage,
  }) =>
      NovelReaderSettings(
        theme: theme ?? this.theme,
        fontSize: fontSize ?? this.fontSize,
        bold: bold ?? this.bold,
        fontFamily: fontFamily ?? this.fontFamily,
        lineHeight: lineHeight ?? this.lineHeight,
        letterSpacing: letterSpacing ?? this.letterSpacing,
        paraSpacing: paraSpacing ?? this.paraSpacing,
        pageMargin: pageMargin ?? this.pageMargin,
        vMarginTop: vMarginTop ?? this.vMarginTop,
        vMarginBottom: vMarginBottom ?? this.vMarginBottom,
        pageMode: pageMode ?? this.pageMode,
        keepAwake: keepAwake ?? this.keepAwake,
        showClock: showClock ?? this.showClock,
        showProgress: showProgress ?? this.showProgress,
        showBattery: showBattery ?? this.showBattery,
        autoScroll: autoScroll ?? this.autoScroll,
        autoScrollSpeed: autoScrollSpeed ?? this.autoScrollSpeed,
        dimLevel: dimLevel ?? this.dimLevel,
        toSimplified: toSimplified ?? this.toSimplified,
        dualPage: dualPage ?? this.dualPage,
        firstLineIndent: firstLineIndent ?? this.firstLineIndent,
        volumeKeyPage: volumeKeyPage ?? this.volumeKeyPage,
      );

  Map<String, dynamic> toJson() => {
        'theme': theme.index,
        'fontSize': fontSize,
        'bold': bold,
        'fontFamily': fontFamily,
        'lineHeight': lineHeight,
        'letterSpacing': letterSpacing,
        'paraSpacing': paraSpacing,
        'pageMargin': pageMargin,
        'vMarginTop': vMarginTop,
        'vMarginBottom': vMarginBottom,
        'pageMode': pageMode.index,
        'keepAwake': keepAwake,
        'showClock': showClock,
        'showProgress': showProgress,
        'showBattery': showBattery,
        'autoScroll': autoScroll,
        'autoScrollSpeed': autoScrollSpeed,
        'dimLevel': dimLevel,
        'toSimplified': toSimplified,
        'dualPage': dualPage,
        'firstLineIndent': firstLineIndent,
        'volumeKeyPage': volumeKeyPage,
      };

  factory NovelReaderSettings.fromJson(dynamic raw) {
    // 落盘是 jsonEncode 字符串（updateNovelSettings），Hive Box<dynamic>
    // 取回仍是 String——历史版本只认 Map 实为「重启即默认」隐性 bug，
    // 字符串先 parseMap 兼容双形态
    final m = raw is String
        ? JsonUtils.parseMap(raw)
        : (raw is Map ? raw.cast<String, dynamic>() : null);
    if (m == null) return const NovelReaderSettings();
    double numv(String k, double def, double min, double max) =>
        ((m[k] as num?)?.toDouble() ?? def).clamp(min, max);
    return NovelReaderSettings(
      theme: ReaderThemeMode.values[((m['theme'] as num?)?.toInt() ?? 0)
          .clamp(0, ReaderThemeMode.values.length - 1)],
      fontSize: numv('fontSize', 20, 14, 48),
      bold: m['bold'] == true,
      fontFamily: m['fontFamily'] as String? ?? '',
      lineHeight: numv('lineHeight', 1.7, 1.2, 2.6),
      letterSpacing: numv('letterSpacing', 0, 0, 2.0),
      paraSpacing: numv('paraSpacing', 0.6, 0, 3.0),
      pageMargin: numv('pageMargin', 20, 8, 48),
      vMarginTop: numv('vMarginTop', 16, 8, 48),
      vMarginBottom: numv('vMarginBottom', 16, 8, 48),
      // pageMode 全域可选（Pro 0.0.23 起仿真可选项，txt 按覆盖式
      // 渲染、原版阅读按左右滑+翻页动画）
      pageMode: ReaderPageMode.values[
          ((m['pageMode'] as num?)?.toInt() ?? 0).clamp(0, 3)],
      keepAwake: m['keepAwake'] == true,
      showClock: m['showClock'] != false,
      showProgress: m['showProgress'] != false,
      showBattery: m['showBattery'] != false,
      autoScroll: m['autoScroll'] == true,
      autoScrollSpeed: numv('autoScrollSpeed', 50, 1, 100),
      dimLevel: numv('dimLevel', 0, 0, 0.5),
      toSimplified: m['toSimplified'] == true,
      dualPage: m['dualPage'] == true,
      firstLineIndent: m['firstLineIndent'] != false,
      volumeKeyPage: m['volumeKeyPage'] == true,
    );
  }
}

/// 漫画阅读设置（docs/reader/READER-DESIGN.md §4.4）：方向/适应/预加载张数
enum ComicDirection { vertical, ltr, rtl }

enum ComicFit { width, height, original }

class ComicReaderSettings {
  final ComicDirection direction;
  final ComicFit fit;

  /// 预加载后 N 张（1–10，默认 3）
  final int preloadCount;

  const ComicReaderSettings({
    this.direction = ComicDirection.vertical,
    this.fit = ComicFit.width,
    this.preloadCount = 3,
  });

  ComicReaderSettings copyWith({
    ComicDirection? direction,
    ComicFit? fit,
    int? preloadCount,
  }) =>
      ComicReaderSettings(
        direction: direction ?? this.direction,
        fit: fit ?? this.fit,
        preloadCount: preloadCount ?? this.preloadCount,
      );

  Map<String, dynamic> toJson() => {
        'direction': direction.index,
        'fit': fit.index,
        'preloadCount': preloadCount,
      };

  factory ComicReaderSettings.fromJson(dynamic raw) {
    // 字符串/Map 双形态兼容（同 NovelReaderSettings.fromJson 注释）
    final m = raw is String
        ? JsonUtils.parseMap(raw)
        : (raw is Map ? raw.cast<String, dynamic>() : null);
    if (m == null) return const ComicReaderSettings();
    return ComicReaderSettings(
      direction: ComicDirection
          .values[((m['direction'] as num?)?.toInt() ?? 0)
              .clamp(0, ComicDirection.values.length - 1)],
      fit: ComicFit.values[((m['fit'] as num?)?.toInt() ?? 0)
          .clamp(0, ComicFit.values.length - 1)],
      preloadCount:
          ((m['preloadCount'] as num?)?.toInt() ?? 3).clamp(1, 10),
    );
  }
}

/// 阅读宿主控制器（novel/pics 共用）：当前章/翻章/预取/进度上报/设置。
///
/// 生命周期挂 detail 域（app_pages binding Get.put），内嵌视图与全屏
/// 路由页共享同一实例（路由页只 Get.find，dispose 不注销本控制器）。
/// 章节表直接用 DetailController 的 lines/episodeIndex，「一章 = 一集」。
class ReaderController extends GetxController {
  DetailController get _detail => Get.find<DetailController>();

  // ===== 离线模式（书架本地书，docs/reader/READER-DESIGN.md §5.2）=====
  /// 非空 = 离线模式（key = novelShelf box key）；此时不依赖 DetailController
  final offlineKey = ''.obs;
  final offlineChapter = 0.obs;
  List<String> offlineTitles = const [];

  /// 当前离线书条目（书源在线书缺章抓取用）
  NovelShelfItem? offlineItem;

  /// 离线翻章序号：连点下一章时旧章异步结果不覆盖新章
  int _offlineOpenSeq = 0;

  /// 在线翻章序号：同离线口径，旧请求结果/报错不覆盖新章
  int _onlineOpenSeq = 0;

  /// 章节抓取取消令牌：翻新章/退出阅读器取消旧抓取，
  /// 退出后不再弹浏览器
  LegadoWebViewCancelToken? _chapterToken;

  bool get isOffline => offlineKey.value.isNotEmpty;

  /// 离线条目是否漫画：site.sourceType==2 优先，
  /// 旧数据按 sourceKind 形态键认。
  static bool _isComicItem(NovelShelfItem? item) {
    if (item == null) return false;
    final raw = item.site['sourceType'];
    final n = raw is num ? raw.toInt() : int.tryParse(raw?.toString() ?? '');
    return n == 2 || (n == null && item.sourceKind == 'comic');
  }

  /// 离线入口（书架点开）：填充本地章节表后由调用方 Get.toNamed(Routes.reader)
  void enterOffline(NovelShelfItem item) {
    reloadNovelSettingsFromStorage();
    // 匿名统计埋点（DISCLAIMER.md §9.1）：离线阅读不经详情页，此处搭车
    TrafficStat.onFeatureUse('#reader');
    offlineItem = item;
    offlineKey.value = item.key;
    offlineTitles = NovelDownloadService.loadChapterNames(item.key);
    offlineChapter.value =
        item.lastReadChapter.clamp(0, offlineTitles.isEmpty ? 0 : offlineTitles.length - 1);
    novelScrollRatio = item.lastReadRatio;
    // 清上一本书的章内容，免得新书首章加载中闪旧内容
    novel.value = null;
    comic.value = null;
    // 漫画条目先按 pics 占位，首章无图时 openChapter 回落小说
    kind.value = _isComicItem(item) ? PlayType.pics : PlayType.novel;
    // 首章内容由 view 首次 openChapter(current) 拉起；此处先同步读当前章
    unawaited(openChapter(offlineChapter.value));
    _ensureReadTicker();
  }

  void exitOffline() {
    // 在途抓取结果作废，退出后不回写状态/弹错
    _offlineOpenSeq++;
    _chapterToken?.cancel();
    offlineItem = null;
    offlineKey.value = '';
    offlineTitles = const [];
    offlineChapter.value = 0;
    novel.value = null;
    comic.value = null;
    kind.value = null;
    _prefetch.clear();
    _prefetchBookKey = '';
    _stopReadTicker();
  }

  // ===== 章节抽象（在线/离线统一，chrome 与面板只读这些）=====

  int get chapterIndex =>
      isOffline ? offlineChapter.value : _detail.episodeIndex.value;

  int get chapterTotal => isOffline
      ? offlineTitles.length
      : (_detail.lines.isEmpty
          ? 0
          : _detail.lines[_detail.lineIndex.value].episodes.length);

  List<String> get chapterTitles => isOffline
      ? offlineTitles
      : (_detail.lines.isEmpty
          ? const []
          : [
              for (final e
                  in _detail.lines[_detail.lineIndex.value].episodes)
                e.name
            ]);

  /// 当前章内容类型（PlayType.novel / PlayType.pics），null = 未进阅读
  final kind = Rxn<PlayType>();

  /// 当前章正文（novel）
  final novel = Rxn<NovelChapterContent>();

  /// 当前话图片列表（comic）
  final comic = Rxn<ComicChapterImages>();

  final loading = false.obs;
  final error = ''.obs;

  /// 章内进度：novel 滚动比例 0~1（比像素稳健）/ comic 页码 0 起
  double novelScrollRatio = 0;
  int comicPage = 0;

  /// 全屏阅读→内嵌预览的页码同步通道：**仅全屏实例**（immersive）翻页时
  /// 写入页码值；预览实例**只在全屏关闭时**读一次对齐（fullscreenCloseTick
  /// 触发）。勿改成预览逐页实时跟随——两实例经共享 controller 互相激荡
  /// （页码乱报→乱 jump→再乱报，视口无限跳动实锤）
  final comicPageSync = 0.obs;

  /// 全屏阅读路由关闭事件计数：NovelReaderPage dispose 时 +1，预览实例
  /// 监听它在本 tick 读 comicPageSync 做一次性对齐
  final fullscreenCloseTick = 0.obs;

  /// 内嵌预览实例的 chrome 显隐（BACK 分层让位信号，非响应式——只被
  /// 详情页 PopScope 回调读）：chrome 开着时遥控 BACK 语义归阅读器
  /// （PopScope 收栏），详情页不得执行 Get.back() 退页。仅预览实例
  /// （!immersive）写，全屏实例不碰（全屏 BACK 分层走自己的 PopScope）
  bool previewChromeVisible = false;

  /// 小说正文预取 LRU：key = episodeIndex（docs/reader/READER-DESIGN.md §二#10）
  final Map<int, T4PlayResult> _prefetch = {};
  static const int _prefetchAhead = 2;
  static const int _prefetchMax = 8;

  /// 预取归属书签（site:vodId:lineIndex）。预取缓存以集序号为键，而换源
  /// （switchSite）在**同一控制器内原地重置**打开别的书——旧书残留会以
  /// 相同序号被新书的翻章命中，把别的书的正文灌进当前会话（实锤：
  /// 漫画翻到章尾续滑，直接跳进之前读过的某本小说的全屏阅读）。
  /// 打开的书/线路变化即整体作废。
  String _prefetchBookKey = '';

  void _invalidateStalePrefetch(String bookKey) {
    if (_prefetchBookKey != bookKey) {
      _prefetch.clear();
      _prefetchBookKey = bookKey;
    }
  }

  // ===== 阅读设置 =====

  final novelSettings = const NovelReaderSettings().obs;

  final comicSettings = const ComicReaderSettings().obs;

  /// 常亮 worker（升级稿 §7.3）：keepAwake 挂控制器而非视图——内嵌与
  /// 全屏共享同一实例，往返全屏不中断常亮；控制器销毁（离开详情/离线
  /// 退页）统一 disable，异常兜底 try/catch。
  Worker? _keepAwakeWorker;

  @override
  void onInit() {
    super.onInit();
    final saved = GStorage.setting.get(SettingBoxKey.readerNovelSettings);
    final settings = NovelReaderSettings.fromJson(saved);
    // 首次无记忆：主题 = 默认（跟随壳子主题色与背景图）
    novelSettings.value =
        saved == null ? settings.copyWith(theme: defaultReaderTheme()) : settings;
    comicSettings.value = ComicReaderSettings.fromJson(
        GStorage.setting.get(SettingBoxKey.readerComicSettings));
    _keepAwakeWorker =
        ever<NovelReaderSettings>(novelSettings, _applyKeepAwake);
    // ever 只在变化时触发：onInit 的初始赋值先于注册 → 历史设置
    // keepAwake=true 重进阅读不会自动 enable（评审实锤）——注册后
    // 手动应用一次当前值
    _applyKeepAwake(novelSettings.value);
    // 可下载字体预热（已下载则注册，免重启续用；失败静默回退系统字体）
    unawaited(ReaderFontService.ensureLoaded());
  }

  void _applyKeepAwake(NovelReaderSettings s) {
    try {
      s.keepAwake
          ? WakelockPlus.enable()
          : WakelockPlus.disable();
    } catch (_) {
      // 平台不支持/插件初始化失败：静默
    }
  }

  /// 从落盘重读阅读设置：原版阅读页直接写 setting box，
  /// 控制器内存里是旧快照时，下次 txt 改设置会整份盖回去
  /// （原版/txt 设置打架）。进阅读/开设置面板前调用对齐。
  void reloadNovelSettingsFromStorage() {
    final saved = GStorage.setting.get(SettingBoxKey.readerNovelSettings);
    if (saved == null) return;
    novelSettings.value = NovelReaderSettings.fromJson(saved);
  }

  void updateNovelSettings(NovelReaderSettings settings) {
    novelSettings.value = settings;
    GStorage.setting.put(
        SettingBoxKey.readerNovelSettings, jsonEncode(settings.toJson()));
  }

  void updateComicSettings(ComicReaderSettings settings) {
    comicSettings.value = settings;
    GStorage.setting.put(
        SettingBoxKey.readerComicSettings, jsonEncode(settings.toJson()));
  }

  // ===== 本次阅读时长（升级稿 §7.5：会话级秒表，不持久化不进历史）=====

  /// 前台累计秒数（内嵌预览与全屏沉浸共享同一控制器实例 = 同一会话）
  final readSeconds = 0.obs;
  Timer? _readTick;

  void _ensureReadTicker() {
    if (_readTick != null) return;
    _readTick = Timer.periodic(const Duration(seconds: 1), (_) {
      // paused 不累计（tick 判状态，免挂生命周期 observer）
      if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        readSeconds.value++;
      }
    });
  }

  void _stopReadTicker() {
    _readTick?.cancel();
    _readTick = null;
    readSeconds.value = 0;
  }

  /// 预取命中章的正文（供翻页排版器预热下一章；未命中/离线 null）
  String? peekPrefetchContent(int index) {
    final hit = _prefetch[index];
    if (hit == null || hit.type != PlayType.novel) return null;
    try {
      return PlayResolver.parseNovelPayload(hit.url).content;
    } on FormatException {
      return null;
    }
  }

  // ===== 章节流转 =====

  /// 详情页 playEpisode 解析出 novel/pics 结果时由 detail 侧调用：
  /// 接管当前章内容（播放器分支不启动）。
  /// 注意：此处**不得**清零 novelScrollRatio/comicPage——进详情恢复历史时
  /// detail 侧先写入章内进度再调本方法，清零会抹掉恢复值（迭代二 P0-1 实锤）；
  /// 翻章场景的清零由 openChapter 负责。
  void accept(T4PlayResult result) {
    _onlineOpenSeq++;
    reloadNovelSettingsFromStorage();
    final detail = _detail;
    if (detail.lines.isNotEmpty) {
      _invalidateStalePrefetch(
          '${detail.site.key}:${detail.vod.vodId}:${detail.lineIndex.value}');
    }
    kind.value = result.type;
    error.value = '';
    _applyPayload(result);
    unawaited(_prefetchNextChapters());
    recordProgress();
    _ensureReadTicker();
  }

  void _applyPayload(T4PlayResult result) {
    try {
      if (result.type == PlayType.novel) {
        novel.value = PlayResolver.parseNovelPayload(result.url);
      } else if (result.type == PlayType.pics) {
        comic.value = PlayResolver.parsePicsPayload(
          result.url,
          playHeaders: result.headers,
        );
      }
    } on FormatException catch (e) {
      error.value = '内容解析失败：$e';
    }
  }

  /// 漫画章图片请求头 + 章页地址（Referer/相对地址补全
  /// 基准）：章地址在 legado_chapters.json 的 urls 里，
  /// 读不到回落书地址；源还在时带源 header/登录 cookie
  /// （与文件下载同一口径），源已删只带 Referer。
  /// 失败/超时不拦看图，返回仅 Referer 的头。
  Future<(List<Map<String, String>>, String)> _comicHeaders(
    NovelShelfItem? item,
    int index,
    List<String> images,
  ) async {
    if (item == null) {
      return (
        [for (final _ in images) const <String, String>{}],
        '',
      );
    }
    var referer = item.site['bookUrl']?.toString() ?? '';
    try {
      final file = File(
        '${NovelDownloadService.bookDirPath(item.key)}'
        '/legado_chapters.json',
      );
      if (file.existsSync()) {
        final meta = JsonUtils.parseMap(await file.readAsString());
        final urls = meta?['urls'];
        if (urls is List && index >= 0 && index < urls.length) {
          final chapterUrl = urls[index].toString();
          if (chapterUrl.isNotEmpty) referer = chapterUrl;
        }
      }
    } catch (_) {
      // 章表读不到就用书地址当 Referer
    }
    final fallback = <String, String>{
      if (referer.isNotEmpty) 'Referer': referer,
    };
    try {
      // 超时不拦看图：ensureLoaded/header JS 求值卡住时旧版
      // 无超时，整章漫画堵在 loading 约一分钟才出来
      Future<(List<Map<String, String>>, String)> load() async {
        await LegadoSourceService.to.ensureLoaded();
        final source = LegadoSourceService.to.byUrl(
          item.site['sourceUrl']?.toString() ?? '',
          packId: item.site['sourcePackId']?.toString() ?? '',
        );
        if (source == null) {
          return ([for (final _ in images) fallback], referer);
        }
        // 基底不带罐 cookie：旧版 base 已混入首图 host 的
        // 登录 cookie，再逐图合并等于串发给所有 CDN host，
        // jar 为空的图也保留首图 cookie（没修净）
        final base = await LegadoBookService.downloadHeaders(
          source,
          images.first,
          referer: referer,
          withCookie: false,
        );
        String? staticKey;
        for (final k in base.keys) {
          if (k.toLowerCase() == 'cookie') staticKey = k;
        }
        final staticCookie =
            staticKey == null ? '' : base[staticKey]!;
        final perImage = <Map<String, String>>[];
        for (final image in images) {
          final resolved = referer.isEmpty
              ? image
              : LegadoRule.resolveUrl(referer, image);
          final jar = LegadoStateStore.cookieForUrl(
            source.key,
            resolved,
            jarEnabled: source.cookieJar,
          );
          final headers = {...base};
          if (staticKey != null && staticKey != 'Cookie') {
            headers.remove(staticKey);
          }
          final merged =
              LegadoStateStore.mergeCookieHeader(staticCookie, jar);
          if (merged.isEmpty) {
            headers.remove('Cookie');
          } else {
            headers['Cookie'] = merged;
          }
          perImage.add(headers);
        }
        return (perImage, referer);
      }

      return await load().timeout(const Duration(seconds: 5));
    } catch (_) {
      return ([for (final _ in images) fallback], referer);
    }
  }

  /// 翻章：在线取集地址重新 resolve（最终裁判仍是 play 解析——解析出
  /// 视频内容则交回详情播放器，防源名不规范 §二#4）；离线读本地文件
  Future<void> openChapter(int index) async {
    if (isOffline) {
      if (index < 0 || index >= offlineTitles.length) {
        SmartDialog.showToast(index <= 0 ? '已经是第一章了' : '已是最后一章');
        return;
      }
      final seq = ++_offlineOpenSeq;
      _chapterToken?.cancel();
      final chapterToken = LegadoWebViewCancelToken();
      _chapterToken = chapterToken;
      loading.value = true;
      error.value = '';
      String? content;
      if (NovelDownloadService.hasChapter(offlineKey.value, index)) {
        content =
            await NovelDownloadService.readChapter(offlineKey.value, index);
      } else if (offlineItem?.kind == ShelfKind.legado) {
        // 书源在线书：缺章现抓并缓存
        try {
          content = await LegadoBookService.fetchAndCacheChapter(
            offlineItem!,
            index,
            cancelToken: chapterToken,
          );
        } catch (e) {
          // 已被更新的翻章/退出取消：旧请求报错不许盖掉新章
          // 状态、不弹 toast（取消后旧请求报错审计项）
          if (seq != _offlineOpenSeq) return;
          loading.value = false;
          error.value = '章节加载失败：$e';
          SmartDialog.showToast('章节加载失败');
          return;
        }
      } else {
        loading.value = false;
        SmartDialog.showToast('该章节未下载，去下载管理续传');
        return;
      }
      if (seq != _offlineOpenSeq) return;
      if (content == null) {
        loading.value = false;
        error.value = '章节文件读取失败';
        return;
      }
      error.value = '';
      novelScrollRatio = 0;
      offlineChapter.value = index;
      // 漫画离线章：正文占位行/裸地址提取图片走 pics 渲染，
      // 无图（公告章/规则失效）回落小说模式看文字。图片
      // 请求带源头（源 header/登录 cookie/章页 Referer），
      // 裸请求防盗链图床直接 403（审计小修）；相对地址
      // 按章页补全。
      final images =
          _isComicItem(offlineItem) ? extractImageUrls(content) : const <String>[];
      if (images.isNotEmpty) {
        final (headersList, referer) =
            await _comicHeaders(offlineItem, index, images);
        if (seq != _offlineOpenSeq) return;
        loading.value = false;
        comicPage = 0;
        kind.value = PlayType.pics;
        novel.value = null;
        comic.value = ComicChapterImages(
          title: offlineTitles[index],
          images: [
            for (var i = 0; i < images.length; i++)
              ComicImage(
                url: referer.isEmpty
                    ? images[i]
                    : LegadoRule.resolveUrl(referer, images[i]),
                headers: headersList[i],
              ),
          ],
        );
      } else {
        loading.value = false;
        kind.value = PlayType.novel;
        comic.value = null;
        novel.value = NovelChapterContent(
          title: offlineTitles[index],
          content: content,
        );
      }
      NovelDownloadService.to.updateReadProgress(
          offlineKey.value, index, 0);
      return;
    }
    final detail = _detail;
    if (detail.lines.isEmpty) return;
    // 跨书/跨线路失效（换源原地复用控制器，见 _invalidateStalePrefetch 注释）
    _invalidateStalePrefetch(
        '${detail.site.key}:${detail.vod.vodId}:${detail.lineIndex.value}');
    final line = detail.lines[detail.lineIndex.value];
    if (index < 0 || index >= line.episodes.length) {
      SmartDialog.showToast(index <= 0 ? '已经是第一章了' : '已是最后一章');
      return;
    }
    // 在线翻章序号守卫：连点/快速跳章时先发后到的旧请求
    // 不许覆盖新章、旧报错不许盖新章 loading/error
    final seq = ++_onlineOpenSeq;
    loading.value = true;
    error.value = '';
    try {
      // 翻章解析：本地引擎源按「本地源限速」档位（无限制档不截断），
      // HTTP 源维持 20s 快速失败
      var result = _prefetch.remove(index);
      result ??= await LocalSourceLimits.runForSite<T4PlayResult>(
        detail.site,
        detail.resolver.resolve(
          playUrl: line.episodes[index].url,
          flag: line.name,
        ),
        'play',
        httpFallback: const Duration(seconds: 20),
      );
      if (seq != _onlineOpenSeq) return;
      if (result.type != PlayType.novel && result.type != PlayType.pics) {
        loading.value = false;
        await detail.playEpisode(detail.lineIndex.value, index);
        return;
      }
      detail.episodeIndex.value = index;
      kind.value = result.type;
      novelScrollRatio = 0;
      comicPage = 0;
      _applyPayload(result);
      loading.value = false;
      unawaited(_prefetchNextChapters());
      recordProgress();
    } on TimeoutException {
      if (seq != _onlineOpenSeq) return;
      loading.value = false;
      error.value = '加载超时，请重试';
    } catch (e) {
      if (seq != _onlineOpenSeq) return;
      loading.value = false;
      error.value = '加载失败：$e';
    }
  }

  Future<void> nextChapter() => openChapter(chapterIndex + 1);

  Future<void> prevChapter() => openChapter(chapterIndex - 1);

  /// 预取下 2 章正文（仅 novel；漫画预取由 ComicReaderView 走 T4ImageCache）
  Future<void> _prefetchNextChapters() async {
    final detail = _detail;
    if (detail.lines.isEmpty) return;
    final line = detail.lines[detail.lineIndex.value];
    for (var i = 1; i <= _prefetchAhead; i++) {
      final idx = detail.episodeIndex.value + i;
      if (idx >= line.episodes.length || _prefetch.containsKey(idx)) break;
      unawaited(_prefetchChapter(line, idx));
    }
  }

  Future<void> _prefetchChapter(T4PlayLine line, int idx) async {
    try {
      // 后台预取：本地引擎源跟档位（后台不该偷偷把用户的「无限制」截成
      // 20s），HTTP 源维持 20s
      final result = await LocalSourceLimits.runForSite(
        _detail.site,
        _detail.resolver.resolve(
          playUrl: line.episodes[idx].url,
          flag: line.name,
        ),
        'play',
        httpFallback: const Duration(seconds: 20),
      );
      if (result.type != PlayType.novel) return;
      _prefetch[idx] = result;
      while (_prefetch.length > _prefetchMax) {
        _prefetch.remove(_prefetch.keys.first);
      }
    } catch (_) {
      // 预取失败静默：真切到该章时走正常解析
    }
  }

  // ===== 进度记忆（复用 HistoryService，docs/reader/READER-DESIGN.md §3.5）=====

  Timer? _progressDebounce;

  /// 滚动中防抖（1.5s）静默更新（view 每帧滚动手调）
  void reportScrollRatio(double ratio) {
    novelScrollRatio = ratio.clamp(0.0, 1.0);
    _debouncedRecord();
  }

  void reportComicPage(int page) {
    comicPage = page;
    _debouncedRecord();
  }

  void _debouncedRecord() {
    _progressDebounce?.cancel();
    _progressDebounce = Timer(const Duration(milliseconds: 1500), recordProgress);
  }

  /// 立即落盘：翻章/退页/退后台调用（离线写书架进度记忆）
  void recordProgress() {
    _progressDebounce?.cancel();
    final k = kind.value;
    if (k == null) return;
    if (isOffline) {
      NovelDownloadService.to.updateReadProgress(
          offlineKey.value, offlineChapter.value, novelScrollRatio);
      return;
    }
    final d = _detail;
    HistoryService.to.record(
      tuple: SiteTuple(
          key: d.site.key, api: d.site.api, ext: d.site.ext, sourceType: d.site.sourceType),
      vod: d.vod,
      lineIndex: d.lineIndex.value,
      episodeIndex: d.episodeIndex.value,
      positionSeconds: 0,
      readerScrollRatio: k == PlayType.novel ? novelScrollRatio : null,
      readerPage: k == PlayType.pics ? comicPage : null,
    );
    // 在线阅读进度同步书架副标（该书下载过才在 shelf 里，离线分页上面已写）
    final shelfKey = NovelDownloadService.shelfKey(d.site.key, d.vod.vodId);
    if (NovelDownloadService.to.items.containsKey(shelfKey)) {
      NovelDownloadService.to.updateReadProgress(
          shelfKey, d.episodeIndex.value, novelScrollRatio);
    }
    debugPrint('[DSDEBUG] reader progress ch=${d.episodeIndex.value} '
        'ratio=$novelScrollRatio page=$comicPage');
  }

  @override
  void onClose() {
    // 退页先落盘再取消防抖（Pro 0.0.28：旧版直接 cancel，
    // 最后几页进度丢了，阅读记录不跟随）
    recordProgress();
    _offlineOpenSeq++;
    _onlineOpenSeq++;
    _chapterToken?.cancel();
    _progressDebounce?.cancel();
    _stopReadTicker();
    _keepAwakeWorker?.dispose();
    try {
      WakelockPlus.disable();
    } catch (_) {
      // 离开阅读时常亮复位失败：静默
    }
    super.onClose();
  }
}
