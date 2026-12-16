import 'dart:async' show unawaited;

import 'package:ds_player/common/t4_image.dart';
import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/common/widgets/dialog_actions.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/pages/music/widgets/download_sheet.dart';
import 'package:ds_player/pages/music/widgets/playlist_dialogs.dart';
import 'package:ds_player/services/music/lx_chart_service.dart';
import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/services/music/lx_source_service.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/services/music/music_download_service.dart';
import 'package:ds_player/services/music/music_track.dart';
import 'package:ds_player/services/music/music_user_library_service.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 洛雪歌曲共享动作（搜索/榜单/歌单/历史共用）：整列入队播放、
/// 加入自建歌单、按所选音质解析后下载。

/// 所选音质该曲不支持时取其最高可用档（与搜歌页点播同口径）
String lxDegradedQuality(LxMusicInfo info, [String? wanted]) =>
    lxPickQuality(info.qualitys, wanted ?? Pref.lxMusicQuality);

/// 歌曲 → 轨道：[resolved] 非空为已解析直链轨，否则洛雪占位轨
/// （pending + lxInfo，播到才解析；url 存平台标识仅作 id 种子）
MusicTrack lxTrackOf(LxMusicInfo info, {LxMusicUrlResult? resolved}) {
  final quality = Pref.lxMusicQuality;
  var cover = info.img;
  if (cover.isEmpty && (resolved?.pic?.isNotEmpty ?? false)) {
    cover = resolved!.pic!;
  }
  if (resolved != null) {
    return MusicTrack(
      id: musicTrackId(resolved.url),
      url: resolved.url,
      headers: resolved.headers,
      title: info.name,
      artist: info.singer,
      cover: cover.isEmpty ? null : cover,
      durationMs: info.durationSec * 1000,
      audioExt: musicAudioExtOf(resolved.url) ?? '',
      siteName: LxPlatform.nameOf(info.source),
      lrc: resolved.lyric ?? '',
      lxInfo: info,
      lxQuality: quality,
    );
  }
  final seed = 'lx://${info.source}/${info.songmid}';
  return MusicTrack(
    id: musicTrackId(seed),
    url: seed,
    title: info.name,
    artist: info.singer,
    cover: cover.isEmpty ? null : cover,
    durationMs: info.durationSec * 1000,
    siteName: LxPlatform.nameOf(info.source),
    pending: PendingResolve(url: seed),
    lxInfo: info,
    lxQuality: quality,
  );
}

/// 整列入队播放：点中曲先实解析（失败抛错给调用方提示，不换队），
/// 其余为洛雪占位轨播到才懒解析，顺序/循环/随机作用在整列上。
/// 歌词缺失由 MusicController 起播后后台补（音源 + 平台兜底）。
Future<void> playLxList(List<LxMusicInfo> infos, int startIndex) async {
  if (infos.isEmpty) return;
  final info = infos[startIndex.clamp(0, infos.length - 1)];
  // 预解析在队列代际之外：期间暂停/切影视/点别的歌，
  // 解析回来不得再起播（意图代际，审计中等项）
  final intent = MusicController.to.beginPlayIntent();
  final LxMusicUrlResult resolved;
  try {
    resolved = await LxSourceService.to.resolveMusicUrl(
        info, lxDegradedQuality(info),
        cancelSignal: MusicController.to.playIntentCancelSignal);
  } catch (_) {
    if (!MusicController.to.playIntentCurrent(intent)) return;
    rethrow;
  }
  if (!MusicController.to.playIntentCurrent(intent)) return;
  final tracks = [
    for (var i = 0; i < infos.length; i++)
      lxTrackOf(infos[i], resolved: i == startIndex ? resolved : null),
  ];
  await MusicController.to.openFromTracks(tracks, startIndex: startIndex);
  SmartDialog.showToast('正在播放：${info.name}');
}

