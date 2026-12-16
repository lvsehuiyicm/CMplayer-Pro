import 'dart:async' show unawaited;
import 'package:ds_player/common/widgets/instant_route.dart';
import 'dart:ui' show ImageFilter;

import 'package:ds_player/common/t4_image.dart';
import 'package:ds_player/models/common/play_repeat_mode.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/pages/common/focus/tv_slider.dart';
import 'package:ds_player/pages/music/music_library_page.dart';
import 'package:ds_player/pages/music/widgets/download_sheet.dart';
import 'package:ds_player/pages/music/widgets/lrc_view.dart';
import 'package:ds_player/pages/music/widgets/lx_song_actions.dart';
import 'package:ds_player/pages/music/widgets/play_mode_button.dart'
    show modeAnchorOf;
import 'package:ds_player/pages/music/widgets/quality_badge.dart';
import 'package:ds_player/pages/music/widgets/queue_sheet.dart';
import 'package:ds_player/pages/music/widgets/rotating_disc.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/services/music/lrc.dart';
import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/services/music/lx_source_service.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/services/music/music_download_service.dart';
import 'package:ds_player/services/music/music_favorite_service.dart';
import 'package:ds_player/services/music/music_track.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/duration_utils.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 全屏音乐播放页（xu 2026-12-14 录屏样式）：封面高斯模糊深色垫底，
/// 顶部收起钮 + 歌名/音质徽标/歌手 + ⋮；大圆封面（旋转唱片），
/// 封面下当前歌词行；图标行（喜欢/随机/循环/播放列表/定时关闭）；
/// 进度条已播/总长；快退/上一首/大圆播放暂停/下一首/快进；
/// 底部「下一首：xxx」pill。左右滑动在封面页 ↔ 歌词页间切换，
/// 歌词页滚动高亮、点行跳播。默认显示歌词设置决定初始页。
class MusicPlayerPage extends StatefulWidget {
  const MusicPlayerPage({super.key});

  @override
  State<MusicPlayerPage> createState() => _MusicPlayerPageState();
}

class _MusicPlayerPageState extends State<MusicPlayerPage> {
  /// 返回钮不参与 D-pad 焦点（外层 DsFocusable 持焦点 + autofocus）
  final _noFocus = FocusNode(canRequestFocus: false, skipTraversal: true);

  /// 封面页(0) ↔ 歌词页(1) 横滑；初始页吃「默认显示歌词」设置
  late final PageController _pages =
      PageController(initialPage: Pref.musicLyricDefaultShow ? 1 : 0);
  int _page = Pref.musicLyricDefaultShow ? 1 : 0;

  /// 进度条拖动中的预览位置（松手才真 seek，拖动中逐帧
  /// seek 会把引擎打到卡顿/串音——审计小项 seek）
  double? _dragMs;

  @override
  void initState() {
    super.initState();
    UiActions.bindScope('music_player', {
      'music.play_pause': () => MusicController.to.playPause(),
      'music.next': () => MusicController.to.playNext(),
      'music.prev': () => MusicController.to.playPrev(),
      'music.mode': () => MusicController.to.cycleMode(),
      'music.queue': () => showQueueSheet(context),
      'music.fav': MusicController.to.toggleFav,
      'music.lrc': _togglePage,
      'music.download': () => unawaited(showDownloadSheet(context)),
      'music.download.current': () => unawaited(_downloadCurrent()),
      'music.library': () => goInstant<void>(MusicLibraryPage.new),
      'music.close': Get.back,
    });
  }

  @override
  void dispose() {
    _noFocus.dispose();
    _pages.dispose();
    super.dispose();
  }

