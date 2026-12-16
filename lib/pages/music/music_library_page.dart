import 'dart:async' show Timer, unawaited;
import 'dart:math' show Random;

import 'package:ds_player/common/t4_image.dart';
import 'package:ds_player/models/common/play_repeat_mode.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/pages/music/widgets/download_sheet.dart';
import 'package:ds_player/pages/music/widgets/lx_song_actions.dart';
import 'package:ds_player/pages/music/widgets/play_mode_button.dart';
import 'package:ds_player/pages/music/widgets/radar_sheet.dart';
import 'package:ds_player/services/music/local_music_service.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/services/music/lx_source_service.dart';
import 'package:ds_player/services/music/music_favorite_service.dart';
import 'package:ds_player/services/music/music_user_library_service.dart';
import 'package:ds_player/services/music/music_track.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 「我的音乐」（docs/music/MUSIC-PLAYER-DESIGN.md §六 + 升级篇 §4.5）：
/// 「收藏 | 本地 | 历史」三分区（页内态不进 Pref；Pro「我的」与
/// 「本地」两个入口共用本页，initialTab 决定落点）。
/// 收藏：addedAt 倒序 + 播放全部/随机 + 失效置灰 + 长按删除（现状全保留）。
/// 本地：LocalMusicService 平铺目录轨 + 扫描 + 行尾播放（无收藏/下载交互）。
/// 历史：最近播放 100 首（洛雪轨重播重新解析，本地轨原样重播）。
class MusicLibraryPage extends StatefulWidget {
  /// Pro 二级菜单直达分区：0=收藏（我喜欢） 1=本地 2=历史
  final int initialTab;

  /// 嵌在音乐分区底栏里（本地 tab）：不画标题卡行（xu 2026-12-14
  /// 取消顶菜单下边那一行卡片），操作图标挪进内容区；
  /// 从「我的」/播放页推入时为 false，保留标题行与返回键
  final bool embedded;
  const MusicLibraryPage({
    super.key,
    this.initialTab = 0,
    this.embedded = false,
  });

  @override
  State<MusicLibraryPage> createState() => _MusicLibraryPageState();
}

class _MusicLibraryPageState extends State<MusicLibraryPage> {
  /// 分区页内态：0=收藏 1=本地 2=历史
  late final _tab = widget.initialTab.obs;

  /// 「播放全部」点按即时反馈（xu 2026-12-15 实锤点了没变化：
  /// 首曲已在播时重装同曲画面几乎不变、又无提示，看着像没反应）
  bool _playAllFlash = false;

  /// 本地搜索（xu 2026-12-16）：按歌名/歌手/文件名过滤
  final _localQuery = ''.obs;
  final _localSearchCtrl = TextEditingController();
  Timer? _playAllFlashTimer;

  void _flashPlayAll() {
    _playAllFlashTimer?.cancel();
    setState(() => _playAllFlash = true);
    _playAllFlashTimer = Timer(const Duration(milliseconds: 700), () {
      if (mounted) setState(() => _playAllFlash = false);
    });
  }

  @override
  void initState() {
    super.initState();
    UiActions.bindScope('music_lib', {
      'music_lib.tab.fav': () => _tab.value = 0,
      'music_lib.tab.local': () => _tab.value = 1,
      'music_lib.tab.history': () => _tab.value = 2,
      'music_lib.scan': () => unawaited(_scan()),
      'music_lib.play_all': () => unawaited(_playAll()),
      'music_lib.play_shuffle': () => unawaited(_playAll(shuffle: true)),
      'music_lib.download_sheet': () => unawaited(showDownloadSheet(context)),
      'music_lib.radar': () => unawaited(showRadarSheet(context)),
      'music_lib.pick_folder': () =>
          unawaited(LocalMusicService.to.pickFolder()),
      'music_lib.rescan_folder': () =>
          unawaited(LocalMusicService.to.rescanPickedFolder()),
    });
  }

  @override
  void dispose() {
    _playAllFlashTimer?.cancel();
    _localSearchCtrl.dispose();
    UiActions.unbindOwner('music_lib');
    super.dispose();
  }

  Future<void> _scan() async {
    final (_, added) = await LocalMusicService.to.scan();
    SmartDialog.showToast(added > 0 ? '扫描完成，新增 $added 首' : '扫描完成，目录无新增');
  }

