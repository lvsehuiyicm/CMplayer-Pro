import 'dart:async'
    show Completer, StreamSubscription, TimeoutException, Timer, unawaited;
import 'dart:io' show Platform;
import 'dart:ui' show Rect;

import 'package:ds_player/models/common/play_repeat_mode.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/services/book/legado_book_service.dart';
import 'package:ds_player/services/book/legado_http.dart';
import 'package:ds_player/services/book/legado_media.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_rule.dart';
import 'package:ds_player/services/book/legado_source_service.dart';
import 'package:ds_player/services/media/image_cache.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:ds_player/services/site/local_source_limits.dart';
import 'package:ds_player/services/music/media_notif.dart';
import 'package:ds_player/services/music/music_core.dart';
import 'package:ds_player/services/music/music_favorite_service.dart';
import 'package:ds_player/services/music/music_media_handler.dart';
import 'package:ds_player/services/music/music_queue.dart';
import 'package:ds_player/services/music/music_track.dart';
import 'package:ds_player/services/music/island_overlay.dart';
import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/services/music/lx_chart_service.dart';
import 'package:ds_player/services/music/lx_source_service.dart';
import 'package:ds_player/services/music/music_user_library_service.dart';
import 'package:ds_player/services/music/music_widget_spec.dart';
import 'package:ds_player/services/t4/play_resolver.dart';
import 'package:ds_player/services/t4/t4_client.dart';
import 'package:ds_player/services/infra/app_shutdown.dart';
import 'package:ds_player/services/media/traffic_stat.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/local_path.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/material.dart' show IconData, Icons;
import 'package:flutter/services.dart' show SystemNavigator;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';

/// 音乐播放态
enum MusicPlayState { idle, buffering, playing, paused, stopped }

/// 音乐播放器状态中枢（docs/music/MUSIC-PLAYER-DESIGN.md §四，GetxService 对外
/// 唯一门面）：队列/当前索引/循环模式/播放态/悬浮球显隐 Rx；懒解析管线；
/// 系统媒体会话发布；视频互斥（pauseForVideo）。
class MusicController extends GetxService {
  static MusicController get to => Get.find();

  /// 队列（UI 订阅：播放列表/迷你条/悬浮球封面）
  final queue = RxList<MusicTrack>();

  /// 当前轨道下标（-1 = 无）
  final index = (-1).obs;

  final playState = MusicPlayState.idle.obs;
  final positionMs = 0.obs;
  final durationMs = 0.obs;

  /// 当前轨懒解析中（选集点起播 → 音乐播放页 loading 态）
  final resolving = false.obs;

  /// 播放方式（2026-12-14 xu 定四种：顺序播放/列表循环/单曲循环/
  /// 随机播放）。mode 承载前三档，shuffle=true 即随机播放；
  /// PlayRepeatMode.stop 音乐侧退役，仅作旧持久化迁移兼容
  final mode = PlayRepeatMode.listLoop.obs;
  final shuffle = false.obs;

  /// 歌单页收藏/历史卡各自的播放方式（0顺序/1列表循环/
  /// 2单曲循环/3随机）：两卡独立切换、独立落盘，互不影响
  /// （xu 2026-12-15「应该是独立的，各管各的」）；点卡片
  /// 「播放」时才把该卡方式套到全局队列
  final favCardMode = 1.obs;
  final historyCardMode = 1.obs;

  static const cardModeTitles = ['顺序', '列表循环', '单曲循环', '随机'];
  static const cardModeIcons = [
    Icons.playlist_play_rounded,
    Icons.repeat_rounded,
    Icons.repeat_one_rounded,
    Icons.shuffle_rounded,
  ];

  /// 轮换某张卡的方式（只改该卡显示与落盘，不动全局/另一张卡）
  void cycleCardMode({required bool favorites}) {
    final rx = favorites ? favCardMode : historyCardMode;
    rx.value = (rx.value + 1) % 4;
    if (favorites) {
      Pref.musicFavCardMode = rx.value;
    } else {
      Pref.musicHistoryCardMode = rx.value;
    }
  }

  /// 把某张卡的方式套到全局（点该卡「播放」时调用）
  void applyCardMode({required bool favorites}) {
    final idx = favorites ? favCardMode.value : historyCardMode.value;
    switch (idx) {
      case 0:
        selectPlayMode(PlayRepeatMode.sequence, remind: false);
      case 2:
        selectPlayMode(PlayRepeatMode.oneLoop, remind: false);
      case 3:
        selectPlayMode(PlayRepeatMode.sequence,
            shuffle: true, remind: false);
      default:
        selectPlayMode(PlayRepeatMode.listLoop, remind: false);
    }
  }

  /// 播放方式汉字提醒（xu 2026-12-15：切换时要有汉字提醒，
  /// 目前是什么模式）：宿主层居中浮层 pill 渲染，不走底部
  /// SmartDialog toast——toast 贴底部，正好被悬浮播放条与
  /// 底栏挡住，真机看不见。seq 每提醒一次 +1，宿主监听重启
  /// 显示计时；同状态重复点也提醒。
  final modeToastText = ''.obs;
  final modeToastSeq = 0.obs;

  /// 提醒锚点（被点方式按钮的全局矩形，xu 2026-12-15：提醒
  /// 放按钮右边与按钮对齐）；无锚点（设置弹窗等）宿主回落底部
  final modeToastAnchor = Rxn<Rect>();

  /// 前台挂件形态（融合篇 §七：悬浮球融合/岛形胶囊/关闭，三选一）
  final widgetForm = MusicWidgetForm.ball.obs;

  /// 挂件前台隐藏态（熔断区/长按菜单触发）：只藏 UI 不停播，通知栏/锁屏照常控制
  final widgetHidden = false.obs;

  /// 视频接管前台（详情页视频起播置位，播放终止/页面退出复位）：融合篇 §三
  /// ——视频起播挂件隐藏，视频停止回挂件
  final videoForeground = false.obs;

  /// 通知栏封面（本地缓存文件路径，切轨异步回填后重发布）
  final _artPath = ''.obs;

  /// 定时关闭剩余秒数（0=未开启；播放页倒计时展示）
  final sleepRemainingSec = 0.obs;

  /// 定时关闭「播完当前歌曲」：当前轨播完即停，不进下一首
  /// （与播放方式无关，单曲循环亦停）
  final sleepAfterCurrent = false.obs;

  Timer? _sleepTimer;
  DateTime? _sleepEndsAt;
  bool _sleepFading = false;

  /// 歌词后台补齐在途轨 id（防同轨重复请求）
  final _lyricFetching = <String>{};

  /// 歌词加载中（播放页显示「正在加载歌词…」，全失败才「暂无歌词」）
  final lyricLoading = false.obs;

  /// 歌词缓存（歌名|歌手 → lrc），同曲重播直接用不再请求
  final _lyricCache = <String, String>{};

  MusicQueue _q = MusicQueue();
  MusicCore? _core;

  /// 起播代际：每次 _startCurrent/stopAndClear +1。解析/装载
  /// 任何 await 回来先对代际，过期轮次静默丢弃——不碰状态、
  /// 不计失败、不停引擎（审计严重项：快速切歌播错、旧失败
  /// 停新歌、解析期旧歌响/界面停/复活，根源都是无代际守卫）
  int _startSeq = 0;
  int _errorStreak = 0;

  /// 暂停意图：解析/装载期按暂停先记意图，装载完成不自动
  /// 起播（旧实现 pause 只改 UI 态，load 的 autoplay 完成
  /// 后照样出声——「暂停进视频失效」）
  bool _pauseIntent = false;

  /// 点歌意图代际：点歌预解析（playLxList/历史整列）在队列
  /// 代际之外 await 解析，期间用户暂停/切影视/点别的歌/
  /// 切歌/停播都应作废这次起播——旧实现解析回来无条件
  /// openFromTracks，暂停了/切到影视仍突然起播（审计中等项）。
  /// 点歌方 begin 后捕获，解析回来先验 [playIntentCurrent]。
  int _playIntentSeq = 0;

  Completer<void>? _playIntentCancel;

  int beginPlayIntent() {
    // 新点歌 supersede 旧预解析：旧竞速真取消，不占执行位
    final old = _playIntentCancel;
    if (old != null && !old.isCompleted) old.complete();
    _playIntentCancel = Completer<void>();
    return ++_playIntentSeq;
  }

  bool playIntentCurrent(int seq) => seq == _playIntentSeq;

  /// 当前点歌意图的取消信号（预解析竞速传入）
  Future<void>? get playIntentCancelSignal => _playIntentCancel?.future;

  void cancelPlayIntent() {
    _playIntentSeq++;
    final c = _playIntentCancel;
    if (c != null && !c.isCompleted) c.complete();
  }

  /// 队列内懒解析取消信号：切歌新一轮 _startCurrent 完成
  /// 上一轮信号，旧解析竞速中断销毁不堵新歌
  Completer<void>? _resolveCancel;

  /// 引擎当前装载轨 id（load 成功后置位）：引擎事件无轨道
  /// 归因，靠它把旧轨迟到的 error/completed/position 事件
  /// 挡在新轨之外
  String _engineTrackId = '';
  // 当前轨 load 已成功返回。起播期（resolve/load 未返回）引擎错误事件一律
  // 丢弃——该阶段失败已由 load 异常路径处置，而 just_audio 一次起播失败会经
  // errorStream 事件与 load 异常「双通道」到达，事件无轨道归因，起播期消费
  // 它必把旧轨错误打到切链后的新轨上（好轨连环误杀 → 3 连熔断，2026-10-08）
  bool _engineReady = false;
  DateTime _lastProgressPublish = DateTime.fromMillisecondsSinceEpoch(0);
  StreamSubscription? _coreSubs;

  bool get isActive => queue.isNotEmpty;

  /// 挂件可见性（music_overlay_host 用）：stopped（播完/熔断停止）队列虽
  /// 保留供恢复播放，但挂件不该常驻——否则视频页/续播页起播前会闪出旧
  /// 队列的挂件再消失（2026-09-22 用户实锤）
  bool get widgetVisible =>
      isActive && playState.value != MusicPlayState.stopped;
  MusicTrack? get current => _q.current;
  bool get isPlaying => playState.value == MusicPlayState.playing;

