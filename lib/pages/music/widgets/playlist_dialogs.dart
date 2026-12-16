import 'dart:convert' show utf8;
import 'dart:io' show File;

import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/common/widgets/dialog_actions.dart';
import 'package:ds_player/models/common/play_repeat_mode.dart';
import 'package:ds_player/services/music/lx_chart_service.dart';
import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/services/music/music_user_library_service.dart';
import 'package:ds_player/services/music/playlist_import.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

/// 歌单弹窗组（Pro 0.0.10，xu 录屏样式）：新建/编辑歌单
/// （歌单名称 + 歌单描述可选）、导入三选一（从当前播放列表 /
/// 从本地歌单文件 / 从网络歌单）、导出分享 JSON。

/// 新建歌单：返回新建的歌单，取消返回 null
Future<UserPlaylist?> showCreatePlaylistDialog(BuildContext context) async {
  final result = await _showNameDescDialog(context, title: '新建歌单');
  if (result == null) return null;
  final created = MusicUserLibraryService.to.createPlaylist(
    result.$1,
    description: result.$2,
  );
  SmartDialog.showToast('已创建歌单「${created.name}」');
  return created;
}

/// 编辑歌单（名称 + 描述），保存后 toast
Future<void> showEditPlaylistDialog(
  BuildContext context,
  UserPlaylist entry,
) async {
  final result = await _showNameDescDialog(
    context,
    title: '编辑歌单',
    initialName: entry.name,
    initialDesc: entry.description,
    confirmText: '保存',
  );
  if (result == null) return;
  MusicUserLibraryService.to.updatePlaylist(
    entry.id,
    name: result.$1,
    description: result.$2,
  );
  SmartDialog.showToast('歌单已保存');
}

/// 歌单名称 + 描述输入弹窗，取消返回 null，名称为空不给确定
Future<(String, String)?> _showNameDescDialog(
  BuildContext context, {
  required String title,
  String initialName = '',
  String initialDesc = '',
  String confirmText = '创建',
}) {
  final nameController = TextEditingController(text: initialName);
  final descController = TextEditingController(text: initialDesc);
  return showDialog<(String, String)>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title, style: const TextStyle(fontSize: 16)),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ClearableTextField(
            controller: nameController,
            autofocus: true,
            decoration: const InputDecoration(
              labelText: '歌单名称',
              hintText: '给歌单起个名字',
            ),
            textInputAction: TextInputAction.next,
          ),
          const SizedBox(height: 12),
          ClearableTextField(
            controller: descController,
            decoration: const InputDecoration(
              labelText: '歌单描述（可选）',
              hintText: '简单介绍一下这个歌单',
            ),
            maxLines: 2,
            textInputAction: TextInputAction.done,
          ),
        ],
      ),
      actions: [
        dialogActionRow([
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              final name = nameController.text.trim();
              if (name.isEmpty) {
                SmartDialog.showToast('歌单名称不能为空');
                return;
              }
              Navigator.of(ctx).pop((name, descController.text.trim()));
            },
            child: Text(confirmText),
          ),
        ]),
      ],
    ),
  );
}

/// 导入歌单：选择导入方式（三选一）
Future<void> showImportPlaylistDialog(BuildContext context) async {
  final choice = await showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('选择导入方式', style: TextStyle(fontSize: 16)),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _importOption(
            ctx,
            value: 'queue',
            icon: Icons.queue_music_rounded,
            title: '从当前播放列表',
            subtitle: '把正在播放的队列存成歌单',
          ),
          _importOption(
            ctx,
            value: 'file',
            icon: Icons.folder_open_rounded,
            title: '从本地歌单文件',
            subtitle: '选择 .json / .cmpl / .cpl 歌单文件',
          ),
          _importOption(
            ctx,
            value: 'network',
            icon: Icons.cloud_download_outlined,
            title: '从网络歌单',
            subtitle: '粘贴网易云/QQ/酷我/酷狗歌单链接或 id',
          ),
        ],
      ),
      actions: [
        dialogActionRow([
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
        ]),
      ],
    ),
  );
  if (choice == null || !context.mounted) return;
  switch (choice) {
    case 'queue':
      await _importFromQueue(context);
    case 'file':
      await _importFromFile(context);
    case 'network':
      await _importFromNetwork(context);
  }
}