  /// 播放全部/随机（对当前分区生效）。
  /// 「播放全部」= 顺序播放：切到顺序方式并清掉随机位再建队——旧语义
  /// 只对队列传 shuffle:false、不清全局随机位，点过一次「随机」后
  /// 全局位持久粘住，播放页永远显示随机播放（2026-12-14 xu 实锤
  /// 「只能随机播放」）。「随机」= 随机播放 + 随机位起播。
  /// 本地当前显示列表（搜索过滤后）：播放全部与点播队列
  /// 都按这个口径（审计：本地搜索与播放全部口径不一致——
  /// 搜出 3 首点播放全部却播全部本地歌）
  List<MusicTrack> _localShown() {
    final tracks = LocalMusicService.to.tracks;
    final q = _localQuery.value.trim().toLowerCase();
    if (q.isEmpty) return List<MusicTrack>.of(tracks);
    return tracks
        .where((t) =>
            t.title.toLowerCase().contains(q) ||
            t.artist.toLowerCase().contains(q) ||
            t.url.toLowerCase().contains(q))
        .toList();
  }

  Future<void> _playAll({bool shuffle = false}) async {
    final c = MusicController.to;
    // 「随机」是开关：已在随机播放时再点 = 退出随机回顺序播放，
    // 不重新起播。旧语义每次点都 setShuffle(true) 只弹同一句
    // 「播放方式：随机播放」，xu 实锤点按没反应。
    if (shuffle && c.shuffle.value) {
      c.selectMode(PlayRepeatMode.sequence);
      return;
    }
    _flashPlayAll();
    if (_tab.value == 2) {
      final entries = MusicUserLibraryService.to.history;
      if (entries.isEmpty) return;
      // 历史首曲解析失败时恢复原方式（播放失败不改全局方式）；
      // _playHistory 内部已 toast，这里靠返回值判断成败
      final prevMode = c.mode.value;
      final prevShuffle = c.shuffle.value;
      final bool ok;
      if (shuffle) {
        c.setShuffle(true, remind: false);
        ok = await _playHistory(Random().nextInt(entries.length));
      } else {
        c.selectMode(PlayRepeatMode.sequence, remind: false);
        ok = await _playHistory(0);
      }
      if (!ok) {
        c.selectPlayMode(prevMode, shuffle: prevShuffle, remind: false);
      }
    } else if (_tab.value == 1) {
      final tracks = _localShown();
      if (tracks.isEmpty) return;
      // 立刻报正在播放哪首（起播前）：首曲已在播也要看得出点了
      SmartDialog.showToast(
          '正在播放：${shuffle ? '随机播放' : tracks.first.title}');
      if (shuffle) {
        c.setShuffle(true, remind: false);
        await c.openFromTracks(
          tracks,
          startIndex: Random().nextInt(tracks.length),
        );
      } else {
        c.selectMode(PlayRepeatMode.sequence, remind: false);
        await c.openFromTracks(tracks);
      }
    } else {
      final tracks = MusicFavoriteService.to.favorites;
      if (tracks.isEmpty) return;
      SmartDialog.showToast(
          '正在播放：${shuffle ? '随机播放' : tracks.first.title}');
      if (shuffle) {
        c.setShuffle(true, remind: false);
        await c.openFromFavorites(startIndex: Random().nextInt(tracks.length));
      } else {
        c.selectMode(PlayRepeatMode.sequence, remind: false);
        await c.openFromFavorites();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      appBar: widget.embedded
          ? null
          : AppBar(
        toolbarHeight: 48,
        title: const Text('我的音乐'),
        actions: [
          Obx(() {
            // 收藏分区：非空才显示清空（与收藏页/历史页「无内容不给清空」
            // 一致）；本地分区：扫描入口
            if (_tab.value == 1) {
              return Obx(
                () => LocalMusicService.to.scanning.value
                    ? const Padding(
                        padding: EdgeInsets.all(14),
                        child: SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      )
                    : Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          // 自选文件夹导入（2026-12-14 xu：自己选本地文件夹）
                          IconButton(
                            icon: const Icon(Icons.folder_open_rounded,
                                size: 20),
                            tooltip: '选择文件夹',
                            onPressed: () => unawaited(
                                LocalMusicService.to.pickFolder()),
                          ),
                          // 音乐雷达（升级篇 §9.7：本地分区入口）
                          IconButton(
                            icon: const Icon(Icons.radar_rounded, size: 20),
                            tooltip: '音乐雷达',
                            onPressed: () => unawaited(showRadarSheet(context)),
                          ),
                          IconButton(
                            icon: const Icon(Icons.sync_rounded, size: 20),
                            tooltip: '扫描本地目录',
                            onPressed: () => unawaited(_scan()),
                          ),
                        ],
                      ),
              );
            }
            if (_tab.value == 2) {
              return Obx(() {
                if (MusicUserLibraryService.to.history.isEmpty) {
                  return const SizedBox.shrink();
                }
                return IconButton(
                  icon: const Icon(Icons.delete_sweep_outlined, size: 20),
                  tooltip: '清空历史',
                  onPressed: () => _confirmClearHistory(context),
                );
              });
            }
            return Obx(() {
              final children = <Widget>[
                // 下载管理入口（升级篇 §5.4 入口3）
                IconButton(
                  icon: const Icon(Icons.download_outlined, size: 20),
                  tooltip: '下载管理',
                  onPressed: () => unawaited(showDownloadSheet(context)),
                ),
              ];
              if (MusicFavoriteService.to.favorites.isNotEmpty) {
                children.add(
                  IconButton(
                    icon: const Icon(Icons.delete_sweep_outlined, size: 20),
                    tooltip: '清空收藏',
                    onPressed: () => _confirmClear(context),
                  ),
                );
              }
              return Row(mainAxisSize: MainAxisSize.min, children: children);
            });
          }),
        ],
            ),
      // 收藏/本地/历史分段行已去掉（xu 2026-12-15 红框整块
      // 取消）；收藏/历史从「我的」设置顶部入口进，本地走底栏
      body: Obx(() {
        final tab = _tab.value;
        return tab == 1
            ? _localBody(context)
            : tab == 2
                ? _historyBody(context)
                : _favBody(context);
      }),
    );
  }

  // ============ 收藏分区（现状全保留）============

  Widget _favBody(BuildContext context) {
    return Obx(() {
      final tracks = MusicFavoriteService.to.favorites;
      if (tracks.isEmpty) {
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.library_music_rounded,
                size: 48,
                color: AppColors.text3,
              ),
              const SizedBox(height: 12),
              Text(
                '还没有收藏的歌曲',
                style: TextStyle(fontSize: 13, color: AppColors.text2),
              ),
              const SizedBox(height: 6),
              Text(
                '播放音乐源选集后，点播放页 ♥ 收藏到这里的音频直链',
                style: TextStyle(fontSize: 11, color: AppColors.text3),
              ),
            ],
          ),
        );
      }
      final broken = tracks.where((t) => t.broken).length;
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '共 ${tracks.length} 首 · 点播详情页播放选集后收藏的音频直链'
                '${broken > 0 ? ' · 失效 $broken' : ''}',
                style: TextStyle(fontSize: 10, color: AppColors.text3),
              ),
            ),
          ),
          _actionRow(tracks.length),
          if (tracks.isEmpty)
            const Expanded(
              child: Center(child: Text('没有找到匹配的本地歌曲')),
            )
          else
          Expanded(
            child: ListView.builder(
              // 底部 90 预留（迷你播放条）+ 系统导航栏 inset（条自身已避让，
              // 三大金刚虚拟键机型，2026-10-17 全仓排查）
              padding: EdgeInsets.fromLTRB(
                  12, 4, 12, 90 + MediaQuery.paddingOf(context).bottom),
              itemCount: tracks.length,
              itemBuilder: (context, i) {
                final t = tracks[i];
                // 行级 Obx（铁律：itemBuilder 惰性阶段读 Rx 不注册依赖，
                // 整页 Obx 只订阅 favorites → 切歌高亮不刷新实锤）；
                // 同步段读 index.value，切歌即重建命中行
                return Obx(() {
                  final c = MusicController.to;
                  final idx = c.index.value;
                  final q = c.queue;
                  final cur = (idx >= 0 && idx < q.length) ? q[idx] : c.current;
                  final isCur =
                      cur != null && (identical(t, cur) || cur.id == t.id);
                  return _favCard(context, t, isCur);
                });
              },
            ),
          ),
        ],
      );
    });
  }

  Widget _favCard(BuildContext context, MusicTrack t, bool isCur) {
    // TV：OK 长按=删除确认（与触摸长按同语义，二期）；descendants 可焦
    // 保留行尾下载/播放钮的独立焦点
    return DsFocusable(
      showBadge: false,
      borderRadius: 12,
      descendantsFocusable: true,
      onLongPressActivate: () => _confirmRemove(context, t),
      child: GestureDetector(
        onLongPress: () => _confirmRemove(context, t),
        child: _trackCardShell(
          isCur: isCur,
          broken: t.broken,
          cover: _coverBox(t.cover, t.audioExt),
          info: _trackInfo(
            title: t.title,
            isCur: isCur,
            tag: t.siteName ?? '未知源',
            status: t.broken ? '起播失败 · 已置灰' : '直链可播',
            statusColor: t.broken ? AppColors.warning : AppColors.text3,
          ),
          playButton: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 行尾下载（升级篇 §5.4 入口1）：⇩/进度环/✓/失败重试
              DownloadBadge(track: t),
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  Icons.play_circle_outline_rounded,
                  size: 26,
                  color: isCur ? AppColors.primary : AppColors.text2,
                ),
                onPressed: () => MusicController.to.openFromFavorites(
                  startIndex: MusicFavoriteService.to.favorites.indexOf(t),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ============ 历史分区（Pro 播放历史）============

  /// 历史整列入队播放：洛雪轨占位懒解析（点中曲先实解析，
  /// 失败当场报错），本地/收藏轨原样入队
  Future<bool> _playHistory(int index) async {
    final entries = List<MusicHistoryEntry>.of(
        MusicUserLibraryService.to.history);
    if (entries.isEmpty || index < 0 || index >= entries.length) {
      return false;
    }
    // 预解析意图代际：期间暂停/切影视/点别的歌不许起播
    final intent = MusicController.to.beginPlayIntent();
    try {
      final tapped = entries[index];
      MusicTrack? resolvedTrack;
      final lx = tapped.lx;
      if (lx != null) {
        final resolved = await LxSourceService.to
            .resolveMusicUrl(lx, lxDegradedQuality(lx),
                cancelSignal:
                    MusicController.to.playIntentCancelSignal);
        resolvedTrack = lxTrackOf(lx, resolved: resolved);
      }
      if (!MusicController.to.playIntentCurrent(intent)) return false;
      final tracks = [
        for (var i = 0; i < entries.length; i++)
          if (i == index && resolvedTrack != null)
            resolvedTrack
          else if (entries[i].lx != null)
            lxTrackOf(entries[i].lx!)
          else
            // 非洛雪历史轨带再解析素材的转占位，旧直链
            // 过期播到时重新解析（审计：历史直链失效）
            entries[i].track!.asPendingIfResolvable(),
      ];
      await MusicController.to.openFromTracks(tracks, startIndex: index);
      SmartDialog.showToast('正在播放：${tapped.title}');
      return true;
    } catch (e) {
      if (MusicController.to.playIntentCurrent(intent)) {
        SmartDialog.showToast('$e');
      }
      return false;
    }
  }

  Widget _historyBody(BuildContext context) {
    return Obx(() {
      final entries = MusicUserLibraryService.to.history;
      if (entries.isEmpty) {
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.history_rounded,
                  size: 48, color: AppColors.text3),
              const SizedBox(height: 12),
              Text(
                '还没有播放历史',
                style: TextStyle(fontSize: 13, color: AppColors.text2),
              ),
              const SizedBox(height: 6),
              Text(
                '播放过的歌会出现在这里，点一下就能重播',
                style: TextStyle(fontSize: 11, color: AppColors.text3),
              ),
            ],
          ),
        );
      }
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '共 ${entries.length} 首 · 最近播放（最多保留 100 首）',
                style: TextStyle(fontSize: 10, color: AppColors.text3),
              ),
            ),
          ),
          _actionRow(entries.length),
          Expanded(
            child: ListView.builder(
              padding: EdgeInsets.fromLTRB(
                  12, 4, 12, 90 + MediaQuery.paddingOf(context).bottom),
              itemCount: entries.length,
              itemBuilder: (context, i) => _historyCard(entries[i], i),
            ),
          ),
        ],
      );
    });
  }

  Widget _historyCard(MusicHistoryEntry entry, int index) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => unawaited(_playHistory(index)),
      child: _trackCardShell(
        isCur: false,
        broken: false,
        cover: _coverBox(entry.cover.isEmpty ? null : entry.cover, ''),
        info: _trackInfo(
          title: entry.title,
          isCur: false,
          tag: entry.isLx
              ? LxPlatform.nameOf(entry.lx!.source)
              : (entry.track?.isLocal ?? false)
                  ? '本地'
                  : '直链',
          status: entry.artist.isEmpty ? '未知歌手' : entry.artist,
          statusColor: AppColors.text3,
        ),
        playButton: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              visualDensity: VisualDensity.compact,
              icon: Icon(Icons.close_rounded,
                  size: 18, color: AppColors.text3),
              tooltip: '删除这条历史',
              onPressed: () =>
                  MusicUserLibraryService.to.removeHistory(entry.key),
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              icon: Icon(Icons.play_circle_outline_rounded,
                  size: 26, color: AppColors.text2),
              onPressed: () => unawaited(_playHistory(index)),
            ),
          ],
        ),
      ),
    );
  }

  void _confirmClearHistory(BuildContext context) {
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清空播放历史', style: TextStyle(fontSize: 16)),
        content: const Text(
          '将移除全部播放历史，此操作不可撤销。',
          style: TextStyle(fontSize: 13),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: Get.back,
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () {
              MusicUserLibraryService.to.clearHistory();
              Get.back();
            },
            child: Text('清空', style: TextStyle(color: AppColors.danger)),
          ),
        ],
      ),
    );
  }

  // ============ 本地分区（升级篇 §4.5）============

  Widget _localBody(BuildContext context) {
    return Obx(() {
      final local = LocalMusicService.to;
      final tracks = local.tracks;
      if (tracks.isEmpty) {
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.folder_open_rounded, size: 48, color: AppColors.text3),
              const SizedBox(height: 12),
              Text(
                '本地还没有歌曲',
                style: TextStyle(fontSize: 13, color: AppColors.text2),
              ),
              const SizedBox(height: 6),
              Text(
                '扫描目录',
                style: TextStyle(fontSize: 11, color: AppColors.text3),
              ),
              Text(
                local.dir.value,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: AppColors.text2,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '收藏分区点 ⇩ 下载落盘后自动出现在这里',
                style: TextStyle(fontSize: 11, color: AppColors.text3),
              ),
              const SizedBox(height: 16),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: _pickedFolderCard(local),
              ),
              const SizedBox(height: 12),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  OutlinedButton.icon(
                    icon: const Icon(Icons.sync_rounded, size: 16),
                    label: const Text('扫描本地目录'),
                    onPressed: local.scanning.value
                        ? null
                        : () => unawaited(_scan()),
                  ),
                  const SizedBox(width: 10),
                  OutlinedButton.icon(
                    icon: Icon(
                      Icons.radar_rounded,
                      size: 16,
                      color: AppColors.primary,
                    ),
                    label: Text(
                      '音乐雷达找一找',
                      style: TextStyle(color: AppColors.primary),
                    ),
                    onPressed: () => unawaited(showRadarSheet(context)),
                  ),
                ],
              ),
            ],
          ),
        );
      }
      final q = _localQuery.value.trim().toLowerCase();
      final shown = _localShown();
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            child: TextField(
              controller: _localSearchCtrl,
              onChanged: (v) => _localQuery.value = v,
              decoration: InputDecoration(
                hintText: '搜索本地歌曲、歌手…',
                prefixIcon: const Icon(Icons.search_rounded, size: 20),
                suffixIcon: q.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.close_rounded, size: 18),
                        onPressed: () {
                          _localSearchCtrl.clear();
                          _localQuery.value = '';
                        },
                      ),
                isDense: true,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
            ),
          ),
          // 文件夹卡/共N首行已去掉（xu 2026-12-15 红框整块）；
          // 选文件夹/雷达/扫描三个图标挪进播放全部这一行
          _actionRow(shown.length, localIcons: true),
          Expanded(
            child: ListView.builder(
              // 底部 90 预留（迷你播放条）+ 系统导航栏 inset（条自身已避让，
              // 三大金刚虚拟键机型，2026-10-17 全仓排查）
              padding: EdgeInsets.fromLTRB(
                  12, 4, 12, 90 + MediaQuery.paddingOf(context).bottom),
              itemCount: shown.length,
              itemBuilder: (context, i) {
                final t = shown[i];
                return Obx(() {
                  final c = MusicController.to;
                  final idx = c.index.value;
                  final q = c.queue;
                  final cur = (idx >= 0 && idx < q.length) ? q[idx] : c.current;
                  final isCur =
                      cur != null && (identical(t, cur) || cur.id == t.id);
                  return _localCard(t, isCur);
                });
              },
            ),
          ),
        ],
      );
    });
  }

  /// 自选文件夹卡（2026-12-14 xu）：未选 = 「选择文件夹」入口；
  /// 已选 = 文件夹名 + 歌数 + 重新扫描/更换文件夹。
  /// 在 _localBody 的 Obx 同步段内构建，pickedFolder/Count/scanning
  /// 读取即注册依赖，选完/扫完自动刷新
  Widget _pickedFolderCard(LocalMusicService local) {
    final folder = local.pickedFolder.value;
    final count = local.pickedFolderCount.value;
    final busy = local.scanning.value;
    if (folder.isEmpty) {
      return Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: AppColors.bgHover.withValues(alpha: 0.5),
          borderRadius: BorderRadius.circular(12),
          border: AppColors.cardBorder,
        ),
        child: Row(
          children: [
            Icon(Icons.folder_open_rounded,
                size: 22, color: AppColors.primary),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '导入本地文件夹的歌',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: AppColors.text1,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '自己选一个文件夹，里面的歌全部加进来',
                    style: TextStyle(fontSize: 11, color: AppColors.text3),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.primary,
                foregroundColor: AppColors.bgSurface,
              ),
              onPressed:
                  busy ? null : () => unawaited(local.pickFolder()),
              child: const Text('选择文件夹'),
            ),
          ],
        ),
      );
    }
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.bgHover.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(12),
        border: AppColors.cardBorder,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.folder_rounded, size: 20, color: AppColors.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '${local.pickedFolderName} · $count 首',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: AppColors.text1,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            folder,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11, color: AppColors.text3),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              OutlinedButton.icon(
                icon: const Icon(Icons.sync_rounded, size: 16),
                label: const Text('重新扫描'),
                onPressed: busy
                    ? null
                    : () => unawaited(local.rescanPickedFolder()),
              ),
              const SizedBox(width: 10),
              OutlinedButton.icon(
                icon: const Icon(Icons.folder_open_rounded, size: 16),
                label: const Text('更换文件夹'),
                onPressed:
                    busy ? null : () => unawaited(local.pickFolder()),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _localCard(MusicTrack t, bool isCur) {
    return _trackCardShell(
      isCur: isCur,
      broken: false,
      cover: _coverBox(t.cover, t.audioExt),
      info: _trackInfo(
        title: t.title,
        isCur: isCur,
        tag: t.artist.isEmpty ? '本地音乐' : t.artist,
        status: '本地文件',
        statusColor: AppColors.text3,
      ),
      playButton: IconButton(
        icon: Icon(
          Icons.play_circle_outline_rounded,
          size: 26,
          color: isCur ? AppColors.primary : AppColors.text2,
        ),
        onPressed: () {
          final shown = _localShown();
          MusicController.to.openFromTracks(
            shown,
            startIndex: shown.indexOf(t),
          );
        },
      ),
    );
  }

  // ============ 共用行/控件 ============

  /// 播放全部行（xu 2026-12-15）：播放全部胶囊 + 合一播放
  /// 方式胶囊（顺序/列表/单曲/随机点按轮换、长按直选，不再
  /// 单独「随机」钮），两个胶囊做小；本地分区同行再带选
  /// 文件夹/雷达/扫描三个图标，一行放下不溢出。
  Widget _actionRow(int count, {bool localIcons = false}) {
    Widget iconBtn(IconData icon, String tip, VoidCallback? onPressed) {
      return IconButton(
        icon: Icon(icon, size: 20),
        tooltip: tip,
        visualDensity: VisualDensity.compact,
        constraints: const BoxConstraints.tightFor(width: 36, height: 36),
        padding: EdgeInsets.zero,
        onPressed: onPressed,
      );
    }

    final local = LocalMusicService.to;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 12, 4),
      child: Row(
        children: [
          Expanded(
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                // 点按闪一下深色 + 图标换均衡器，立刻看得出点了
                backgroundColor: _playAllFlash
                    ? AppColors.primary.withValues(alpha: 0.65)
                    : AppColors.primary,
                foregroundColor: AppColors.bgSurface,
                minimumSize: const Size(0, 36),
                padding: const EdgeInsets.symmetric(horizontal: 10),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                textStyle: const TextStyle(fontSize: 13),
              ),
              icon: Icon(
                _playAllFlash
                    ? Icons.equalizer_rounded
                    : Icons.play_arrow_rounded,
                size: 17,
              ),
              label: Text(_playAllFlash ? '正在播放' : '播放全部'),
              onPressed: () => unawaited(_playAll()),
            ),
          ),
          const SizedBox(width: 8),
          const PlayModeButton(compact: true),
          if (localIcons) ...[
            const SizedBox(width: 2),
            iconBtn(Icons.folder_open_rounded, '选择文件夹',
                () => unawaited(local.pickFolder())),
            iconBtn(Icons.radar_rounded, '音乐雷达',
                () => unawaited(showRadarSheet(context))),
            Obx(
              () => local.scanning.value
                  ? const SizedBox(
                      width: 36,
                      height: 36,
                      child: Center(
                        child: SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      ),
                    )
                  : iconBtn(Icons.sync_rounded, '扫描本地目录',
                      () => unawaited(_scan())),
            ),
          ],
        ],
      ),
    );
  }

  /// 卡片壳（玻璃磨砂 + broken 描边，升级篇 §三背景适配）
  Widget _trackCardShell({
    required bool isCur,
    required bool broken,
    required Widget cover,
    required Widget info,
    required Widget playButton,
  }) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color:
            AppBackground.glassSurface(
              Theme.of(context).colorScheme.brightness,
            ) ??
            AppColors.bgSurface,
        borderRadius: BorderRadius.circular(12),
        boxShadow: AppColors.cardShadow,
        border: broken
            ? Border.all(color: AppColors.warning.withValues(alpha: 0.6))
            : AppColors.cardBorder,
      ),
      child: Row(
        children: [
          cover,
          const SizedBox(width: 8),
          Expanded(child: info),
          playButton,
        ],
      ),
    );
  }

  /// 封面小卡 + .ext 徽标（无封面 = 兜底色块）
  Widget _coverBox(String? cover, String ext) {
    return Stack(
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: SizedBox(
            width: 40,
            height: 40,
            child: (cover == null || cover.isEmpty)
                ? ColoredBox(color: AppColors.bgHover)
                : T4Image(cover, width: 40, height: 40, cacheWidth: 80),
          ),
        ),
        if (ext.isNotEmpty)
          Positioned(
            right: 3,
            bottom: 3,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 1),
              decoration: BoxDecoration(
                color: AppColors.bgSurface.withValues(alpha: 0.92),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                '.$ext',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  color: AppColors.success,
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// 歌名 + 来源标签 + 状态行
  Widget _trackInfo({
    required String title,
    required bool isCur,
    required String tag,
    required String status,
    required Color statusColor,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: isCur ? AppColors.primary : AppColors.text1,
          ),
        ),
        const SizedBox(height: 3),
        Row(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                color: AppColors.bgHover,
                borderRadius: BorderRadius.circular(5),
              ),
              child: Text(
                tag,
                style: TextStyle(fontSize: 10, color: AppColors.text2),
              ),
            ),
            const SizedBox(width: 6),
            Text(status, style: TextStyle(fontSize: 10, color: statusColor)),
          ],
        ),
      ],
    );
  }

  // ============ 收藏分区确认弹窗（现状保留）============

  void _confirmRemove(BuildContext context, MusicTrack t) {
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('移出我的音乐', style: TextStyle(fontSize: 16)),
        content: Text(
          '「${t.title}」将从收藏中移除。',
          style: const TextStyle(fontSize: 13),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: Get.back,
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () {
              MusicFavoriteService.to.removeTrack(t);
              Get.back();
            },
            child: const Text('移除'),
          ),
        ],
      ),
    );
  }

  void _confirmClear(BuildContext context) {
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清空收藏', style: TextStyle(fontSize: 16)),
        content: const Text(
          '将移除全部收藏曲目，此操作不可撤销。',
          style: TextStyle(fontSize: 13),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: Get.back,
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () {
              MusicFavoriteService.to.clear();
              Get.back();
            },
            child: Text('清空', style: TextStyle(color: AppColors.danger)),
          ),
        ],
      ),
    );
  }
}