  /// 收藏判定链（设计 §六）：已解析音频直链可收藏；恢复态占位轨
  /// 带再解析素材（洛雪/影视/书源）同样可收藏——收藏盒存素材、
  /// 播放时转占位重解析，不因还没点播放就把收藏心置灰
  bool get canFavorite {
    final t = current;
    if (t == null || t.dead || t.isLocal) return false;
    if (t.canFavorite) return true;
    return t.pending != null &&
        (t.lxInfo != null ||
            ((t.resolveUrl?.isNotEmpty ?? false) &&
                ((t.siteApi?.isNotEmpty ?? false) || t.siteKey == 'legado')));
  }

  /// 当前轨是否已收藏（Obx 内读取 favorites 注册依赖）
  bool get isCurrentFav {
    final t = current;
    if (t == null || t.url.isEmpty) return false;
    return MusicFavoriteService.to.isFavTrack(t);
  }

  /// 播放方式 UI 文案（shuffle 即「随机播放」；oneLoop 音乐侧叫
  /// 「单曲循环」，不用视频侧的「单集循环」）
  String get modeTitle {
    if (shuffle.value) return '随机播放';
    return switch (mode.value) {
      PlayRepeatMode.oneLoop => '单曲循环',
      PlayRepeatMode.listLoop => '列表循环',
      PlayRepeatMode.sequence || PlayRepeatMode.stop => '顺序播放',
    };
  }

  /// 播放方式图标（播放页/队列 chip 与文案同源）
  IconData get modeIcon {
    if (shuffle.value) return Icons.shuffle_rounded;
    return switch (mode.value) {
      PlayRepeatMode.oneLoop => Icons.repeat_one_rounded,
      PlayRepeatMode.listLoop => Icons.repeat_rounded,
      PlayRepeatMode.sequence || PlayRepeatMode.stop =>
        Icons.playlist_play_rounded,
    };
  }

  /// audio_service 处理器（Android 上由 main() AudioService.init 创建；
  /// 桌面恒 null——发布调用自然跳过）
  MusicMediaHandler? get _handler => MusicMediaHandler.instance;

  @override
  void onInit() {
    super.onInit();
    mode.value = PlayRepeatMode
        .values[Pref.musicRepeatMode.clamp(0, PlayRepeatMode.values.length - 1)];
    shuffle.value = Pref.musicShuffle;
    favCardMode.value = Pref.musicFavCardMode.clamp(0, 3);
    historyCardMode.value = Pref.musicHistoryCardMode.clamp(0, 3);
    // 旧五态环的「播完停止」退役迁移：非随机且停在 stop → 顺序播放
    if (!shuffle.value && mode.value == PlayRepeatMode.stop) {
      mode.value = PlayRepeatMode.sequence;
      Pref.musicRepeatMode = PlayRepeatMode.sequence.index;
    }
    widgetForm.value = _loadWidgetForm();
    _restorePlaybackSnapshot();
    // 后台灵动岛大卡片控制（prev/play/next/fav/open/close）接现有播放器/我喜欢
    IslandOverlay.ensureActionHandler();
    IslandOverlay.onAction = (action) {
      switch (action) {
        case 'prev':
          unawaited(playPrev());
        case 'play':
          unawaited(playPause());
        case 'next':
          unawaited(playNext());
        case 'fav':
          unawaited(toggleFav().then((_) => updateIslandOverlay()));
        case 'open':
          // 点大卡片非按钮区/应用图标（xu 2026-12-18 定）：打开应用
          // 进正在播放页。原生已拉起应用；动作先到（还在后台）记
          // 待办、回前台 syncIslandOverlay 时推页，动作后到（已回
          // 前台）直接推，避免后台导航竞态丢页
          if (_islandBackgrounded) {
            _islandOpenPlayerPending = true;
          } else {
            openPlayerPage();
          }
        case 'close':
          // 大卡片右上角关闭（xu 2026-12-17 纠正）：就是退出应用——
          // 停音乐、收岛、走 AppShutdown 清算后退出，不是只收岛
          unawaited(_exitFromIsland());
      }
    };
  }

  /// 形态装载：新键优先；未写入（老版本升级）→ 旧双开关迁移
  MusicWidgetForm _loadWidgetForm() {
    final stored = Pref.musicWidgetForm;
    if (stored != null) {
      return MusicWidgetForm
          .values[stored.clamp(0, MusicWidgetForm.values.length - 1)];
    }
    return migrateWidgetForm(
      ballEnabled: Pref.musicBallEnabled,
      miniBarEnabled: Pref.musicMiniBarEnabled,
    );
  }

  // ============ 正在播放快照（0.0.78 xu：退出再进去不知道播到哪）============
  // 队列/进度此前只在内存，进程一退全丢、重进悬浮条与播放页空白。
  // 队列变更落队列快照，进度随 _publishProgress 每秒节流落盘；
  // 重进恢复为暂停态显示当前歌/进度，不自动出声，点播放从原位置续。

  int _snapshotStart = 0;
  int _snapshotLength = 0;

  /// 快照已因播完/定时/关闭清除：迟到进度发布/退出清算不许再存回去，
  /// 下次真起播（_startCurrent）解除
  bool _snapshotSuppressed = false;

  void _saveQueueSnapshot() {
    if (queue.isEmpty || _snapshotSuppressed) return;
    // 超长队列只存当前歌前后窗口，防整季/整库 JSON 撑爆设置盒
    var start = 0;
    var tracks = queue.toList();
    if (tracks.length > 500) {
      start = (index.value - 100).clamp(0, tracks.length - 500);
      tracks = tracks.sublist(start, start + 500);
    }
    _snapshotStart = start;
    _snapshotLength = tracks.length;
    Pref.musicPlaybackQueue = JsonUtils.encode({
      'start': start,
      'tracks': [for (final tr in tracks) tr.toJson()],
      // 随机序随队列存（相对窗口下标）：退出重进不重新洗牌
      'order': [
        for (final i in _q.order)
          if (i >= start && i < start + tracks.length) i - start,
      ],
    });
  }

  void _saveProgressSnapshot() {
    if (queue.isEmpty || index.value < 0 || _snapshotSuppressed) return;
    // 当前歌走出已存窗口（超 500 首连播）先重存队列窗口，
    // 否则恢复时下标夹回窗口尾、恢复到错歌
    if (index.value < _snapshotStart ||
        index.value >= _snapshotStart + _snapshotLength) {
      _saveQueueSnapshot();
    }
    Pref.musicPlaybackProgress = JsonUtils.encode({
      'index': index.value,
      'positionMs': positionMs.value,
      'durationMs': durationMs.value,
    });
  }

  void _clearPlaybackSnapshot() {
    _snapshotSuppressed = true;
    _snapshotStart = 0;
    _snapshotLength = 0;
    Pref.musicPlaybackQueue = null;
    Pref.musicPlaybackProgress = null;
  }

  void _restorePlaybackSnapshot() {
    try {
      final rawQ = Pref.musicPlaybackQueue;
      if (rawQ == null) return;
      final q = JsonUtils.parseStrict(rawQ);
      if (q is! Map) return;
      final rawTracks = q['tracks'];
      if (rawTracks is! List || rawTracks.isEmpty) return;
      final start = (q['start'] as num?)?.toInt() ?? 0;
      // 不滤空标题轨：滤掉会让后面下标整体移位、恢复到错歌
      final tracks = <MusicTrack>[
        for (final e in rawTracks)
          if (e is Map) MusicTrack.fromJson(e).asPendingIfResolvable(),
      ];
      if (tracks.isEmpty || tracks.every((tr) => tr.title.isEmpty)) return;
      var idx = 0;
      var pos = 0;
      var dur = 0;
      final rawP = Pref.musicPlaybackProgress;
      if (rawP != null) {
        final pr = JsonUtils.parseStrict(rawP);
        if (pr is Map) {
          idx = ((pr['index'] as num?)?.toInt() ?? 0) - start;
          pos = (pr['positionMs'] as num?)?.toInt() ?? 0;
          dur = (pr['durationMs'] as num?)?.toInt() ?? 0;
        }
      }
      idx = idx.clamp(0, tracks.length - 1);
      _snapshotStart = start;
      _snapshotLength = tracks.length;
      // 先关随机建队防 replaceAll 重洗，再按快照恢复随机序
      _q = MusicQueue(mode: mode.value)
        ..replaceAll(tracks, startIndex: idx);
      _q.shuffle = shuffle.value;
      final rawOrder = q['order'];
      if (shuffle.value && rawOrder is List) {
        _q.restoreOrder([
          for (final e in rawOrder)
            if (e is num) e.toInt(),
        ]);
      } else if (shuffle.value) {
        _q.restoreOrder(const []);
      }
      queue.assignAll(tracks);
      index.value = idx;
      durationMs.value = dur > 0 ? dur : tracks[idx].durationMs;
      positionMs.value =
          durationMs.value > 0 ? pos.clamp(0, durationMs.value) : pos;
      _pauseIntent = true;
      playState.value = MusicPlayState.paused;
      // 归一化落盘：恢复队列只是原队列的窗口（超 500 首时磁盘
      // start>0、进度存的是原队列绝对下标），内存队列已是窗口本身。
      // 不归一化的话恢复后切播放方式重存队列（start 变 0）而进度
      // 仍是绝对下标，杀进程重进下标夹到窗口尾、恢复到错歌；
      // 拖进度同理靠巧合重存才对。恢复完立刻按窗口口径重存一对。
      _snapshotStart = 0;
      _snapshotLength = tracks.length;
      _snapshotSuppressed = false;
      _saveQueueSnapshot();
      _saveProgressSnapshot();
      // 歌词恢复显示：快照没存上词时不等点播放，恢复即后台补词
      final cur = tracks[idx];
      if (cur.lrc.isEmpty) unawaited(_backfillLyric(cur));
    } catch (_) {
      // 快照损坏不挡启动，清掉下次不再读
      _clearPlaybackSnapshot();
    }
  }