Widget _importOption(
  BuildContext ctx, {
  required String value,
  required IconData icon,
  required String title,
  required String subtitle,
}) {
  return ListTile(
    contentPadding: EdgeInsets.zero,
    leading: Icon(icon, color: AppColors.primary),
    title: Text(title, style: const TextStyle(fontSize: 15)),
    subtitle: Text(
      subtitle,
      style: TextStyle(fontSize: 12, color: AppColors.text3),
    ),
    onTap: () => Navigator.of(ctx).pop(value),
  );
}

/// 从当前播放列表导入：队列里洛雪轨存成歌单（本地轨无法跨机
/// 解析，不计入并如实说明）
Future<void> _importFromQueue(BuildContext context) async {
  final tracks = MusicController.to.queue;
  final songs = <LxMusicInfo>[
    for (final t in tracks)
      if (t.lxInfo != null) t.lxInfo!,
  ];
  if (songs.isEmpty) {
    SmartDialog.showToast(
      tracks.isEmpty ? '当前播放列表是空的' : '当前列表没有可保存的网络歌曲',
    );
    return;
  }
  final nameController = TextEditingController(text: '我的播放列表');
  final name = await showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('保存为歌单', style: TextStyle(fontSize: 16)),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '共 ${songs.length} 首歌曲',
            style: TextStyle(fontSize: 13, color: AppColors.text2),
          ),
          const SizedBox(height: 12),
          ClearableTextField(
            controller: nameController,
            autofocus: true,
            decoration: const InputDecoration(
              labelText: '歌单名称',
              hintText: '输入歌单名称',
            ),
            textInputAction: TextInputAction.done,
          ),
        ],
      ),
      actions: [
        dialogActionRow([
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.of(ctx).pop(nameController.text.trim()),
            child: const Text('保存'),
          ),
        ]),
      ],
    ),
  );
  if (name == null || name.isEmpty) return;
  final created = MusicUserLibraryService.to.createPlaylist(
    name,
    songs: songs,
  );
  SmartDialog.showToast(
    '已保存「${created.name}」，共 ${created.songs.length} 首',
  );
}

/// 从本地歌单文件导入（.json/.cmpl/.cpl，多歌单文件全导）
Future<void> _importFromFile(BuildContext context) async {
  final picked = await FilePicker.pickFiles(
    type: FileType.custom,
    allowedExtensions: ['json', 'cmpl', 'cpl'],
  );
  if (picked.isEmpty) return;
  final path = picked.first.path;
  if (path == null) {
    SmartDialog.showToast('读不到这个文件');
    return;
  }
  try {
    final text = await File(path).readAsString();
    final result = PlaylistImport.parse(
      text,
      fallbackName: p.basenameWithoutExtension(path),
    );
    final svc = MusicUserLibraryService.to;
    var totalSongs = 0;
    for (final pl in result.playlists) {
      final created = svc.createPlaylist(
        pl.name,
        description: pl.description,
        songs: pl.songs,
      );
      totalSongs += created.songs.length;
    }
    final skippedNote =
        result.skipped > 0 ? '，跳过 ${result.skipped} 首无法识别的歌' : '';
    SmartDialog.showToast(
      result.playlists.length == 1
          ? '已导入「${result.playlists.first.name}」，共 $totalSongs 首$skippedNote'
          : '已导入 ${result.playlists.length} 个歌单，共 $totalSongs 首$skippedNote',
    );
  } catch (e) {
    SmartDialog.showToast('导入失败：$e');
  }
}

