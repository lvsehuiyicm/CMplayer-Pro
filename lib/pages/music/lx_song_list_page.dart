import 'dart:async' show unawaited;

import 'package:ds_player/common/widgets/dialog_actions.dart';
import 'package:ds_player/pages/music/widgets/download_sheet.dart';
import 'package:ds_player/pages/music/widgets/lx_playlist_widgets.dart';
import 'package:ds_player/pages/music/widgets/lx_song_actions.dart';
import 'package:ds_player/services/music/lx_chart_service.dart';
import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/services/music/music_user_library_service.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 歌曲列表页：平台榜单/推荐歌单（[LxSongListPage.fromRef]，
/// 进页拉歌曲）与自建歌单（[LxSongListPage.fromCustom]，读本地
/// 歌单服务）共用。点歌整列入队播放，行尾菜单加入歌单/下载。
class LxSongListPage extends StatefulWidget {
  const LxSongListPage.fromRef({super.key, required LxPlaylistRef this.ref})
      : customId = null;

  const LxSongListPage.fromCustom({super.key, required String this.customId})
      : ref = null;

  final LxPlaylistRef? ref;
  final String? customId;

  @override
  State<LxSongListPage> createState() => _LxSongListPageState();
}

class _LxSongListPageState extends State<LxSongListPage> {
  List<LxMusicInfo> _songs = const [];
  bool _loading = false;
  String _error = '';
  String _resolvingKey = '';

  bool get _isCustom => widget.customId != null;

  @override
  void initState() {
    super.initState();
    if (!_isCustom) unawaited(_load());
  }

  Future<void> _load() async {
    final ref = widget.ref;
    if (ref == null || _loading) return;
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      final songs = await LxChartService.fetchSongs(ref);
      if (!mounted) return;
      setState(() {
        _songs = songs;
        _loading = false;
        if (songs.isEmpty) _error = '这个歌单暂时没有歌曲';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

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

  @override
  Widget build(BuildContext context) {
    if (_isCustom) {
      return Obx(() {
        final svc = MusicUserLibraryService.to;
        final lists = List<UserPlaylist>.of(svc.playlists);
        UserPlaylist? entry;
        for (final e in lists) {
          if (e.id == widget.customId) entry = e;
        }
        if (entry == null) {
          return Scaffold(
            backgroundColor: AppBackground.scaffoldColor,
            appBar: AppBar(toolbarHeight: 48, title: const Text('歌单')),
            body: Center(
              child: Text('歌单已删除',
                  style: TextStyle(fontSize: 13, color: AppColors.text3)),
            ),
          );
        }
        return _scaffold(
          title: entry.name,
          cover: entry.cover,
          subtitle: '我的歌单 · ${entry.songs.length} 首',
          songs: entry.songs,
          custom: entry,
        );
      });
    }
    final ref = widget.ref!;
    return _scaffold(
      title: ref.name,
      cover: ref.cover.isNotEmpty
          ? ref.cover
          : (_songs.isNotEmpty ? _songs.first.img : ''),
      subtitle: [
        ref.platformName,
        if (ref.isChart) '排行榜' else '推荐歌单',
        if (_songs.isNotEmpty) '${_songs.length} 首',
        if (ref.playCount > 0) '播放 ${playCountText(ref.playCount)}',
      ].join(' · '),
      songs: _songs,
    );
  }

  Widget _scaffold({
    required String title,
    required String cover,
    required String subtitle,
    required List<LxMusicInfo> songs,
    UserPlaylist? custom,
  }) {
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      appBar: AppBar(
        toolbarHeight: 48,
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            icon: const Icon(Icons.download_outlined, size: 20),
            tooltip: '下载管理',
            onPressed: () => unawaited(showDownloadSheet(context)),
          ),
          if (custom != null)
            PopupMenuButton<String>(
              tooltip: '歌单管理',
              onSelected: (action) =>
                  unawaited(_onCustomAction(custom, action)),
              itemBuilder: (menuContext) => const [
                PopupMenuItem(value: 'rename', child: Text('重命名歌单')),
                PopupMenuItem(value: 'delete', child: Text('删除歌单')),
              ],
            ),
        ],
      ),
      body: Column(
        children: [
          _header(cover, subtitle, songs),
          Expanded(child: _body(songs, custom)),
        ],
      ),
    );
  }

  Widget _header(String cover, String subtitle, List<LxMusicInfo> songs) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
      child: Row(
        children: [
          LxCoverBox(cover: cover, size: 64),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  subtitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12.5, color: AppColors.text2),
                ),
                const SizedBox(height: 8),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.primary,
                    foregroundColor: AppColors.bgSurface,
                  ),
                  icon: const Icon(Icons.play_arrow_rounded, size: 18),
                  label: const Text('播放全部'),
                  onPressed: songs.isEmpty
                      ? null
                      : () => unawaited(_play(songs, 0)),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _body(List<LxMusicInfo> songs, UserPlaylist? custom) {
    if (!_isCustom && _loading && songs.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (songs.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _isCustom
                    ? '歌单里还没有歌\n在搜索、榜单或播放页点「加入歌单」添加'
                    : (_error.isEmpty ? '暂无歌曲' : _error),
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: AppColors.text3),
              ),
              if (!_isCustom && _error.isNotEmpty) ...[
                const SizedBox(height: 12),
                OutlinedButton(
                  onPressed: () => unawaited(_load()),
                  child: const Text('重试'),
                ),
              ],
            ],
          ),
        ),
      );
    }
    return ListView.builder(
      padding: EdgeInsets.fromLTRB(
          12, 8, 12, 90 + MediaQuery.paddingOf(context).bottom),
      itemCount: songs.length,
      itemBuilder: (context, i) {
        final info = songs[i];
        return LxSongTile(
          info: info,
          index: i,
          resolving: _resolvingKey == info.dedupeKey,
          onTap: () => unawaited(_play(songs, i)),
          onRemove: custom == null
              ? null
              : () {
                  MusicUserLibraryService.to.removeSong(custom.id, info);
                  SmartDialog.showToast('已从歌单移除：${info.name}');
                },
        );
      },
    );
  }

  Future<void> _onCustomAction(UserPlaylist entry, String action) async {
    final svc = MusicUserLibraryService.to;
    if (action == 'rename') {
      final name = await showPlaylistNameDialog(
        context,
        title: '重命名歌单',
        initial: entry.name,
      );
      if (name != null && name.isNotEmpty) {
        svc.renamePlaylist(entry.id, name);
      }
      return;
    }
    if (action != 'delete') return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除歌单', style: TextStyle(fontSize: 16)),
        content: Text('「${entry.name}」将被删除，里面的歌不会下载或收藏。'),
        actions: [
          dialogActionRow([
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('删除'),
            ),
          ]),
        ],
      ),
    );
    if (confirmed == true) {
      svc.deletePlaylist(entry.id);
      if (mounted) Navigator.of(context).pop();
    }
  }
}