  /// 双击退出退后台、马上重开（进程没死）：AppShutdown 清算已清
  /// 队列留快照，回前台复活时重新恢复正在播放，底部条回来；
  /// 队列还在（普通退后台）不动。冷启动走 onInit 同一恢复。
  void restoreAfterRevive() {
    if (queue.isNotEmpty) return;
    _restorePlaybackSnapshot();
  }

  MusicCore get _ensureCore => _core ??= MusicCore.create();

  void _bindCoreEvents(MusicCore core) {
    _coreSubs?.cancel();
    _coreSubs = core.events.listen(_onCoreEvent);
  }

  // ============ 入口：详情页单点分流接管（设计 §四）============

  /// 详情页选集起播音频接管：整季选集懒解析入队并起播 [startIndex]。
  /// [resolvedStart] = 本集已解析的 direct 产物（非空且音频直链 → 直接回填，
  /// 免二次解析）；null = 全部占位（本集起播时再解析）
  Future<void> openFromDetail({
    required T4Site site,
    required T4Vod vod,
    required List<T4Episode> episodes,
    required int startIndex,
    required String lineName,
    T4PlayResult? resolvedStart,
    bool mergeMode = false,
  }) async {
    if (episodes.isEmpty) return;
    cancelPlayIntent();
    videoForeground.value = false; // 音乐接管前台：挂件回显（融合篇 §三）
    _pauseIntent = false;
    final tracks = <MusicTrack>[];
    for (var i = 0; i < episodes.length; i++) {
      tracks.add(_trackFromEpisode(
        site: site,
        vod: vod,
        ep: episodes[i],
        lineName: lineName,
        episodeIndex: i,
        resolved: i == startIndex ? resolvedStart : null,
        mergeMode: mergeMode,
      ));
    }
    // 复用已建引擎：循环/队列状态由 MusicQueue 管理，引擎只换源
    if (_core == null) {
      _core = _ensureCore;
      _bindCoreEvents(_core!);
    }
    _q = MusicQueue(
      mode: mode.value,
      shuffle: shuffle.value,
    )..replaceAll(tracks, startIndex: startIndex);
    queue.assignAll(tracks);
    _saveQueueSnapshot();
    _artPath.value = '';
    await _playAt(_q.index);
  }

  /// 「我的音乐」播放全部——收藏/本地两分区共用的泛化入口（升级篇 §4.5）：
  /// 传入轨道均为已解析直链（收藏轨/本地 file:// 轨），零解析起播。
  /// [shuffle] 缺省沿用全局随机位；显式传 false 可本次按列表顺序建队
  /// 而不动全局位（「播放全部」按钮语义，用户拍板 A：与「随机」按钮对称）
  Future<void> openFromTracks(List<MusicTrack> tracks,
      {int startIndex = 0, bool? shuffle}) async {
    if (tracks.isEmpty) return;
    cancelPlayIntent();
    videoForeground.value = false;
    _pauseIntent = false;
    if (_core == null) {
      _core = _ensureCore;
      _bindCoreEvents(_core!);
    }
    _q = MusicQueue(mode: mode.value, shuffle: shuffle ?? this.shuffle.value)
      ..replaceAll(tracks, startIndex: startIndex);
    queue.assignAll(tracks);
    _saveQueueSnapshot();
    _artPath.value = '';
    await _playAt(_q.index);
  }

  /// 收藏分区播放全部（[openFromTracks] 薄壳，现调用点不动）
  Future<void> openFromFavorites({int startIndex = 0, bool? shuffle}) =>
      openFromTracks(
          // 收藏存的是旧直链（洛雪/影视音频直链都会过期）：
          // 带再解析素材的转占位轨，播到重新解析，不拿失效
          // 直链硬播（审计：收藏/历史直链失效）
          [
            for (final t in MusicFavoriteService.to.favorites)
              t.asPendingIfResolvable(),
          ],
          startIndex: startIndex,
          shuffle: shuffle);

  /// 纯音频封面实验兜底（P1，设计 §四分流判定 2）：内核起播后
  /// `isAudioTrack` 判真由 DetailController 调用接管——产物为嗅探/HLS 类
  /// 非直链，可播但不可收藏（audioExt='' → canFavorite=false 置灰）
  Future<void> takeoverFromVideo({
    required T4Site site,
    required T4Vod vod,
    required List<T4Episode> episodes,
    required int startIndex,
    required String lineName,
    required String url,
    required Map<String, String> headers,
  }) {
    final resolved = T4PlayResult(type: PlayType.direct, url: url, headers: headers);
    return openFromDetail(
      site: site,
      vod: vod,
      episodes: episodes,
      startIndex: startIndex,
      lineName: lineName,
      resolvedStart: resolved,
    );
  }

  /// 选集 → 轨道：原始 url 已是音频直链（http + 后缀命中）直接可用免解析；
  /// 否则占位轨道（pending 懒解析素材）
  MusicTrack _trackFromEpisode({
    required T4Site site,
    required T4Vod vod,
    required T4Episode ep,
    required String lineName,
    required int episodeIndex,
    T4PlayResult? resolved,
    bool mergeMode = false,
  }) {
    final base = (
      site: site,
      vod: vod,
      ep: ep,
      lineName: lineName,
      episodeIndex: episodeIndex,
      mergeMode: mergeMode,
    );
    // 起播集已解析：直链直接回填（headers/lrc/pic 随产物——音乐源 lazy
    // 附带歌词与单曲封面）。无后缀产物（B 站音频流 abts 实锤/音乐源免门禁
    // 中转直链）同样直接可用——能走到这里的产物内核已在播或分流判定已放行，
    // 落 pending 重解析必再判「非音频直链」→ 全队跳歌死循环（2026-09-22）。
    // audioExt='' = 可播不可收藏（设计 §四 P1 原语义）
    if (resolved != null && resolved.type == PlayType.direct) {
      final ext = musicAudioExtOf(resolved.url);
      if (ext != null || resolved.url.startsWith('http')) {
        return _trackOf(base).resolved(
          url: resolved.url,
          headers: resolved.headers,
          audioExt: ext ?? '',
          lrc: resolved.lrc,
          pic: resolved.pic,
        );
      }
    }
    // 选集 url 本身是音频直链：零解析可用（防盗链 headers 未知，先裸放）
    final ext = musicAudioExtOf(ep.url);
    if (ext != null && ep.url.startsWith('http')) {
      return _trackOf(base).resolved(url: ep.url, audioExt: ext);
    }
    // 占位轨道：播到本轨才 resolver 实解析（防整季请求风暴）
    return _trackOf(base);
  }

  MusicTrack _trackOf(({
    T4Site site,
    T4Vod vod,
    T4Episode ep,
    String lineName,
    int episodeIndex,
    bool mergeMode,
  }) b) {
    final url = b.ep.url;
    return MusicTrack(
      id: musicTrackId(url),
      url: url,
      title: b.ep.name.trim().isEmpty ? '第${b.episodeIndex + 1}首' : b.ep.name.trim(),
      artist: '${b.vod.vodName} · ${b.site.name}',
      cover: b.vod.vodPic.isEmpty ? null : b.vod.vodPic,
      vodKey: '${b.site.key}:${b.vod.vodId}',
      episodeIndex: b.episodeIndex,
      siteKey: b.site.key,
      siteName: b.site.name,
      siteApi: b.site.api,
      siteExt: b.site.ext,
      sourceType: b.site.sourceType,
      vodName: b.vod.vodName,
      resolveUrl: url,
      lineName: b.lineName,
      // merge 线路选集 url = 条目 vodId：懒解析需先 detail 换真
      mergeVodId: b.mergeMode ? url : null,
      pending: PendingResolve(url: url),
    );
  }

  // ============ 播放控制 ============

  Future<void> _playAt(int i, {bool explicit = true}) async {
    if (queue.isEmpty) return;
    if (explicit) _pauseIntent = false;
    _q.jump(i);
    index.value = _q.index;
    positionMs.value = 0;
    _saveProgressSnapshot();
    await _startCurrent();
  }