/// 下载一首洛雪歌：按所选音质（按曲降级）解析直链后入下载队列，
/// 歌词尽力随附落盘同名 .lrc；完成后进本地分区（下载服务闭环）。
/// 返回是否已入队；失败抛错给调用方提示。
Future<bool> downloadLxSong(LxMusicInfo info) async {
  if (info.source == LxPlatform.local) {
    SmartDialog.showToast('这首已经在本地了');
    return false;
  }
  // 下载音质单独设置（'' = 跟随点播音质），按曲可用档位降级
  final wanted = Pref.musicDownloadQuality;
  final quality = lxDegradedQuality(info, wanted.isEmpty ? null : wanted);
  final resolved =
      await LxSourceService.to.resolveMusicUrl(info, quality);
  var lyric = resolved.lyric ?? '';
  if (lyric.isEmpty) {
    final fetched = await LxSourceService.to.fetchLyric(info) ??
        await LxChartService.fetchPlatformLyric(info);
    lyric = fetched?.lyric ?? '';
  }
  // 直链无后缀（中转链）时按音质推落盘扩展名，免文件名尾巴空后缀
  final ext = musicAudioExtOf(resolved.url) ??
      (quality.startsWith('flac') ? 'flac' : 'mp3');
  final track = MusicTrack(
    id: musicTrackId(resolved.url),
    url: resolved.url,
    headers: resolved.headers,
    title: info.name,
    artist: info.singer,
    cover: info.img.isEmpty ? resolved.pic : info.img,
    durationMs: info.durationSec * 1000,
    audioExt: ext,
    siteName: LxPlatform.nameOf(info.source),
    lrc: lyric,
    lxInfo: info,
    lxQuality: quality,
  );
  final accepted = await MusicDownloadService.to.enqueue(track);
  if (accepted) {
    SmartDialog.showToast('已加入下载：${info.name}');
  }
  return accepted;
}

/// 歌单名输入弹窗（新建/重命名共用），取消返回 null
Future<String?> showPlaylistNameDialog(
  BuildContext context, {
  required String title,
  String initial = '',
}) {
  final controller = TextEditingController(text: initial);
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title, style: const TextStyle(fontSize: 16)),
      content: ClearableTextField(
        controller: controller,
        autofocus: true,
        decoration: const InputDecoration(hintText: '歌单名字'),
        textInputAction: TextInputAction.done,
        onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
      ),
      actions: [
        dialogActionRow([
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
            child: const Text('确定'),
          ),
        ]),
      ],
    ),
  );
}

/// 「加入歌单」底部面板：选已有自建歌单或新建后加入
Future<void> showAddToPlaylistSheet(
    BuildContext context, LxMusicInfo info) async {
  await showAppSheetBox<void>(
    context,
    backgroundColor: AppColors.bgSurface,
    builder: (sheetContext) {
      final svc = MusicUserLibraryService.to;
      return SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(sheetContext).size.height * 0.62,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 38,
                height: 4,
                margin: const EdgeInsets.only(top: 10, bottom: 6),
                decoration: BoxDecoration(
                  color: AppColors.border,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Row(
                  children: [
                    Text(
                      '加入歌单',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        color: AppColors.text1,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        info.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style:
                            TextStyle(fontSize: 12, color: AppColors.text3),
                      ),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: Obx(() {
                  final lists = List<UserPlaylist>.of(svc.playlists);
                  return ListView(
                    shrinkWrap: true,
                    padding: const EdgeInsets.only(bottom: 8),
                    children: [
                      ListTile(
                        leading: Icon(Icons.add_rounded,
                            color: AppColors.primary),
                        title: const Text('新建歌单'),
                        onTap: () async {
                          final created =
                              await showCreatePlaylistDialog(sheetContext);
                          if (created == null) return;
                          svc.addSong(created.id, info);
                          if (sheetContext.mounted) {
                            Navigator.of(sheetContext).pop();
                          }
                          SmartDialog.showToast('已加入「${created.name}」');
                        },
                      ),
                      for (final pl in lists)
                        ListTile(
                          leading: _playlistCover(pl.cover),
                          title: Text(pl.name,
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: Text('${pl.songs.length} 首'),
                          onTap: () {
                            final added = svc.addSong(pl.id, info);
                            Navigator.of(sheetContext).pop();
                            SmartDialog.showToast(added
                                ? '已加入「${pl.name}」'
                                : '「${info.name}」已在「${pl.name}」里');
                          },
                        ),
                    ],
                  );
                }),
              ),
            ],
          ),
        ),
      );
    },
  );
}

