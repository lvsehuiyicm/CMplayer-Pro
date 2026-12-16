import 'dart:async' show unawaited;
import 'package:ds_player/common/widgets/instant_route.dart';
import 'dart:math' show Random;

import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/pages/music/music_library_page.dart';
import 'package:ds_player/pages/music/user_playlist_detail_page.dart';
import 'package:ds_player/pages/music/widgets/lx_playlist_widgets.dart';
import 'package:ds_player/pages/music/widgets/lx_song_actions.dart';
import 'package:ds_player/pages/music/widgets/playlist_dialogs.dart';
import 'package:ds_player/services/music/lx_source_service.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/services/music/music_favorite_service.dart';
import 'package:ds_player/services/music/music_track.dart';
import 'package:ds_player/services/music/music_user_library_service.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 音乐歌单（Pro 二级菜单「歌单」，xu 2026-12-15 录屏样式）：
/// 标题「我的歌单」+ 新建歌单（绿胶囊）/导入（描边胶囊）；
/// 两列卡片网格：我的收藏 + 播放历史 + 自建歌单，封面/歌单名/N首歌曲/
/// 播放·编辑·删除·导出。点卡进详情页。平台排行榜/推荐歌单
/// 在推荐页，不再在本页重复浏览。
class MusicPlaylistPage extends StatelessWidget {
  const MusicPlaylistPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      body: Obx(() {
        final lists = List<UserPlaylist>.of(
          MusicUserLibraryService.to.playlists,
        );
        final favorites = List<MusicTrack>.of(
          MusicFavoriteService.to.favorites,
        );
        final history = List<MusicHistoryEntry>.of(
          MusicUserLibraryService.to.history,
        );
        return ListView(
          padding: EdgeInsets.only(
            bottom: 90 + MediaQuery.paddingOf(context).bottom,
          ),
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
              child: Row(
                children: [
                  Text(
                    '我的歌单',
                    style: TextStyle(
                      fontSize: 19,
                      fontWeight: FontWeight.w700,
                      color: AppColors.text1,
                    ),
                  ),
                  const Spacer(),
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF2EA05A),
                      foregroundColor: Colors.white,
                      shape: const StadiumBorder(),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 8,
                      ),
                    ),
                    icon: const Icon(Icons.add_rounded, size: 17),
                    label: const Text('新建歌单'),
                    onPressed: () =>
                        unawaited(showCreatePlaylistDialog(context)),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      shape: const StadiumBorder(),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 8,
                      ),
                    ),
                    icon: const Icon(Icons.file_download_outlined, size: 17),
                    label: const Text('导入'),
                    onPressed: () =>
                        unawaited(showImportPlaylistDialog(context)),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: GridView.builder(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                gridDelegate:
                    const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 2,
                  mainAxisSpacing: 14,
                  crossAxisSpacing: 14,
                  childAspectRatio: 0.72,
                ),
                itemCount: lists.length + 2,
                itemBuilder: (context, i) {
                  if (i == 0) {
                    return _favoritesCard(context, favorites);
                  }
                  if (i == 1) {
                    return _historyCard(context, history);
                  }
                  return _playlistCard(context, lists[i - 2]);
                },
              ),
            ),
            if (lists.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
                child: Text(
                  '还没有自建歌单，点「新建歌单」创建，或「导入」从播放列表、'
                  '本地文件、网络歌单导入',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12.5, color: AppColors.text3),
                ),
              ),
          ],
        );
      }),
    );
  }

  /// 我的收藏卡：点进收藏列表（音乐库收藏分区），播放直接整列播
  Widget _favoritesCard(BuildContext context, List<MusicTrack> favorites) {
    final cover = favorites
        .map((t) => t.cover ?? '')
        .firstWhere((c) => c.isNotEmpty, orElse: () => '');
    return _cardShell(
      cover: cover,
      coverIcon: Icons.favorite_rounded,
      coverIconColor: const Color(0xFFE05252),
      name: '我的收藏',
      count: favorites.length,
      onTap: () => unawaited(
        goInstant<void>(() => const MusicLibraryPage(initialTab: 0)),
      ),
      actions: [
        _cardAction(
          icon: Icons.play_arrow_rounded,
          label: '播放',
          onTap: () => unawaited(_playFavorites(favorites)),
        ),
        _modeAction(favorites: true),
      ],
    );
  }

  /// 按收藏卡自己的播放方式整列播（方式钮轮换顺序/列表循环/
  /// 单曲循环/随机，播放不重置方式；随机时随机起播）
  Future<void> _playFavorites(List<MusicTrack> favorites) async {
    if (favorites.isEmpty) {
      SmartDialog.showToast('还没有收藏歌曲');
      return;
    }
    final c = MusicController.to..applyCardMode(favorites: true);
    await c.openFromFavorites(
      startIndex:
          c.favCardMode.value == 3 ? Random().nextInt(favorites.length) : 0,
    );
  }

  /// 播放历史卡（xu 2026-12-15：从「我的」挪到歌单页，
  /// 和收藏一样大卡）：点进历史列表，播放整列播
  Widget _historyCard(
    BuildContext context,
    List<MusicHistoryEntry> history,
  ) {
    final cover = history
        .map((e) => e.cover)
        .firstWhere((c) => c.isNotEmpty, orElse: () => '');
    return _cardShell(
      cover: cover,
      coverIcon: Icons.history_rounded,
      name: '播放历史',
      count: history.length,
      onTap: () => unawaited(
        goInstant<void>(() => const MusicLibraryPage(initialTab: 2)),
      ),
      actions: [
        _cardAction(
          icon: Icons.play_arrow_rounded,
          label: '播放',
          onTap: () => unawaited(_playHistory(history)),
        ),
        _modeAction(favorites: false),
      ],
    );
  }

  /// 历史整列入队（同音乐库历史分区口径）：洛雪轨占位懒解析、
  /// 点中曲先实解析，本地/收藏轨原样入队
  Future<void> _playHistory(List<MusicHistoryEntry> history) async {
    if (history.isEmpty) {
      SmartDialog.showToast('还没有播放历史');
      return;
    }
    final c0 = MusicController.to;
    final prevMode = c0.mode.value;
    final prevShuffle = c0.shuffle.value;
    c0.applyCardMode(favorites: false);
    final index =
        c0.historyCardMode.value == 3 ? Random().nextInt(history.length) : 0;
    final intent = c0.beginPlayIntent();
    try {
      final tapped = history[index];
      MusicTrack? resolvedTrack;
      final lx = tapped.lx;
      if (lx != null) {
        final resolved = await LxSourceService.to
            .resolveMusicUrl(lx, lxDegradedQuality(lx),
                cancelSignal:
                    MusicController.to.playIntentCancelSignal);
        resolvedTrack = lxTrackOf(lx, resolved: resolved);
      }
      if (!c0.playIntentCurrent(intent)) {
        // 预解析期间暂停/切影视/点别的歌：放弃起播并恢复方式
        c0.selectPlayMode(prevMode, shuffle: prevShuffle, remind: false);
        return;
      }
      final tracks = [
        for (var i = 0; i < history.length; i++)
          if (i == index && resolvedTrack != null)
            resolvedTrack
          else if (history[i].lx != null)
            lxTrackOf(history[i].lx!)
          else
            history[i].track!.asPendingIfResolvable(),
      ];
      await c0.openFromTracks(tracks, startIndex: index);
      SmartDialog.showToast('正在播放：${tapped.title}');
    } catch (e) {
      // 解析失败恢复原全局方式，不让失败改方式；
      // 意图被取消（暂停/切影视）不弹错误
      c0.selectPlayMode(prevMode, shuffle: prevShuffle, remind: false);
      if (c0.playIntentCurrent(intent)) {
        SmartDialog.showToast('$e');
      }
    }
  }

  Widget _playlistCard(BuildContext context, UserPlaylist entry) {
    return _cardShell(
      cover: entry.cover,
      name: entry.name,
      count: entry.songs.length,
      onTap: () => unawaited(
        goInstant<void>(() => UserPlaylistDetailPage(playlistId: entry.id)),
      ),
      actions: [
        _cardAction(
          icon: Icons.play_arrow_rounded,
          label: '播放',
          onTap: () => unawaited(_playPlaylist(entry)),
        ),
        _cardAction(
          icon: Icons.edit_outlined,
          label: '编辑',
          onTap: () => unawaited(showEditPlaylistDialog(context, entry)),
        ),
        _cardAction(
          icon: Icons.delete_outline_rounded,
          label: '删除',
          onTap: () => unawaited(confirmDeletePlaylist(context, entry)),
        ),
        _cardAction(
          icon: Icons.ios_share_rounded,
          label: '导出',
          onTap: () => unawaited(shareExportPlaylist(entry)),
        ),
      ],
    );
  }

  Future<void> _playPlaylist(UserPlaylist entry) async {
    try {
      await playUserPlaylist(
        entry,
        shuffle: false,
        play: playLxList,
      );
    } catch (e) {
      SmartDialog.showToast('$e');
    }
  }

  Widget _cardShell({
    required String cover,
    required String name,
    required int count,
    required VoidCallback onTap,
    required List<Widget> actions,
    IconData coverIcon = Icons.queue_music_rounded,
    Color? coverIconColor,
  }) {
    return DsFocusable(
      showBadge: false,
      borderRadius: 16,
      descendantsFocusable: true,
      onActivate: onTap,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: AppColors.bgSurface,
            borderRadius: BorderRadius.circular(16),
            border: AppColors.cardBorder,
            boxShadow: AppColors.cardShadow,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: SizedBox.expand(
                    child: cover.isEmpty
                        ? ColoredBox(
                            color: AppColors.bgHover,
                            child: Icon(
                              coverIcon,
                              size: 44,
                              color: coverIconColor ?? AppColors.text3,
                            ),
                          )
                        : LxCoverBox(cover: cover, size: 200, title: name),
                  ),
                ),
              ),
              const SizedBox(height: 9),
              Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w600,
                  color: AppColors.text1,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                '$count 首歌曲',
                style: TextStyle(fontSize: 12, color: AppColors.text3),
              ),
              const SizedBox(height: 6),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: actions,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 播放方式钮（收藏/历史卡，xu 2026-12-15）：图标在上、
  /// 汉字在下，点按四档轮换（顺序/列表循环/单曲循环/随机）。
  /// 两卡独立：各读各的卡方式、只轮换自己那张，互不影响；
  /// 点卡片「播放」才把该卡方式套到队列
  Widget _modeAction({required bool favorites}) {
    final c = MusicController.to;
    return Obx(() {
      // 同步段读 Rx 注册依赖（只读本卡的方式）
      final idx = favorites ? c.favCardMode.value : c.historyCardMode.value;
      return _cardAction(
        icon: MusicController.cardModeIcons[idx],
        label: MusicController.cardModeTitles[idx],
        onTap: () => c.cycleCardMode(favorites: favorites),
      );
    });
  }

  Widget _cardAction({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 3),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 19, color: AppColors.text2),
            const SizedBox(height: 1),
            Text(
              label,
              style: TextStyle(fontSize: 10.5, color: AppColors.text3),
            ),
          ],
        ),
      ),
    );
  }
}