  /// 起播当前轨：占位先懒解析（非音频置灰自动跳过），再装载引擎。
  /// 全程代际守卫（见 _startSeq）：快速切歌时旧轮次的解析/装载/
  /// 失败全部静默丢弃；解析开始先停旧引擎，旧歌不陪跑；
  /// load 不 autoplay，代际仍当前且无暂停意图才 play。
  Future<void> _startCurrent({Duration? resumePos}) async {
    // 匿名统计埋点（DISCLAIMER.md §9.1）：音乐全部起播路径的唯一汇聚点
    TrafficStat.onFeatureUse('#music');
    var track = _q.current;
    if (track == null) return;
    if (_core == null) {
      _core = _ensureCore;
      _bindCoreEvents(_core!);
    }
    final seq = ++_startSeq;
    final oldResolve = _resolveCancel;
    if (oldResolve != null && !oldResolve.isCompleted) {
      oldResolve.complete();
    }
    _resolveCancel = Completer<void>();
    bool stale() => seq != _startSeq;
    _engineReady = false; // 新一轮起播开始，错误事件通道失能（见字段注释）
    _engineTrackId = '';
    index.value = _q.index;
    _snapshotSuppressed = false;
    _saveQueueSnapshot();
    resolving.value = track.pending != null;
    positionMs.value = resumePos?.inMilliseconds ?? 0;
    durationMs.value = track.durationMs;
    playState.value =
        _pauseIntent ? MusicPlayState.paused : MusicPlayState.buffering;
    _artPath.value = '';
    _publishTrack(track);
    // 先停旧引擎：解析期旧歌继续响、界面却已切新歌是审计实锤；
    // stop 同时作废核心侧在途 load（core _loadSeq）
    try {
      await _core?.stop();
    } catch (_) {}
    if (stale()) return;
    if (track.pending != null) {
      final resolved = await _resolvePending(track, seq);
      if (stale()) return; // 解析期间已切歌/清队列，过期丢弃
      resolving.value = false;
      // 按轨道身份定位槽位：解析期间移除前面的轨会让下标移位，
      // 写 _q.index 会把结果写到别的歌上
      final slot = _q.indexOfTrack(track);
      if (slot < 0) return;
      if (resolved == null) {
        // 解析产物非音频直链 → 置灰自动跳过（设计 §三）。跳过也是失败：
        // 计入连续失败熔断（abts 全坏队列曾借这条路绕开 _errorStreak
        // 无限跳歌，2026-09-22），成功装载在 _startCurrent 统一清零
        final deadTrack = track.asDead;
        _q.tracks[slot] = deadTrack;
        if (slot < queue.length) queue[slot] = deadTrack;
        SmartDialog.showToast(
            track.lxInfo != null || track.siteKey == 'legado'
                ? '「${track.title}」解析失败，已跳过'
                : '「${track.title}」不是音频直链，已跳过');
        _errorStreak++;
        if (_errorStreak >= 3 || _errorStreak >= queue.length) {
          await _setStopped('连续 $_errorStreak 首播放失败，已停止播放');
          return;
        }
        await _skipDeadFrom(slot + 1);
        return;
      }
      _q.tracks[slot] = resolved;
      // queue（RxList）与 _q.tracks 必须同位替换：只 refresh 不换对象的话
      // UI 侧读到占位旧对象（歌词/封面/直链 url 全在 resolved 上，播放页
      // 歌词不显示、播放列表徽标不更新）
      if (slot < queue.length) queue[slot] = resolved;
      track = resolved;
      if (_q.current?.id != track.id && _q.indexOfTrack(track) != _q.index) {
        return; // 当前轨已被换走（无代际变化的移除路径兜底）
      }
    }
    if (track.dead) {
      await _skipDeadFrom(_q.index + 1);
      return;
    }
    positionMs.value = resumePos?.inMilliseconds ?? 0;
    durationMs.value = track.durationMs;
    playState.value =
        _pauseIntent ? MusicPlayState.paused : MusicPlayState.buffering;
    unawaited(_fetchArt(track));
    _publishTrack(track);
    try {
      // 弱网下 just_audio 的 setAudioSource 会挂到平台真正起播，无超时
      // 则整条起播链卡死（resolving/切歌全冻结）；20s 与 resolve 同款。
      // autoplay=false：装载完成先验代际+暂停意图再 play，过期轮次
      // 装载成功也绝不出声（快速切歌播错的最后一道闸）
      await _ensureCore
          .load(track, autoplay: false, initialPosition: resumePos)
          .timeout(const Duration(seconds: 20));
      if (stale()) return;
      // 成功装载才清零（清零不能放起播前：否则自动跳歌链每次都打断
      // 连续失败计数，「连跳 N 次熔断」永远无法到达）；此后引擎错误事件
      // 才可信并归因到当前轨（_engineReady + _engineTrackId）
      _engineReady = true;
      _engineTrackId = track.id;
      _errorStreak = 0;
      _restoreVolumeIfFaded();
      // 收藏失效恢复：这首能播了，清收藏盒里的失效标记
      unawaited(MusicFavoriteService.to.markOkTrack(track));
      // 播放历史（本地+洛雪+收藏等全部起播路径唯一汇聚点）；
      // 记录失败绝不能连累起播（本段在 load 的 try 内）
      try {
        MusicUserLibraryService.to.recordPlayed(track);
      } catch (_) {}
      // 书源音频连播进度：详情页只记了起播章，连播/切章
      // 后书架「听到第几章」与阅读记录排序要跟上实际
      // 播放章（审计小修），失败不连累起播
      try {
        _recordLegadoProgress(track);
      } catch (_) {}
      // 歌词默认加载（xu 2026-12-15）：不管洛雪轨/本地轨/历史轨，
      // 起播即后台补词——音源 lyric → 平台 id 歌词 → 歌名歌手
      // 搜平台兜底；缓存命中直接回填
      if (track.lrc.isEmpty) {
        unawaited(_backfillLyric(track));
      }
      if (_pauseIntent) {
        playState.value = MusicPlayState.paused;
        _publishProgress(force: true);
        return;
      }
      // track 是可空 var 且被闭包捕获，非空提升在闭包内失效；
      // 先落 final 别名再捕获（顺带快照本轮轨道）
      final playTrack = track;
      unawaited(() async {
        try {
          await _ensureCore.play();
        } catch (e) {
          if (!stale()) _onLoadError(playTrack, '$e', seq: seq);
        }
      }());
    } on TimeoutException {
      if (stale()) return; // 旧轮超时不许停新歌的引擎
      unawaited(_ensureCore.stop()); // 超时轮的装载可能仍挂在后台，掐掉防串音
      _onLoadError(track, '起播超时', seq: seq);
    } catch (e) {
      if (stale()) return;
      debugPrint('[DSDEBUG] music load error: $e');
      _onLoadError(track, '$e', seq: seq);
    }
  }

  /// 懒解析（DetailController 同款 20s 快速失败，弱网不死等）
  /// 本地引擎源（py/qjs/dr3）改由「本地源限速」档位裁决（2026-10-17
  /// 全局生效）：无限制档下不再被 20s 偷偷截断；HTTP 源维持 20s
  Future<MusicTrack?> _resolvePending(MusicTrack track, int seq) async {
    // 洛雪占位轨：播到本轨才用音源解析直链（搜歌整列入队，
    // 顺序/循环/随机都作用在整列上）；失败返回 null 走置灰跳过
    final lx = track.lxInfo;
    if (lx != null) return _resolveLxPending(track, lx, seq);
    // 书源音频占位轨：播到本轨才按章地址抓正文提取直链
    if (track.siteKey == 'legado') {
      return _resolveLegadoPending(track, seq);
    }
    try {
      final site = T4Site(
        key: track.siteKey ?? '',
        name: track.siteName ?? '',
        api: track.siteApi ?? '',
        ext: track.siteExt ?? '',
        // sourceType 必须带回：引擎类源（py/qjs/drpy3/cms）靠它分发解析通道，
        // 丢了走 HTTP 直连必败 → 兜底「原串当直链」判非音频 → 整队跳歌
        sourceType: track.sourceType ?? 't4',
      );
      final client = T4Client(site);
      final resolver = PlayResolver(client);
      var playUrl = track.resolveUrl ?? track.url;
      var flag = track.lineName ?? '';
      // mergeList 合并条目前置换真（DetailController._resolveMergePlayUrl 同构：
      // episode.url 暂存条目 vodId，detail 取首个非空线路第一集）
      final mergeId = track.mergeVodId;
      if (mergeId != null && mergeId.isNotEmpty) {
        final d = await LocalSourceLimits.runForSite(
          site,
          client.detail(mergeId),
          'detail',
          httpFallback: const Duration(seconds: 20),
        );
        if (seq != _startSeq) return null;
        final target = d == null ? null : mergedPlayTarget(d);
        if (target == null || target.url.isEmpty) return null;
        playUrl = target.url;
        flag = target.flag;
      }
      final result = await LocalSourceLimits.runForSite(
        site,
        resolver.resolve(playUrl: playUrl, flag: flag),
        'play',
        httpFallback: const Duration(seconds: 20),
      );
      if (seq != _startSeq) return null;
      if (result.type != PlayType.direct) return null;
      var url = result.url;
      var headers = result.headers;
      var ext = musicAudioExtOf(url);
      if (ext == null && result.qualities.isNotEmpty) {
        // 多画质：逐个找首个音频后缀命中项
        for (final q in result.qualities) {
          final e = musicAudioExtOf(q.url);
          if (e != null) {
            url = q.url;
            ext = e;
            break;
          }
        }
      }
      // music:// 显式音频声明（resolver 已剥前缀）：无后缀也放行
      if (ext == null && !result.musicHint) return null;
      return track.resolved(
          url: url,
          headers: headers,
          audioExt: ext ?? '',
          lrc: result.lrc,
          pic: result.pic);
    } on TimeoutException {
      return null;
    } catch (e) {
      debugPrint('[DSDEBUG] music resolve error: $e');
      return null;
    }
  }

  /// 书源音频实际播放章回写书架进度（连播/手动切章都走
  /// 起播汇聚点）：按 resolveUrl 里的 sourceUrl/bookUrl
  /// 找到书架条目，推进 lastReadChapter/lastReadAt，
  /// 续听与阅读记录排序才跟得上连播。
  void _recordLegadoProgress(MusicTrack track) {
    if (track.siteKey != 'legado') return;
    final meta = JsonUtils.parseMap(track.resolveUrl ?? '');
    if (meta == null) return;
    final sourceUrl = meta['sourceUrl']?.toString() ?? '';
    final bookUrl = meta['bookUrl']?.toString() ?? '';
    final index =
        (meta['index'] as num?)?.toInt() ?? track.episodeIndex;
    if (sourceUrl.isEmpty || bookUrl.isEmpty || index == null) return;
    if (index < 0) return;
    for (final item in NovelDownloadService.to.items.values) {
      if (item.kind != ShelfKind.legado) continue;
      if (item.site['sourceUrl']?.toString() != sourceUrl) continue;
      final packId = meta['sourcePackId']?.toString() ?? '';
      if (packId.isNotEmpty &&
          item.site['sourcePackId']?.toString() != packId) {
        continue;
      }
      if ((item.site['bookUrl']?.toString() ?? item.vodId) != bookUrl) {
        continue;
      }
      NovelDownloadService.to.updateReadProgress(item.key, index, 0);
      return;
    }
  }