Widget _playlistCover(String cover) {
  return ClipRRect(
    borderRadius: BorderRadius.circular(8),
    child: SizedBox(
      width: 42,
      height: 42,
      child: cover.isEmpty
          ? ColoredBox(
              color: AppColors.bgHover,
              child: Icon(Icons.queue_music_rounded,
                  color: AppColors.text3, size: 20),
            )
          : T4Image(cover, width: 42, height: 42, cacheWidth: 126),
    ),
  );
}

/// 歌曲行（榜单/歌单/搜索共用形态）：封面 + 歌名/歌手·专辑·时长 +
/// 无损标 + 行尾菜单（加入歌单/下载[/移除]）。[index] 非空时行首显序号。
class LxSongTile extends StatelessWidget {
  const LxSongTile({
    super.key,
    required this.info,
    required this.onTap,
    this.index,
    this.resolving = false,
    this.onRemove,
  });

  final LxMusicInfo info;
  final VoidCallback onTap;
  final int? index;
  final bool resolving;

  /// 自建歌单内移除本曲（非空时菜单多一项）
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final subtitle = [
      if (info.singer.isNotEmpty) info.singer,
      if (info.albumName.isNotEmpty) info.albumName,
      if (info.interval.isNotEmpty) info.interval,
    ].join(' · ');
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: DsFocusable(
        showBadge: false,
        borderRadius: 12,
        descendantsFocusable: true,
        onActivate: onTap,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: AppColors.bgSurface,
              borderRadius: BorderRadius.circular(12),
              border: AppColors.cardBorder,
              boxShadow: AppColors.cardShadow,
            ),
            child: Row(
              children: [
                if (index != null) ...[
                  SizedBox(
                    width: 26,
                    child: Text(
                      '${index! + 1}',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: index! < 3
                            ? AppColors.primary
                            : AppColors.text3,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: SizedBox(
                    width: 48,
                    height: 48,
                    child: info.img.isEmpty
                        ? ColoredBox(
                            color: AppColors.bgHover,
                            child: Icon(Icons.music_note_outlined,
                                color: AppColors.text3),
                          )
                        : T4Image(info.img,
                            width: 48, height: 48, cacheWidth: 144),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        info.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: AppColors.text1,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style:
                            TextStyle(fontSize: 12, color: AppColors.text2),
                      ),
                    ],
                  ),
                ),
                if (info.qualitys.contains('flac'))
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: Text('无损',
                        style:
                            TextStyle(fontSize: 11, color: AppColors.gold)),
                  ),
                if (resolving)
                  const SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                else
                  PopupMenuButton<String>(
                    tooltip: '更多',
                    icon: Icon(Icons.more_vert_rounded,
                        size: 20, color: AppColors.text2),
                    onSelected: (action) =>
                        unawaited(_onAction(context, action)),
                    itemBuilder: (menuContext) => [
                      const PopupMenuItem(
                        value: 'add',
                        child: ListTile(
                          leading: Icon(Icons.playlist_add_rounded),
                          title: Text('加入歌单'),
                          contentPadding: EdgeInsets.zero,
                        ),
                      ),
                      const PopupMenuItem(
                        value: 'download',
                        child: ListTile(
                          leading: Icon(Icons.download_outlined),
                          title: Text('下载'),
                          contentPadding: EdgeInsets.zero,
                        ),
                      ),
                      if (onRemove != null)
                        const PopupMenuItem(
                          value: 'remove',
                          child: ListTile(
                            leading: Icon(Icons.remove_circle_outline),
                            title: Text('从歌单移除'),
                            contentPadding: EdgeInsets.zero,
                          ),
                        ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _onAction(BuildContext context, String action) async {
    switch (action) {
      case 'add':
        await showAddToPlaylistSheet(context, info);
      case 'download':
        try {
          final accepted = await downloadLxSong(info);
          if (accepted && context.mounted) {
            unawaited(showDownloadSheet(context));
          }
        } catch (e) {
          SmartDialog.showToast('$e');
        }
      case 'remove':
        onRemove?.call();
    }
  }
}
