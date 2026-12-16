import 'dart:async' show unawaited;

import 'package:ds_player/pages/music/widgets/download_sheet.dart';
import 'package:ds_player/pages/music/widgets/lx_playlist_widgets.dart';
import 'package:ds_player/pages/music/widgets/lx_song_actions.dart';
import 'package:ds_player/pages/music/widgets/playlist_dialogs.dart';
import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/services/music/music_user_library_service.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 自建歌单详情（Pro 0.0.10，xu 录屏样式）：渐变头 + 封面 +
/// 歌单名/描述/N首歌曲 + 播放全部/随机播放，歌曲列表点播
/// 整列入队，行尾可移除；空歌单显示「歌单为空」。
class UserPlaylistDetailPage extends StatefulWidget {
  const UserPlaylistDetailPage({super.key, required this.playlistId});

  final String playlistId;

  @override
  State<UserPlaylistDetailPage> createState() =>
      _UserPlaylistDetailPageState();
}

class _UserPlaylistDetailPageState extends State<UserPlaylistDetailPage> {
  String _resolvingKey = '';

  Future<void> _play(List<LxMusicInfo> songs, int index) async {
    if (_resolvingKey.isNotEmpty || songs.isEmpty) return;
    setState(() => _resolvingKey = songs[index].dedupeKey);
    SmartDialog.showToast('正在播放：${songs[index].name}');
    try {
      await playLxList(songs, index);
    } catch (e) {
      SmartDialog.showToast('$e');
    } finally {
      if (mounted) setState(() => _resolvingKey = '');
    }
  }

  Future<void> _playAll(UserPlaylist entry, {required bool shuffle}) async {
    try {
      await playUserPlaylist(entry, shuffle: shuffle, play: _play);
    } catch (e) {
      SmartDialog.showToast('$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final lists = List<UserPlaylist>.of(
        MusicUserLibraryService.to.playlists,
      );
      UserPlaylist? entry;
      for (final e in lists) {
        if (e.id == widget.playlistId) entry = e;
      }
      if (entry == null) {
        return Scaffold(
          backgroundColor: AppBackground.scaffoldColor,
          appBar: AppBar(toolbarHeight: 48, title: const Text('歌单')),
          body: Center(
            child: Text(
              '歌单已删除',
              style: TextStyle(fontSize: 13, color: AppColors.text3),
            ),
          ),
        );
      }
      final playlist = entry;
      return Scaffold(
        backgroundColor: AppBackground.scaffoldColor,
        appBar: AppBar(
          toolbarHeight: 48,
          title: const Text('歌单'),
          actions: [
            IconButton(
              icon: const Icon(Icons.download_outlined, size: 20),
              tooltip: '下载管理',
              onPressed: () => unawaited(showDownloadSheet(context)),
            ),
            PopupMenuButton<String>(
              tooltip: '歌单管理',
              onSelected: (action) =>
                  unawaited(_onAction(context, playlist, action)),
              itemBuilder: (menuContext) => const [
                PopupMenuItem(value: 'edit', child: Text('编辑歌单')),
                PopupMenuItem(value: 'export', child: Text('导出歌单')),
                PopupMenuItem(value: 'delete', child: Text('删除歌单')),
              ],
            ),
          ],
        ),
        body: Column(
          children: [
            _header(playlist),
            Expanded(child: _body(playlist)),
          ],
        ),
      );
    });
  }

  Widget _header(UserPlaylist entry) {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 10, 16, 6),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            AppColors.primary.withValues(alpha: 0.85),
            AppColors.primary.withValues(alpha: 0.45),
          ],
        ),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              LxCoverBox(cover: entry.cover, size: 84, title: entry.name),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      entry.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 19,
                        fontWeight: FontWeight.w700,
                        color: Colors.white,
                      ),
                    ),
                    if (entry.description.isNotEmpty) ...[
                      const SizedBox(height: 5),
                      Text(
                        entry.description,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          color: Colors.white.withValues(alpha: 0.85),
                        ),
                      ),
                    ],
                    const SizedBox(height: 7),
                    Text(
                      '${entry.songs.length} 首歌曲',
                      style: TextStyle(
                        fontSize: 12.5,
                        color: Colors.white.withValues(alpha: 0.9),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: Colors.white,
                    foregroundColor: AppColors.primary,
                  ),
                  icon: const Icon(Icons.play_arrow_rounded, size: 19),
                  label: const Text('播放全部'),
                  onPressed: entry.songs.isEmpty
                      ? null
                      : () => unawaited(_playAll(entry, shuffle: false)),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: BorderSide(
                      color: Colors.white.withValues(alpha: 0.8),
                    ),
                  ),
                  icon: const Icon(Icons.shuffle_rounded, size: 18),
                  label: const Text('随机播放'),
                  onPressed: entry.songs.isEmpty
                      ? null
                      : () => unawaited(_playAll(entry, shuffle: true)),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _body(UserPlaylist entry) {
    if (entry.songs.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.queue_music_rounded,
                size: 44,
                color: AppColors.text3,
              ),
              const SizedBox(height: 10),
              Text(
                '歌单为空',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: AppColors.text2,
                ),
              ),
              const SizedBox(height: 5),
              Text(
                '在搜索、榜单或播放页点「加入歌单」添加歌曲',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12.5, color: AppColors.text3),
              ),
            ],
          ),
        ),
      );
    }
    return ListView.builder(
      padding: EdgeInsets.fromLTRB(
        12,
        8,
        12,
        90 + MediaQuery.paddingOf(context).bottom,
      ),
      itemCount: entry.songs.length,
      itemBuilder: (context, i) {
        final info = entry.songs[i];
        return LxSongTile(
          info: info,
          index: i,
          resolving: _resolvingKey == info.dedupeKey,
          onTap: () => unawaited(_play(entry.songs, i)),
          onRemove: () {
            MusicUserLibraryService.to.removeSong(entry.id, info);
            SmartDialog.showToast('已从歌单移除：${info.name}');
          },
        );
      },
    );
  }

  Future<void> _onAction(
    BuildContext context,
    UserPlaylist entry,
    String action,
  ) async {
    switch (action) {
      case 'edit':
        await showEditPlaylistDialog(context, entry);
      case 'export':
        await shareExportPlaylist(entry);
      case 'delete':
        final deleted = await confirmDeletePlaylist(context, entry);
        if (deleted && context.mounted) Navigator.of(context).pop();
    }
  }
}