  /// 书源音频占位轨懒解析：resolveUrl 是入队时存的 JSON
  /// （sourceUrl/bookUrl/tocUrl/chapterUrl/title/index），
  /// 按 sourceUrl 找源、抓该章正文、提取音频直链回填。
  /// 找不到源/取不到直链返回 null，走置灰跳过逻辑。
  Future<MusicTrack?> _resolveLegadoPending(
      MusicTrack track, int seq) async {
    try {
      final meta = JsonUtils.parseMap(track.resolveUrl ?? '');
      if (meta == null) return null;
      final sourceUrl = meta['sourceUrl']?.toString() ?? '';
      final chapterUrl = meta['chapterUrl']?.toString() ?? '';
      if (sourceUrl.isEmpty || chapterUrl.isEmpty) return null;
      await LegadoSourceService.to.ensureLoaded();
      final source = LegadoSourceService.to.byUrl(
        sourceUrl,
        packId: meta['sourcePackId']?.toString() ?? '',
      );
      if (source == null) return null;
      final book = LegadoBook(
        source: source,
        name: track.vodName ?? '',
        coverUrl: track.cover ?? '',
        bookUrl: meta['bookUrl']?.toString() ?? '',
        tocUrl: meta['tocUrl']?.toString() ?? '',
      );
      final chapter = LegadoChapter(
        title: meta['title']?.toString() ?? track.title,
        url: chapterUrl,
      );
      final index = (meta['index'] as num?)?.toInt() ??
          track.episodeIndex ??
          0;
      // 后台连播解析是批量动作：抑制可见浏览器，
      // 切歌后取消判定不再弹页（审计项：音频后台弹浏览器）
      final content = await LegadoBookService.fetchContent(
        source,
        book,
        chapter,
        index,
        interactive: false,
        isCancelled: () => seq != _startSeq,
      );
      if (seq != _startSeq) return null;
      // 裸地址带 ,{...} 选项时先拆选项，选项头别被
      // extractMediaUrl 的清洗丢掉
      final (bareUrl, bareOption) =
          LegadoHttp.splitOption(content.trim());
      final media = bareOption.isNotEmpty
          ? extractMediaUrl(bareUrl, type: 1)
          : extractMediaUrl(content, type: 1);
      if (media == null || media.isEmpty) return null;
      final url = LegadoRule.resolveUrl(chapterUrl, media);
      // 媒体请求带源头：源 header/登录头/cookie + 章页
      // Referer（与文件下载同一口径），只带 Referer 时
      // 防盗链/登录态音频站直接 403（审计小修）
      final headers = await LegadoBookService.downloadHeaders(
        source,
        url,
        referer: chapterUrl,
      );
      final optHeaders = bareOption['headers'];
      if (optHeaders is Map) {
        optHeaders.forEach((k, v) => headers[k.toString()] = v.toString());
      }
      if (seq != _startSeq) return null;
      return track.resolved(
        url: url,
        headers: headers,
        audioExt: musicAudioExtOf(url) ?? '',
      );
    } catch (e) {
      debugPrint('[DSDEBUG] legado music resolve error: $e');
      return null;
    }
  }

  /// 洛雪占位轨懒解析：音质按曲降级（所选档该曲不支持取最高可用），
  /// 歌词随产物回填、缺失时后台补（与搜歌页点播同口径）
  Future<MusicTrack?> _resolveLxPending(
      MusicTrack track, LxMusicInfo info, int seq) async {
    try {
      final quality = lxPickQuality(info.qualitys, track.lxQuality);
      final resolved = await LxSourceService.to.resolveMusicUrl(
          info, quality,
          cancelSignal: _resolveCancel?.future);
      if (seq != _startSeq) return null;
      final out = track.resolved(
        url: resolved.url,
        headers: resolved.headers,
        audioExt: musicAudioExtOf(resolved.url) ?? '',
        lrc: resolved.lyric ?? '',
        pic: resolved.pic ?? '',
      );
      if (out.lrc.isEmpty) {
        unawaited(_backfillLyric(out));
      }
      return out;
    } catch (e) {
      debugPrint('[DSDEBUG] lx resolve error: $e');
      if (seq == _startSeq) {
        SmartDialog.showToast('「${track.title}」解析失败：$e');
      }
      return null;
    }
  }

  /// 歌词后台补齐（默认加载）：缓存 → 音源 lyric → 平台 id
  /// 歌词 → 歌名+歌手搜酷我/QQ/网易云兜底。拿到后回填队列
  /// 同曲（按 id 或歌名歌手匹配，解析后 id 会变）。
  /// 歌词缓存键：洛雪轨按平台+歌曲 id、其余按轨道 id——
  /// 旧键「歌名|歌手」会把同名不同版（Live/翻唱）的词串歌
  String _lyricKeyOf(MusicTrack track) =>
      track.lxInfo?.dedupeKey ?? track.id;

  Future<void> _backfillLyric(MusicTrack track) async {
    final cacheKey = _lyricKeyOf(track);
    final cached = _lyricCache[cacheKey];
    if (cached != null && cached.isNotEmpty) {
      _applyLyric(track, cached);
      return;
    }
    if (!_lyricFetching.add(cacheKey)) return;
    _syncLyricLoading();
    String lyricText = '';
    try {
      // 并行竞速（xu 2026-12-15「歌词一直加载不出来」定罪）：
      // 旧实现音源逐个串行试（每个最长 40s）再串行平台兜底，
      // 导入多个音源时加载态能挂几分钟。现音源/平台 id/歌名
      // 搜索三路并行，先拿到词的赢，整体 8s 封顶必出结果
      // （歌词或暂无歌词），加载态不挂死
      final info = track.lxInfo;
      // 赢家出线/8s 封顶即取消音源歌词竞速，隔离 worker
      // 被中断销毁，不留废弃任务堵后续解析
      final lyricCancel = Completer<void>();
      final lyric = await _firstLyric([
        if (info != null)
          LxSourceService.to
              .fetchLyric(info, cancelSignal: lyricCancel.future),
        if (info != null) LxChartService.fetchPlatformLyric(info),
        LxChartService.fetchLyricByTitleArtist(track.title, track.artist),
      ]).timeout(const Duration(seconds: 8), onTimeout: () => null);
      if (!lyricCancel.isCompleted) lyricCancel.complete();
      lyricText = lyric?.lyric ?? '';
    } catch (_) {
    } finally {
      _lyricFetching.remove(cacheKey);
      _syncLyricLoading();
    }
    if (lyricText.trim().isEmpty) return;
    _lyricCache[cacheKey] = lyricText;
    _applyLyric(track, lyricText);
  }

  /// 加载态只跟当前轨走：旧歌歌词在途不许让新歌显示「加载中」
  void _syncLyricLoading() {
    final cur = current;
    lyricLoading.value =
        cur != null && _lyricFetching.contains(_lyricKeyOf(cur));
  }

  /// 多路歌词竞速：先返回非空歌词的赢；全空/全失败返回 null
  Future<LxLyric?> _firstLyric(List<Future<LxLyric?>> futures) {
    final completer = Completer<LxLyric?>();
    var remaining = futures.length;
    if (remaining == 0) return Future.value(null);
    for (final f in futures) {
      unawaited(f.then((lyric) {
        if (lyric != null && !lyric.isEmpty) {
          if (!completer.isCompleted) completer.complete(lyric);
        } else if (--remaining == 0 && !completer.isCompleted) {
          completer.complete(null);
        }
      }, onError: (Object _) {
        if (--remaining == 0 && !completer.isCompleted) {
          completer.complete(null);
        }
      }));
    }
    return completer.future;
  }

  void _applyLyric(MusicTrack track, String lyricText) {
    // 只按身份匹配（洛雪 dedupeKey / 轨道 id）：旧实现歌名+
    // 歌手兜底会把词填到队列里同名另一首上（歌词串歌）
    var i = _q.tracks.indexWhere((t) =>
        (track.lxInfo != null &&
            t.lxInfo?.dedupeKey == track.lxInfo!.dedupeKey) ||
        t.id == track.id);
    if (i < 0) return;
    final cur = _q.tracks[i];
    if (cur.lrc.isNotEmpty) return;
    final filled = cur.copyWithLrc(lyricText);
    _q.tracks[i] = filled;
    if (i < queue.length) {
      queue[i] = filled;
      _saveQueueSnapshot();
    }
    queue.refresh();
  }

  /// 从 [from] 起找下一个活跃轨并起播（全 dead/不存在 → 停止）。
  /// 顺序播放不回绕：from 越过队尾或绕回队首一律视为播完停止，
  /// 否则顺序模式末尾坏轨会跳回第一首变相列表循环
  Future<void> _skipDeadFrom(int from) async {
    if (queue.isEmpty) return;
    if (!shuffle.value &&
        mode.value == PlayRepeatMode.sequence &&
        from >= queue.length) {
      await _setStopped();
      return;
    }
    final target = _q.nextAliveFrom(from % queue.length);
    if (!shuffle.value &&
        mode.value == PlayRepeatMode.sequence &&
        target != null &&
        target < from) {
      await _setStopped();
      return;
    }
    if (target == null) {
      await _setStopped();
      return;
    }
    await _playAt(target, explicit: false);
  }

  void _onLoadError(MusicTrack track, String message, {int? seq}) {
    // 旧轮次失败不许计熔断/停新歌（审计：旧失败停新歌）
    if (seq != null && seq != _startSeq) return;
    // 失效检测（设计 §六-5）：置灰标记不自动删除；自动推进防卡死，
    // 连续失败最多 3 次后停止（todo8#3：防全坏队列无限跳歌死循环）。
    // 归因定位：按出错轨道对象/id 找位置——连锁跳转推进很快，用 _q.index
    // 会把置灰打到切链后的别的轨上（一次失败连环误杀好轨，2026-10-08）
    final i = _q.indexOfTrack(track);
    _errorStreak++;
    SmartDialog.showToast('「${track.title}」播放失败：$message');
    if (i >= 0) {
      final marked = _q.tracks[i].asBroken;
      _q.tracks[i] = marked;
      if (i < queue.length) {
      queue[i] = marked;
      _saveQueueSnapshot();
    }
    }
    if (MusicFavoriteService.to.isFavTrack(track)) {
      unawaited(MusicFavoriteService.to.markBrokenTrack(track));
    }
    if (_errorStreak >= 3 || _errorStreak >= queue.length) {
      unawaited(_setStopped('连续 $_errorStreak 首播放失败，已停止播放'));
      return;
    }
    if (mode.value == PlayRepeatMode.stop) {
      unawaited(_setStopped());
      return;
    }
    if (i < 0) return; // 出错轨已不在队（整队被替换）：无推进基准，不再推进
    unawaited(_skipDeadFrom(i + 1));
  }

  // ============ 引擎事件 ============