  void _togglePage() {
    final target = _page == 0 ? 1 : 0;
    unawaited(
      _pages.animateToPage(
        target,
        duration: const Duration(milliseconds: 320),
        curve: Curves.easeOutCubic,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = MusicController.to;
    return Scaffold(
      backgroundColor: const Color(0xFF1A1712),
      body: Obx(() {
        // 读 Rx 链（queue[index]）而非 current：current 的 _q 非 Rx
        // 不注册依赖，外层 Obx 零依赖触发 GetX improper use 断言
        final q = c.queue;
        final idx = c.index.value;
        final track = (idx >= 0 && idx < q.length) ? q[idx] : c.current;
        final cover = track?.cover;
        final lines = (track != null && track.lrc.isNotEmpty)
            ? parseLrc(track.lrc)
            : null;
        return Stack(
          fit: StackFit.expand,
          children: [
            if (cover != null && cover.isNotEmpty)
              RepaintBoundary(
                child: ImageFiltered(
                  imageFilter: ImageFilter.blur(sigmaX: 46, sigmaY: 46),
                  child: Transform.scale(
                    scale: 1.4,
                    child: T4Image(cover, fit: BoxFit.cover),
                  ),
                ),
              ),
            // 深色蒙层：录屏同款暗底，白字可读
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  stops: [0, 0.35, 1],
                  colors: [
                    Color(0xB31A1712),
                    Color(0x801A1712),
                    Color(0xCC1A1712),
                  ],
                ),
              ),
            ),
            SafeArea(
              child: Column(
                children: [
                  _topBar(context, c, track),
                  Expanded(
                    child: PageView(
                      controller: _pages,
                      onPageChanged: (i) => setState(() => _page = i),
                      children: [
                        _coverPage(c, track, lines),
                        _lyricPage(c, lines),
                      ],
                    ),
                  ),
                  _iconRow(context, c, track),
                  _progress(c),
                  _controls(c),
                  _nextPill(c),
                ],
              ),
            ),
          ],
        );
      }),
    );
  }

  Widget _topBar(BuildContext context, MusicController c, MusicTrack? track) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 0),
      child: Row(
        children: [
          DsFocusable(
            borderRadius: 999,
            autofocus: true,
            showBadge: false,
            onActivate: Get.back,
            child: IconButton(
              focusNode: _noFocus,
              tooltip: '收起',
              icon: const Icon(
                Icons.keyboard_arrow_down_rounded,
                color: Colors.white,
              ),
              onPressed: Get.back,
            ),
          ),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  track?.title ?? '未在播放',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 3),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    if (track != null) ...[
                      QualityBadge(track: track, onDark: true),
                      if (musicQualityLabel(track) != null)
                        const SizedBox(width: 5),
                    ],
                    Flexible(
                      child: Text(
                        track?.artist ?? '',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.white.withValues(alpha: 0.75),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          PopupMenuButton<String>(
            tooltip: '更多',
            icon: const Icon(Icons.more_vert_rounded, color: Colors.white),
            onSelected: (v) => _onMenu(context, c, track, v),
            itemBuilder: (context) => [
              if (track?.lxInfo != null)
                const PopupMenuItem(value: 'playlist', child: Text('加入歌单')),
              if (track != null && (track.canFavorite || track.lxInfo != null))
                const PopupMenuItem(value: 'download', child: Text('下载')),
              const PopupMenuItem(
                value: 'quality',
                child: Text('播放音质'),
              ),
              const PopupMenuItem(value: 'library', child: Text('我的音乐')),
              const PopupMenuItem(value: 'mode', child: Text('播放方式')),
            ],
          ),
        ],
      ),
    );
  }

  void _onMenu(
    BuildContext context,
    MusicController c,
    MusicTrack? track,
    String value,
  ) {
    switch (value) {
      case 'playlist':
        if (track?.lxInfo != null) {
          unawaited(showAddToPlaylistSheet(context, track!.lxInfo!));
        }
      case 'download':
        // 下载菜单真下载当前曲（旧实现只开下载面板，
        // 点了等于没下，审计中等项）；受理后开面板看进度
        unawaited(_downloadCurrent().then((accepted) {
          if (accepted && context.mounted) {
            unawaited(showDownloadSheet(context));
          }
        }));
      case 'quality':
        unawaited(_showQualityMenu(context));
      case 'library':
        unawaited(goInstant<void>(() => const MusicLibraryPage()));
      case 'mode':
        unawaited(_showModeMenu(context, c));
    }
  }

  /// 下载当前曲：洛雪轨按下载音质重新解析入队（占位轨
  /// 也能下），其余已解析直链直接入队。返回是否受理。
  Future<bool> _downloadCurrent() async {
    final cur = MusicController.to.current;
    if (cur == null) return false;
    try {
      final lx = cur.lxInfo;
      if (lx != null) return await downloadLxSong(lx);
      return await MusicDownloadService.to.enqueue(cur);
    } catch (e) {
      SmartDialog.showToast('$e');
      return false;
    }
  }

  /// 播放音质（洛雪轨下一首起按新音质解析，与设置页同源 Pref）
  Future<void> _showQualityMenu(BuildContext context) async {
    // 音质菜单按当前音源声明列（声明 flac24bit 就能选）
    final options = [
      for (final q in LxSourceService.to.declaredQualitys)
        (q, lxQualityLabel(q)),
    ];
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('播放音质'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (value, label) in options)
              ListTile(
                title: Text(label),
                trailing: Pref.lxMusicQuality == value
                    ? Icon(Icons.check_rounded, color: AppColors.primary)
                    : null,
                onTap: () {
                  Pref.lxMusicQuality = value;
                  Navigator.of(ctx).pop();
                },
              ),
          ],
        ),
      ),
    );
  }

  Widget _coverPage(
    MusicController c,
    MusicTrack? track,
    List<LrcLine>? lines,
  ) {
    final width = MediaQuery.sizeOf(context).width;
    final discSize = (width * 0.74).clamp(220.0, 320.0);
    return Column(
      children: [
        const Spacer(),
        Obx(() {
              final playing = c.playState.value == MusicPlayState.playing;
              final resolving = c.resolving.value;
              return Stack(
                alignment: Alignment.center,
                children: [
                  RotatingDisc(
                    coverUrl: track?.cover,
                    size: discSize,
                    spinning: playing && !resolving,
                    artRatio: 0.92,
                  ),
                  if (resolving)
                    const SizedBox(
                      width: 36,
                      height: 36,
                      child: CircularProgressIndicator(
                        strokeWidth: 2.4,
                        color: Colors.white,
                      ),
                    ),
                ],
              );
        }),
        const Spacer(),
        // 封面下当前歌词行（无歌词留空占位防跳动）
        SizedBox(
          height: 30,
          child: lines == null || lines.isEmpty
              ? null
              : Obx(() {
                  final i = lrcIndexAt(lines, c.positionMs.value);
                  final text = i >= 0 ? lines[i].text : '';
                  return Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 32),
                    child: Text(
                      text,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 15 * Pref.musicLyricFontScale,
                        color: Colors.white.withValues(alpha: 0.9),
                      ),
                    ),
                  );
                }),
        ),
        const SizedBox(height: 6),
        // 页指示：封面 / 歌词
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            for (var i = 0; i < 2; i++)
              Container(
                width: _page == i ? 16 : 6,
                height: 6,
                margin: const EdgeInsets.symmetric(horizontal: 3),
                decoration: BoxDecoration(
                  color: Colors.white
                      .withValues(alpha: _page == i ? 0.95 : 0.4),
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
          ],
        ),
        const SizedBox(height: 10),
      ],
    );
  }

  Widget _lyricPage(MusicController c, List<LrcLine>? lines) {
    if (lines == null || lines.isEmpty) {
      return Center(
        child: Text(
          // 默认加载中先报加载，全渠道失败才说暂无（xu 2026-12-15）
          c.lyricLoading.value ? '正在加载歌词…' : '暂无歌词',
          style: TextStyle(
            fontSize: 14,
            color: Colors.white.withValues(alpha: 0.6),
          ),
        ),
      );
    }
    return LrcView(
      lines: lines,
      onDark: true,
      leftAligned: true,
      onTapLine: (ms) => unawaited(c.seek(Duration(milliseconds: ms))),
    );
  }

  Widget _iconRow(BuildContext context, MusicController c, MusicTrack? track) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 4, 28, 0),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          // 喜欢
          Obx(() {
            final favs = MusicFavoriteService.to.favorites;
            final cur = c.current;
            final faved = cur != null && cur.url.isNotEmpty && favs.isNotEmpty
                ? MusicFavoriteService.to.isFavTrack(cur)
                : false;
            final canFav = c.canFavorite;
            return IconButton(
              tooltip: canFav
                  ? (faved ? '取消喜欢' : '喜欢')
                  : (cur?.isLocal ?? false)
                      ? '本地文件无需收藏'
                      : '仅音频直链可收藏',
              icon: Icon(
                faved ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                size: 24,
                color: faved
                    ? const Color(0xFFE05252)
                    : Colors.white.withValues(alpha: canFav ? 0.9 : 0.4),
              ),
              onPressed: canFav ? () => unawaited(c.toggleFav()) : null,
            );
          }),
          // 播放方式合一（xu 2026-12-14）：一个钮循环
          // 顺序播放→列表循环→单曲循环→随机播放，长按直选
          Obx(() {
            final mode = c.mode.value;
            final shuffle = c.shuffle.value;
            final active = shuffle || mode != PlayRepeatMode.sequence;
            return Builder(
              builder: (btnContext) => GestureDetector(
                onLongPress: () =>
                    unawaited(_showModeMenu(btnContext, c)),
                child: IconButton(
                  tooltip: c.modeTitle,
                icon: Icon(
                  c.modeIcon,
                  size: 23,
                  color: active
                      ? AppColors.primary
                      : Colors.white.withValues(alpha: 0.9),
                ),
                  onPressed: () =>
                      c.cycleMode(anchor: modeAnchorOf(btnContext)),
                ),
              ),
            );
          }),
          IconButton(
            tooltip: '播放列表',
            icon: Icon(
              Icons.queue_music_rounded,
              size: 24,
              color: Colors.white.withValues(alpha: 0.9),
            ),
            onPressed: () => unawaited(showQueueSheet(context)),
          ),
          // 定时关闭（开启时图标点亮，倒计时进 tooltip/菜单）
          Obx(() {
            final remain = c.sleepRemainingSec.value;
            final on = remain > 0 || c.sleepAfterCurrent.value;
            return IconButton(
              tooltip: remain > 0
                  ? '定时关闭 ${_clockText(remain)}'
                  : c.sleepAfterCurrent.value
                      ? '播完当前停'
                      : '定时关闭',
              icon: Icon(
                Icons.timer_outlined,
                size: 23,
                color: on
                    ? AppColors.primary
                    : Colors.white.withValues(alpha: 0.9),
              ),
              onPressed: () => unawaited(_showSleepMenu(context, c)),
            );
          }),
        ],
      ),
    );
  }

  String _clockText(int sec) {
    final m = sec ~/ 60;
    final s = sec % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  /// 定时关闭菜单：不开启/15/30/45/60 分钟/播完当前歌曲
  Future<void> _showSleepMenu(BuildContext context, MusicController c) async {
    final remain = c.sleepRemainingSec.value;
    final options = <(String, bool, VoidCallback)>[
      (
        '不开启',
        remain == 0 && !c.sleepAfterCurrent.value,
        () => c.setSleepTimer(),
      ),
      for (final minutes in const [15, 30, 45, 60])
        (
          '$minutes 分钟后',
          remain > (minutes - 1) * 60 && remain <= minutes * 60,
          () => c.setSleepTimer(minutes: minutes),
        ),
      (
        '播完当前歌曲',
        c.sleepAfterCurrent.value,
        () => c.setSleepTimer(afterCurrent: true),
      ),
    ];
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('定时关闭'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (label, selected, action) in options)
              ListTile(
                leading: Icon(
                  Icons.timer_outlined,
                  color: selected ? AppColors.primary : AppColors.text2,
                ),
                title: Text(label),
                trailing: selected
                    ? Icon(Icons.check_rounded, color: AppColors.primary)
                    : null,
                onTap: () {
                  Navigator.of(ctx).pop();
                  action();
                },
              ),
          ],
        ),
      ),
    );
  }

  /// 播放方式直选菜单（长按循环钮/⋮）：四种方式带图标与当前勾选
  Future<void> _showModeMenu(BuildContext context, MusicController c) async {
    final anchor = modeAnchorOf(context);
    final options = <(IconData, String, bool, VoidCallback)>[
      (
        Icons.playlist_play_rounded,
        '顺序播放',
        !c.shuffle.value && c.mode.value == PlayRepeatMode.sequence,
        () => c.selectMode(PlayRepeatMode.sequence, anchor: anchor),
      ),
      (
        Icons.repeat_rounded,
        '列表循环',
        !c.shuffle.value && c.mode.value == PlayRepeatMode.listLoop,
        () => c.selectMode(PlayRepeatMode.listLoop, anchor: anchor),
      ),
      (
        Icons.repeat_one_rounded,
        '单曲循环',
        !c.shuffle.value && c.mode.value == PlayRepeatMode.oneLoop,
        () => c.selectMode(PlayRepeatMode.oneLoop, anchor: anchor),
      ),
      (
        Icons.shuffle_rounded,
        '随机播放',
        c.shuffle.value,
        () => c.setShuffle(true, anchor: anchor),
      ),
    ];
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('播放方式'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (icon, label, selected, action) in options)
              ListTile(
                leading: Icon(icon,
                    color: selected ? AppColors.primary : AppColors.text2),
                title: Text(label),
                trailing: selected
                    ? Icon(Icons.check_rounded, color: AppColors.primary)
                    : null,
                onTap: () {
                  Navigator.of(ctx).pop();
                  action();
                },
              ),
          ],
        ),
      ),
    );
  }

  Widget _progress(MusicController c) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 2, 24, 0),
      child: Obx(() {
        final pos = _dragMs?.round() ?? c.positionMs.value;
        final dur = c.durationMs.value;
        final maxMs = dur > 0 ? dur : 1;
        final timeStyle = TextStyle(
          fontSize: 11,
          color: Colors.white.withValues(alpha: 0.75),
        );
        return Column(
          children: [
            SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 2.5,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
                trackShape: const RoundedRectSliderTrackShape(),
              ),
              child: TvSlider(
                value: pos.clamp(0, maxMs).toDouble(),
                max: maxMs.toDouble(),
                activeColor: Colors.white,
                inactiveColor: Colors.white.withValues(alpha: 0.3),
                onChanged: dur > 0
                    ? (v) => setState(() => _dragMs = v)
                    : null,
                onChangeEnd: dur > 0
                    ? (v) {
                        setState(() => _dragMs = null);
                        unawaited(
                            c.seek(Duration(milliseconds: v.round())));
                      }
                    : null,
              ),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  DurationUtils.formatClock(Duration(milliseconds: pos)),
                  style: timeStyle,
                ),
                Text(
                  dur > 0
                      ? DurationUtils.formatClock(
                          Duration(milliseconds: dur),
                        )
                      : '--:--',
                  style: timeStyle,
                ),
              ],
            ),
          ],
        );
      }),
    );
  }

  Widget _controls(MusicController c) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          IconButton(
            tooltip: '快退 10 秒',
            iconSize: 30,
            icon: const Icon(Icons.fast_rewind_rounded, color: Colors.white),
            onPressed: () => _seekBy(c, -10),
          ),
          IconButton(
            tooltip: '上一首',
            iconSize: 36,
            icon: const Icon(
              Icons.skip_previous_rounded,
              color: Colors.white,
            ),
            onPressed: () => unawaited(c.playPrev()),
          ),
          // 大圆播放暂停钮（录屏同款白圆）
          DecoratedBox(
            decoration: const BoxDecoration(
              shape: BoxShape.circle,
              color: Colors.white,
            ),
            child: Obx(() {
              final playing = c.playState.value == MusicPlayState.playing;
              final buffering = c.playState.value == MusicPlayState.buffering;
              return IconButton(
                iconSize: 40,
                padding: const EdgeInsets.all(14),
                icon: buffering
                    ? const SizedBox(
                        width: 30,
                        height: 30,
                        child: CircularProgressIndicator(
                          strokeWidth: 2.6,
                          color: Color(0xFF466EC8),
                        ),
                      )
                    : Icon(
                        playing
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                        color: const Color(0xFF466EC8),
                      ),
                onPressed: () => unawaited(c.playPause()),
              );
            }),
          ),
          IconButton(
            tooltip: '下一首',
            iconSize: 36,
            icon: const Icon(Icons.skip_next_rounded, color: Colors.white),
            onPressed: () => unawaited(c.playNext()),
          ),
          IconButton(
            tooltip: '快进 10 秒',
            iconSize: 30,
            icon: const Icon(Icons.fast_forward_rounded, color: Colors.white),
            onPressed: () => _seekBy(c, 10),
          ),
        ],
      ),
    );
  }

  void _seekBy(MusicController c, int seconds) {
    final dur = c.durationMs.value;
    var target = c.positionMs.value + seconds * 1000;
    if (target < 0) target = 0;
    if (dur > 0 && target > dur) target = dur;
    unawaited(c.seek(Duration(milliseconds: target)));
  }

  Widget _nextPill(MusicController c) {
    return Obx(() {
      // 依赖队列/下标/方式，下一首随切歌与方式变化刷新
      final q = c.queue;
      final idx = c.index.value;
      // 方式变化也刷新下一首口径（同步段读 Rx 注册依赖）
      final modeKey = '${c.mode.value.index}:${c.shuffle.value}';
      final next =
          (q.length > 1 && idx >= 0 && modeKey.isNotEmpty) ? c.nextTrack : null;
      if (next == null) return const SizedBox(height: 44);
      return Padding(
        padding: const EdgeInsets.fromLTRB(28, 6, 28, 14),
        child: Material(
          color: Colors.white.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(999),
          child: InkWell(
            borderRadius: BorderRadius.circular(999),
            onTap: () => unawaited(c.playNext()),
            child: Container(
              height: 36,
              alignment: Alignment.center,
              padding: const EdgeInsets.symmetric(horizontal: 18),
              child: Text(
                '下一首：${next.title}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  color: Colors.white.withValues(alpha: 0.9),
                ),
              ),
            ),
          ),
        ),
      );
    });
  }
}