/// 从网络歌单导入：平台选择 + 链接/id，拉到后存为自建歌单
Future<void> _importFromNetwork(BuildContext context) async {
  var platform = LxPlatform.wy;
  final inputController = TextEditingController();
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) => AlertDialog(
        title: const Text('从网络歌单导入', style: TextStyle(fontSize: 16)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                // 咪咕歌单无可用端点，不再给必失败的选项
                // （审计：咪咕必失败）；粘贴链接会自动认平台
                for (final key in const [
                  LxPlatform.wy,
                  LxPlatform.tx,
                  LxPlatform.kw,
                  LxPlatform.kg,
                ])
                  ChoiceChip(
                    label: Text(LxPlatform.fullNameOf(key)),
                    selected: platform == key,
                    onSelected: (_) => setState(() => platform = key),
                  ),
              ],
            ),
            const SizedBox(height: 14),
            ClearableTextField(
              controller: inputController,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: '歌单链接或 id',
                hintText: '粘贴歌单链接，或直接填歌单 id',
              ),
              textInputAction: TextInputAction.done,
            ),
          ],
        ),
        actions: [
          dialogActionRow([
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('导入'),
            ),
          ]),
        ],
      ),
    ),
  );
  if (confirmed != true) return;
  final input = inputController.text.trim();
  if (input.isEmpty) {
    SmartDialog.showToast('请粘贴歌单链接或 id');
    return;
  }
  // 按链接域名自动认平台（审计：歌单导入丢平台——粘 QQ
  // 链接却按默认网易云解析必失败）；纯 id 用所选平台
  final detected = _detectPlaylistPlatform(input);
  if (detected == LxPlatform.mg) {
    SmartDialog.showToast('咪咕歌单暂时不支持导入，可先在咪咕里收藏单曲');
    return;
  }
  if (detected.isNotEmpty) platform = detected;
  SmartDialog.showToast('正在拉取歌单…');
  try {
    final fetched = await LxChartService.fetchNetworkPlaylist(platform, input);
    final created = MusicUserLibraryService.to.createPlaylist(
      fetched.name,
      description: fetched.desc,
      songs: fetched.songs,
    );
    SmartDialog.showToast(
      '已导入「${created.name}」，共 ${created.songs.length} 首',
    );
  } catch (e) {
    SmartDialog.showToast('导入失败：$e');
  }
}

/// 导出歌单：JSON 文件走系统分享（导入可往返）
Future<void> shareExportPlaylist(UserPlaylist entry) async {
  try {
    final content = PlaylistImport.exportJson(
      name: entry.name,
      description: entry.description,
      songs: entry.songs,
    );
    final safeName = entry.name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    final fileName = '$safeName.cmpl';
    final tmp = await getTemporaryDirectory();
    final file = File(p.join(tmp.path, fileName));
    await file.writeAsBytes(utf8.encode(content), flush: true);
    await SharePlus.instance.share(
      ShareParams(
        files: [
          XFile(file.path, mimeType: 'application/json', name: fileName),
        ],
        title: '歌单「${entry.name}」',
      ),
    );
  } catch (e) {
    SmartDialog.showToast('导出失败：$e');
  }
}

/// 歌单卡/详情共用：播放整个歌单（顺序或随机）
Future<void> playUserPlaylist(
  UserPlaylist entry, {
  required bool shuffle,
  required Future<void> Function(List<LxMusicInfo> songs, int index) play,
}) async {
  if (entry.songs.isEmpty) {
    SmartDialog.showToast('歌单为空');
    return;
  }
  final c = MusicController.to;
  // 播放失败不改全局方式（审计）：先记原方式，解析/起播
  // 抛错时恢复，不让一次失败把用户的方式改掉
  final prevMode = c.mode.value;
  final prevShuffle = c.shuffle.value;
  try {
    if (shuffle) {
      c.setShuffle(true, remind: false);
      final start =
          DateTime.now().millisecondsSinceEpoch % entry.songs.length;
      await play(entry.songs, start);
    } else {
      // 播放全部 = 顺序播放，与音乐库口径一致
      c.selectMode(PlayRepeatMode.sequence, remind: false);
      await play(entry.songs, 0);
    }
  } catch (_) {
    c.selectPlayMode(prevMode, shuffle: prevShuffle, remind: false);
    rethrow;
  }
}

/// 详情页/卡片删除确认（确认后删除并 toast）
Future<bool> confirmDeletePlaylist(
  BuildContext context,
  UserPlaylist entry,
) async {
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
  if (confirmed != true) return false;
  MusicUserLibraryService.to.deletePlaylist(entry.id);
  SmartDialog.showToast('已删除「${entry.name}」');
  return true;
}


/// 歌单链接域名 → 平台键（认不出回空串用所选平台）
String _detectPlaylistPlatform(String input) {
  final text = input.toLowerCase();
  if (text.contains('music.163.com') || text.contains('y.music.163')) {
    return LxPlatform.wy;
  }
  if (text.contains('y.qq.com') || text.contains('qqmusic')) {
    return LxPlatform.tx;
  }
  if (text.contains('kuwo.cn')) return LxPlatform.kw;
  if (text.contains('kugou.com')) return LxPlatform.kg;
  if (text.contains('migu.cn')) return LxPlatform.mg;
  return '';
}