  void _onCoreEvent(MusicCoreEvent e) {
    // 解析期引擎事件一律丢弃：旧引擎已被 stop，其迟到的
    // paused/playing/position 只会把新歌界面打回旧态/复活
    if (resolving.value) return;
    // 装载期（load 未返回）事件同样不可信：setAudioSource
    // 期间的 paused/position 是旧轨残留
    if (!_engineReady) return;
    // 引擎装载轨与当前轨不一致 = 旧轨迟到事件，不归因新轨
    if (_engineTrackId.isNotEmpty && _engineTrackId != current?.id) {
      return;
    }
    switch (e) {
      case MusicCorePlaying():
        if (_pauseIntent) return;
        playState.value = MusicPlayState.playing;
        _publishProgress(force: true);
      case MusicCorePaused():
        if (playState.value == MusicPlayState.playing ||
            playState.value == MusicPlayState.buffering) {
          playState.value = MusicPlayState.paused;
        }
        _publishProgress(force: true);
      case MusicCoreBuffering():
        if (!_pauseIntent &&
            (playState.value == MusicPlayState.playing ||
                playState.value == MusicPlayState.paused)) {
          playState.value = MusicPlayState.buffering;
        }
      case MusicCoreCompleted():
        // 暂停/已停时迟到的 completed 不许推进队列
        if (_pauseIntent ||
            playState.value == MusicPlayState.paused ||
            playState.value == MusicPlayState.stopped ||
            playState.value == MusicPlayState.idle) {
          return;
        }
        unawaited(_onCompleted());
      case MusicCoreError(:final message):
        // 起播期（load 未成功返回）丢弃：错误此时无轨道归因，且同一次失败
        // 已由 load 异常路径处置，消费事件必串轨误杀（见 _engineReady 注释）
        if (!_engineReady) return;
        final track = current;
        if (track != null && track.pending == null) {
          _engineReady = false;
          _onLoadError(track, message, seq: _startSeq);
        }
      case MusicCoreDuration(:final ms):
        if (ms > 0) durationMs.value = ms;
        _publishTrack(current);
      case MusicCorePosition(:final ms):
        positionMs.value = ms;
        _publishProgress();
    }
  }

  /// 单曲播完 → 循环模式状态机（设计 §三：四档复用 + 随机）
  Future<void> _onCompleted() async {
    // 定时关闭「播完当前歌曲」：不进下一首（单曲循环亦停）
    if (sleepAfterCurrent.value) {
      sleepAfterCurrent.value = false;
      await _setStopped('定时关闭：已播完当前歌曲');
      return;
    }
    final next = _q.nextAfterComplete();
    if (next == null) {
      await _setStopped();
      return;
    }
    if (next == _q.index) {
      // 单曲循环：seek 回零重播
      positionMs.value = 0;
      await _ensureCore.seek(Duration.zero);
      // just_audio play() 的 Future 播完/暂停才返回，await
      // 它会把完成状态机挂一整首歌（resume 同坑）
      unawaited(_ensureCore.play().catchError((Object _) {}));
      return;
    }
    final target = _q.nextAliveFrom(next);
    // 顺序播放：后续全是 dead 轨时 nextAliveFrom 会绕回队首，必须停
    if (target == null ||
        (!shuffle.value &&
            mode.value == PlayRepeatMode.sequence &&
            target < next)) {
      await _setStopped();
      return;
    }
    await _playAt(target, explicit: false);
  }

  Future<void> _setStopped([String reason = '播放完毕']) async {
    resolving.value = false;
    _engineReady = false;
    _engineTrackId = '';
    // 熔断/播完停必须真停引擎：失败轨可能还在出声
    try {
      await _core?.stop();
    } catch (_) {}
    playState.value = MusicPlayState.stopped;
    // 清残留进度：停止后「恢复播放」按 positionMs 续传，带着上一首的末尾
    // 位置起播新轨会 seek 超尾立即再触发 completed 连播——清零从头播
    positionMs.value = 0;
    _publishProgress(force: true);
    // 播完/熔断停止清快照：退出再进播放条不复活（发布后清，
    // 防 _publishProgress 把进度快照又存回去）
    _clearPlaybackSnapshot();
    SmartDialog.showToast(reason);
  }

  // ============ 对外控制（UI/系统会话/自动化共用）============

  Future<void> playPause() async {
    // 恢复态（引擎未建、队列在、暂停显示）：点播放直接装载续播。
    // 旧逻辑落进下方装载期意图分支，只翻暂停意图变缓冲、永远不起播
    // （底部条/播放页/小圆钮/灵动岛四入口同走此处，一并接通）
    if (_core == null &&
        queue.isNotEmpty &&
        playState.value == MusicPlayState.paused) {
      await resumeFromSystem();
      return;
    }
    if (resolving.value ||
        (!_engineReady &&
            queue.isNotEmpty &&
            playState.value != MusicPlayState.stopped &&
            playState.value != MusicPlayState.idle)) {
      // 解析/装载期点按只翻暂停意图，装载完成按意图决定
      // 出不出声。旧实现装载期（resolving 已 false、buffering）
      // 落到 resume 分支清掉暂停意图，主钮按不暂停（审计中等项）
      _pauseIntent = !_pauseIntent;
      if (_pauseIntent) cancelPlayIntent();
      playState.value =
          _pauseIntent ? MusicPlayState.paused : MusicPlayState.buffering;
      _publishProgress(force: true);
      return;
    }
    switch (playState.value) {
      case MusicPlayState.playing || MusicPlayState.buffering:
        // buffering 且引擎已装载 = 播放中重缓冲，主钮应暂停
        // 而非 resume（装载期 buffering 已在上方意图分支处理）
        await pause();
      case MusicPlayState.idle || MusicPlayState.stopped:
        if (queue.isNotEmpty) {
          _pauseIntent = false;
          await _startCurrent(
              resumePos: Duration(milliseconds: positionMs.value));
        }
      default:
        await resumeFromSystem();
    }
  }

  /// 从暂停/缓冲恢复（通知栏 play 键同源）。已停止（顺序播完/
  /// 定时关闭）时引擎停在 completed 态，裸 play 不起播——必须
  /// 走 _startCurrent 重新装载当前轨（锁屏点播放无反应的根因）
  Future<void> resumeFromSystem() async {
    if (queue.isEmpty) return;
    cancelPlayIntent();
    _pauseIntent = false;
    // 定时停播清过快照后自己点播放接着听同一首：裸 play 不走
    // _startCurrent，抑制标记不解除的话进度永不落盘、退出再进
    // 播放条没了。真起播即解除并把队列/进度存回去。
    if (_snapshotSuppressed) {
      _snapshotSuppressed = false;
      _saveQueueSnapshot();
      _saveProgressSnapshot();
    }
    if (_core == null) {
      // 退出重进恢复态：引擎还没建，点播放从快照位置装载续播
      await _startCurrent(
          resumePos: Duration(milliseconds: positionMs.value));
      return;
    }
    if (resolving.value || !_engineReady) {
      // 解析/装载期只清暂停意图，装载完成自会起播；
      // 此刻裸 play 会把旧轨顶出声
      if (playState.value != MusicPlayState.stopped &&
          playState.value != MusicPlayState.idle &&
        Pref.musicPlaybackQueue != null) {
        playState.value = MusicPlayState.buffering;
        _publishProgress(force: true);
        return;
      }
    }
    if (playState.value == MusicPlayState.stopped ||
        playState.value == MusicPlayState.idle) {
      await _startCurrent(
          resumePos: Duration(milliseconds: positionMs.value));
      return;
    }
    _restoreVolumeIfFaded();
    // just_audio play() 的 Future 要播完/暂停才返回：await
    // 后再置 playing，会在用户随后暂停时把状态翻回 playing
    // （审计中等项）。不等它，乐观置 buffering，引擎
    // playing 事件到了再翻 playing；期间暂停意图优先。
    playState.value = MusicPlayState.buffering;
    _publishProgress(force: true);
    unawaited(_ensureCore.play().catchError((Object e) {
      if (!_pauseIntent) {
        playState.value = MusicPlayState.paused;
        _publishProgress(force: true);
      }
    }));
  }

  /// 定时关闭淡出后音量被压低，任何恢复播放先恢复满音量
  void _restoreVolumeIfFaded() {
    if (!_sleepFading) return;
    _sleepFading = false;
    unawaited(_ensureCore.setVolume(1));
  }

  Future<void> pause() async {
    cancelPlayIntent();
    _pauseIntent = true;
    playState.value = MusicPlayState.paused;
    _publishProgress(force: true);
    // 解析/装载期引擎里是旧轨或未装载轨，pause 引擎无意义
    // 且会误停随后装载的新轨——意图已记，装载完成不 play
    if (!resolving.value && _engineReady) {
      try {
        await _core?.pause();
      } catch (_) {}
    }
  }

  /// 视频互斥（设计 §三 + 融合篇 §三）：切到影视/视频起播让渡
  /// 音频焦点，返回不自动恢复播放。[hideWidget] 为真同时藏
  /// 挂件（视频真在播）；切分区只暂停不藏，贴边钮仍可恢复/关闭。
  /// 调用方：music_overlay_host 分区切换（此前全仓零调用，
  /// 切影视音乐照响——审计严重项）。
  Future<void> pauseForVideo({bool hideWidget = true}) async {
    if (hideWidget) videoForeground.value = true;
    if (isPlaying ||
        playState.value == MusicPlayState.buffering ||
        resolving.value) {
      await pause();
    } else {
      cancelPlayIntent();
      _pauseIntent = true;
    }
  }

  Future<void> playNext({bool fromSystem = false}) async {
    cancelPlayIntent();
    if (queue.isEmpty) return;
    final next = _q.nextManual();
    if (next == null) return;
    await _playAt(next);
  }

  Future<void> playPrev({bool fromSystem = false}) async {
    cancelPlayIntent();
    if (queue.isEmpty) return;
    final prev = _q.prevManual();
    if (prev == null) return;
    await _playAt(prev);
  }

  /// 播放列表点选跳播
  Future<void> playTrackAt(int i) {
    cancelPlayIntent();
    return _playAt(i);
  }

  /// 下一首（播放页底部 pill 展示）：按当前方式的播完推进口径，
  /// 顺序到队尾回绕展示队首（手动下一首同口径）
  MusicTrack? get nextTrack {
    if (queue.length < 2) return null;
    final next = _q.nextAfterComplete() ?? _q.nextManual();
    if (next == null || next == _q.index) return null;
    return queue[next.clamp(0, queue.length - 1)];
  }

  /// 播放列表移除一首（行尾 ×）：移除非当前轨只更新队列；
  /// 移除当前轨自动播顶上来的下一首，队列空则停播清队列
  Future<void> removeTrackAt(int i) async {
    if (i < 0 || i >= queue.length) return;
    final wasCurrent = _q.removeAt(i);
    queue.assignAll(_q.tracks);
    index.value = queue.isEmpty ? -1 : _q.index;
    _saveQueueSnapshot();
    _saveProgressSnapshot();
    if (queue.isEmpty) {
      await stopAndClear();
      return;
    }
    if (wasCurrent) {
      await _playAt(_q.index, explicit: false);
    } else {
      // 移除非当前轨也要重发锁屏队列：旧队列下标已错位，
      // 锁屏点选会播到错的歌（审计中等项）
      _publishTrack(current);
    }
  }

  Future<void> seek(Duration pos) async {
    // 解析/已停/无队列时 seek 只会把旧引擎位置打乱或让已停
    // 轨复活（审计小项）；时长已知时夹到尾前 1 秒，防 seek
    // 到尾立刻 completed 跳歌
    if (_core == null && queue.isNotEmpty) {
      // 恢复态拖进度：先记位置，点播放从这里续
      var ms = pos.inMilliseconds;
      if (ms < 0) ms = 0;
      final dur = durationMs.value;
      if (dur > 0 && ms > dur) ms = dur;
      positionMs.value = ms;
      _saveProgressSnapshot();
      return;
    }
    if (queue.isEmpty ||
        resolving.value ||
        !_engineReady ||
        playState.value == MusicPlayState.stopped ||
        playState.value == MusicPlayState.idle) {
      return;
    }
    var ms = pos.inMilliseconds;
    if (ms < 0) ms = 0;
    final dur = durationMs.value;
    if (dur > 1000 && ms > dur - 1000) ms = dur - 1000;
    if (dur > 0 && ms > dur) ms = dur;
    positionMs.value = ms;
    _saveProgressSnapshot();
    await _ensureCore.seek(Duration(milliseconds: ms));
    _publishProgress(force: true);
  }

  // ============ 定时关闭 ============

  /// 设置定时关闭：[minutes] 非空 = 到点淡出暂停；
  /// [afterCurrent] = 播完当前歌曲停；两者皆空/false = 关闭。
  void setSleepTimer({int? minutes, bool afterCurrent = false}) {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepEndsAt = null;
    sleepRemainingSec.value = 0;
    sleepAfterCurrent.value = afterCurrent;
    if (minutes != null && minutes > 0) {
      _sleepEndsAt = DateTime.now().add(Duration(minutes: minutes));
      sleepRemainingSec.value = minutes * 60;
      _sleepTimer =
          Timer.periodic(const Duration(seconds: 1), _onSleepTick);
      SmartDialog.showToast('定时关闭：$minutes 分钟后停止播放');
    } else if (afterCurrent) {
      SmartDialog.showToast('定时关闭：播完当前歌曲后停止');
    } else {
      SmartDialog.showToast('定时关闭已取消');
    }
  }

  void _onSleepTick(Timer timer) {
    final endsAt = _sleepEndsAt;
    if (endsAt == null) {
      timer.cancel();
      return;
    }
    final remain = endsAt.difference(DateTime.now()).inSeconds;
    if (remain > 0) {
      sleepRemainingSec.value = remain;
      return;
    }
    timer.cancel();
    _sleepTimer = null;
    _sleepEndsAt = null;
    sleepRemainingSec.value = 0;
    unawaited(_sleepStop());
  }

  /// 到点停止：3 秒淡出后暂停（睡前不惊醒），音量在下次起播恢复
  Future<void> _sleepStop() async {
    if (playState.value != MusicPlayState.playing &&
        playState.value != MusicPlayState.buffering) {
      _clearPlaybackSnapshot();
      SmartDialog.showToast('定时关闭：已停止播放');
      return;
    }
    _sleepFading = true;
    final core = _ensureCore;
    for (var step = 9; step >= 0; step--) {
      if (!_sleepFading) return; // 淡出中用户已重新起播
      await core.setVolume(step / 10);
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    await pause();
    // 定时播完清快照：退出再进播放条不复活（pause 发布后清）
    _clearPlaybackSnapshot();
    SmartDialog.showToast('定时关闭：已停止播放');
  }

  // ============ 模式/开关 ============

  /// 播放方式一键循环切（四档环：顺序播放→列表循环→单曲循环→
  /// 随机播放，状态机见 [musicCycleMode]）
  void cycleMode({bool remind = true, Rect? anchor}) {
    final next = musicCycleMode(mode.value, shuffle.value);
    _applyMode(next.mode, next.shuffle, remind: remind, anchor: anchor);
  }

  /// 直接选定播放方式（播放页长按菜单）：[shuffle] 为真即随机播放，
  /// mode 落 sequence 保持状态对自洽；为假按 [m] 三档之一。
  /// [remind] 为假时不弹汉字提醒（「播放全部」等起播动作内部
  /// 切方式用，起播本身已有「正在播放」提示，不叠两句）。
  void selectPlayMode(
    PlayRepeatMode m, {
    bool shuffle = false,
    bool remind = true,
    Rect? anchor,
  }) {
    _applyMode(shuffle ? PlayRepeatMode.sequence : m, shuffle,
        remind: remind, anchor: anchor);
  }

  void selectMode(PlayRepeatMode m, {bool remind = true, Rect? anchor}) =>
      selectPlayMode(m, remind: remind, anchor: anchor);

  void setShuffle(bool v, {bool remind = true, Rect? anchor}) {
    _applyMode(v ? PlayRepeatMode.sequence : mode.value, v,
        remind: remind, anchor: anchor);
  }

  /// 播放方式唯一写入口：Rx/队列/持久化三处同步 + 汉字提醒。
  /// 旧实现 cycleMode 借 setShuffle 顺带 toast，切换时连弹两次且
  /// 第一弹还是旧模式名；且「播放全部」只对队列传 shuffle:false、
  /// 不清全局随机位，chip 永远显示随机播放（2026-12-14 xu 实锤
  /// 「只能随机播放」）——全局位与队列从此只经本入口变更。
  /// 提醒走宿主层居中浮层（modeToastSeq），同状态重复点也提醒
  /// （xu 2026-12-15：切换时要看到目前是什么模式）；队列
  /// setShuffle 同状态自带短路，重复设置不重洗。
  void _applyMode(PlayRepeatMode m, bool shuffleOn,
      {bool remind = true, Rect? anchor}) {
    mode.value = m;
    shuffle.value = shuffleOn;
    _q.mode = m;
    _q.setShuffle(shuffleOn);
    Pref.musicRepeatMode = m.index;
    Pref.musicShuffle = shuffleOn;
    _saveQueueSnapshot(); // 随机序变更同步快照，恢复不重洗
    _saveProgressSnapshot(); // 队列/进度成对落盘，窗口口径不串位
    if (remind) {
      // 只显示四字方式名（xu 2026-12-15：去掉「播放方式：」）
      modeToastText.value = modeTitle;
      modeToastAnchor.value = anchor;
      modeToastSeq.value++;
    }
  }

  void setWidgetForm(MusicWidgetForm f) {
    widgetForm.value = f;
    Pref.musicWidgetForm = f.index;
    widgetHidden.value = false; // 换形态视为重新呈现
  }

  /// 三形态循环切（设置页/DebugAutomation 共用）
  void cycleWidgetForm() {
    final next = nextWidgetForm(widgetForm.value);
    setWidgetForm(next);
    SmartDialog.showToast('前台挂件：${musicWidgetFormTitle(next)}');
  }

  /// 挂件前台隐藏（熔断区/长按菜单）：只藏 UI 不停播（设计 §三），恢复走
  /// [restoreWidget]（底部恢复 pill / 设置页）
  void hideWidget() {
    widgetHidden.value = true;
    SmartDialog.showToast('挂件已隐藏，播放继续 · 通知栏仍可控制');
  }

  void restoreWidget() => widgetHidden.value = false;

  /// 视频播放终止/详情页退出：挂件回前台（融合篇 §三，DetailController 调用）
  void videoStopped() => videoForeground.value = false;

  // ============ 收藏 ============

  /// 收藏/取消当前曲（返回 true=已收藏点亮）。置灰轨不可收（判定链 §六）
  Future<bool> toggleFav() async {
    final t = current;
    if (t == null || !canFavorite) {
      SmartDialog.showToast('仅音频直链可收藏到我的音乐');
      return false;
    }
    final fav = await MusicFavoriteService.to.toggle(t);
    SmartDialog.showToast(fav ? '已收藏到我的音乐' : '已取消收藏');
    return fav;
  }

  // ============ 退出 ============

  /// 清队列退出（通知栏关闭键/播放列表面板清空/app 退出）：**全量销毁**——
  /// 释放内核 + 停 audio_service 前台服务撤通知 + 收悬浮岛。前台服务会把
  /// 进程拉住不退（实测连按返回退出 app 后音乐仍在播、通知残留），各组件
  /// 必须随主体显式销毁；下次起播 _ensureCore 重建引擎，无副作用
  Future<void> stopAndClear({bool keepSnapshot = false}) async {
    // 退出应用（AppShutdown）保留快照重进恢复；手动关闭/清空才清。
    // 已播完/定时停/灵动岛关闭退出不清算保留，重进不复活
    if (keepSnapshot &&
        !_islandExiting &&
        playState.value != MusicPlayState.stopped &&
        playState.value != MusicPlayState.idle) {
      _saveQueueSnapshot();
      _saveProgressSnapshot();
    } else if (keepSnapshot &&
        !_islandExiting &&
        queue.isEmpty &&
        !_snapshotSuppressed &&
        Pref.musicPlaybackQueue != null) {
      // 上一次退出清算已清队列、快照留着，这次退出队列仍空：
      // 保留已有快照，不许二次退出把恢复机会清掉
    } else {
      _clearPlaybackSnapshot();
    }
    cancelPlayIntent();
    final rc = _resolveCancel;
    if (rc != null && !rc.isCompleted) rc.complete();
    _startSeq++; // 在途解析/装载过期
    resolving.value = false;
    lyricLoading.value = false;
    _lyricFetching.clear();
    _pauseIntent = false;
    _engineReady = false;
    _engineTrackId = '';
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepEndsAt = null;
    sleepRemainingSec.value = 0;
    sleepAfterCurrent.value = false;
    final core = _core;
    _core = null;
    await core?.stop(); // 先停出声（退出竞态下 dispose 异步完成，原生侧兜底）
    unawaited(core?.dispose());
    _q = MusicQueue(mode: mode.value, shuffle: shuffle.value);
    queue.clear();
    index.value = -1;
    playState.value = MusicPlayState.idle;
    positionMs.value = 0;
    durationMs.value = 0;
    _artPath.value = '';
    _handler?.publishStopped();
    IslandOverlay.hide(); // 悬浮岛一并收（勿留死岛）
    await _handler?.stopService(); // 停前台服务撤通知（放最后：先息 UI 再拆台）
  }

  // ============ 后台灵动岛（悬浮窗，docs/music/MUSIC-BALL-FUSION-DESIGN.md §七）============

  /// 生命周期切换（main.dart AppLifecycleListener 调用）：
  /// [backgrounded]=true 退后台 → 开关开 + 岛形胶囊 + 队列活跃则呈现悬浮岛；
  /// false 回前台 → 收岛（前台由自绘 IslandCapsule 接管，同位同形）。
  /// 曲目/播放态变化走 [updateIslandOverlay]。
  bool _islandBackgrounded = false;

  /// 点大卡片进播放页待办（动作在后台先到、回前台再推页，见 onAction open）
  bool _islandOpenPlayerPending = false;

  /// 暂停自动关闭（xu 2026-12-17 定）：音乐暂停超过一分钟灵动岛自动关闭，
  /// 恢复播放重新出。[_islandPausedSince] 记暂停起点（前台暂停也计），
  /// [_islandPauseTimer] 只在后台挂（到点收岛）；进度推送每秒进来不重置计时。
  DateTime? _islandPausedSince;
  Timer? _islandPauseTimer;
  bool _islandPausedHidden = false;

  /// 大卡片右上角 ✕ 退出防重入（连点不重复清算）
  bool _islandExiting = false;

  /// 大卡片右上角 ✕（xu 2026-12-17 纠正）：退出应用——先收岛，
  /// AppShutdown 清算链第一步 stopAndClear 停音乐清队列收岛，
  /// 随后网关/服务/插件全停、快照落盘，再 pop 退出；
  /// pop 只是退后台进程不死，武装回前台复活（同双击返回退出）。
  /// 与暂停一分钟自动关闭区别：那个只收岛、音乐与应用都不动。
  Future<void> _exitFromIsland() async {
    if (_islandExiting) return;
    _islandExiting = true;
    _islandOpenPlayerPending = false;
    try {
      _islandPauseTimer?.cancel();
      _islandPauseTimer = null;
      IslandOverlay.hide();
      _clearPlaybackSnapshot(); // 关闭退出按关闭音乐处理，重进不恢复
      await AppShutdown.run();
      await SystemNavigator.pop();
      AppShutdown.armReviveOnResume();
    } finally {
      _islandExiting = false;
    }
  }

  bool get _islandActive =>
      isPlaying || playState.value == MusicPlayState.buffering;

  void syncIslandOverlay(bool backgrounded) {
    if (!Platform.isAndroid) return;
    _islandBackgrounded = backgrounded;
    if (!backgrounded) {
      _islandPauseTimer?.cancel();
      _islandPauseTimer = null;
      IslandOverlay.hide();
      if (_islandOpenPlayerPending) {
        _islandOpenPlayerPending = false;
        openPlayerPage(); // 点大卡片回前台：直达正在播放页
      }
      return;
    }
    _presentIsland();
  }

  /// 后台期间曲目切换/播放暂停跟随岛内容；前台只记暂停起点不挂岛
  void updateIslandOverlay() {
    if (!Platform.isAndroid) return;
    if (!Pref.musicIslandBg || !widgetVisible) {
      // 播完/清队列/关开关后收岛，不留 stale 内容
      _islandPauseTimer?.cancel();
      _islandPauseTimer = null;
      if (!widgetVisible) {
        _islandPausedSince = null;
        _islandPausedHidden = false;
      }
      IslandOverlay.hide();
      return;
    }
    if (!_islandBackgrounded) {
      // 前台不挂悬浮岛，但暂停起点照记：暂停久了再退后台不该再挂一分钟
      if (_islandActive) {
        _islandPausedSince = null;
        _islandPausedHidden = false;
      } else {
        _islandPausedSince ??= DateTime.now();
      }
      return;
    }
    _presentIsland();
  }

  void _presentIsland() {
    // ✕ 退出清算中：进度推送/生命周期补拍不许把岛自愈补出
    if (_islandExiting) {
      IslandOverlay.hide();
      return;
    }
    // stopped（播完/熔断）不留岛：widgetVisible 已挡
    if (!Pref.musicIslandBg || !widgetVisible) {
      IslandOverlay.hide();
      return;
    }
    if (_islandActive) {
      _islandPausedSince = null;
      _islandPausedHidden = false;
      _islandPauseTimer?.cancel();
      _islandPauseTimer = null;
    } else {
      final since = _islandPausedSince ??= DateTime.now();
      final pausedFor = DateTime.now().difference(since);
      if (_islandPausedHidden || pausedFor >= const Duration(minutes: 1)) {
        _islandPausedHidden = true;
        _islandPauseTimer?.cancel();
        _islandPauseTimer = null;
        IslandOverlay.hide();
        return;
      }
      // 到点收岛；已有计时不重置（进度每秒推送进来不能把一分钟越推越远）
      _islandPauseTimer ??= Timer(
        const Duration(minutes: 1) - pausedFor,
        () {
          _islandPauseTimer = null;
          if (_islandBackgrounded && !_islandActive) {
            _islandPausedHidden = true;
            IslandOverlay.hide();
          }
        },
      );
    }
    // 后台期间自愈呈现：退后台那一拍漏了（权限刚给/onHide 没到），
    // 曲目或播放态一变就补上，不再整段后台没岛
    IslandOverlay.show(
      title: current?.title ?? '音乐播放中',
      artist: current?.artist ?? '',
      cover: current?.cover,
      localPath: _islandLocalPath(current),
      // buffering 也算 playing 传原生：声波/歌名流动缓冲时不停，
      // 且原生占用判定阈值不因缓冲降档把自己那一路误判成别人占用
      playing: _islandActive,
      fav: isCurrentFav,
      posMs: positionMs.value,
      durMs: durationMs.value,
    );
  }

  /// 本地轨文件路径给原生岛抽元数据（内嵌封面/真歌名歌手/真时长）：
  /// file:// 必须解码回真路径（本地登记 url 是 Uri.file 编码形态，
  /// 中文/空格百分号编码，原样剥头原生打不开文件），裸路径原样；
  /// 在线轨恒 null。解码异常回落剥头形态，原生侧文件名兜底清洗。
  String? _islandLocalPath(MusicTrack? track) {
    if (track == null || !track.isLocal) return null;
    if (!track.url.startsWith('file://')) return track.url;
    try {
      return Uri.parse(track.url).toFilePath();
    } catch (_) {
      return localFilePathOf(track.url);
    }
  }

  // ============ 发布与封面 ============

  void _publishTrack(MusicTrack? track) {
    // Android 13+ 通知权限兜底（MediaNotif）：媒体通知发布咽喉点，换轨/
    // 恢复/封面就绪全经过此处；handler 未挂载（init 失败/桌面）通知本就
    // 不存在，跳过
    if (track != null && _handler != null) {
      unawaited(MediaNotif.ensureOnPublish());
    }
    _handler?.publishTrack(
      queueIndex: index.value,
      track: track,
      playing: playState.value == MusicPlayState.playing,
      buffering: playState.value == MusicPlayState.buffering,
      positionMs: positionMs.value,
      durationMs: durationMs.value,
      artPath: _artPath.value.isEmpty ? null : _artPath.value,
    );
    updateIslandOverlay();
  }

  /// 进度发布节流 1s（通知栏进度由系统按 updatePosition 外推，无需每帧推）；
  /// [force] = 播放态切换（pause/play/completed）必须立即发布——节流会把
  /// 态变更吞进窗口，通知栏按钮停在旧态（模拟器实锤：暂停后通知栏仍显 ||）
  void _publishProgress({bool force = false}) {
    final now = DateTime.now();
    if (!force &&
        now.difference(_lastProgressPublish) < const Duration(seconds: 1)) {
      return;
    }
    _lastProgressPublish = now;
    _saveProgressSnapshot();
    _handler?.publishProgress(
      playing: playState.value == MusicPlayState.playing,
      buffering: playState.value == MusicPlayState.buffering,
      stopped: playState.value == MusicPlayState.stopped ||
          playState.value == MusicPlayState.idle,
      positionMs: positionMs.value,
      durationMs: durationMs.value,
    );
    updateIslandOverlay(); // 播放态/进度跟随岛（本函数已 1s 节流，前台内部短路）
  }

  /// 海报落本地文件（设计 §八：系统通知不拉网络图）→ 回填后重发布
  Future<void> _fetchArt(MusicTrack track) async {
    final cover = track.cover;
    if (cover == null || cover.isEmpty) return;
    try {
      final file = await T4ImageCache.fetchFile(cover, const {}).timeout(
        const Duration(seconds: 15),
        onTimeout: () => null,
      );
      if (file == null || current?.id != track.id) return;
      _artPath.value = file.path;
      _publishTrack(track);
    } catch (_) {}
  }

  // ============ UI 路由 ============

  /// 进全屏播放页的无动画打开器（宿主层注入：services 不 import
  /// pages，页面构造留在宿主；未注入时回落命名路由）
  void Function()? playerPageOpener;

  /// 进全屏播放页（悬浮球/迷你条点击）
  void openPlayerPage() {
    if (Get.currentRoute == Routes.music) return;
    final opener = playerPageOpener;
    if (opener != null) {
      opener();
    } else {
      Get.toNamed(Routes.music);
    }
  }

  @override
  void onClose() {
    _startSeq++;
    _sleepTimer?.cancel();
    _coreSubs?.cancel();
    unawaited(_core?.dispose());
    super.onClose();
  }
}
