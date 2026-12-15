import 'package:ds_player/models/common/play_repeat_mode.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 被点控件的全局矩形（方式提醒锚点：提醒放按钮上方居中，
/// xu 2026-12-15）；拿不到渲染对象返回 null，宿主回落底部。
Rect? modeAnchorOf(BuildContext context) {
  final box = context.findRenderObject();
  if (box is! RenderBox || !box.hasSize) return null;
  return box.localToGlobal(Offset.zero) & box.size;
}

/// 播放方式按钮（图标+当前方式名）：点按四档循环切
/// （顺序播放→列表循环→单曲循环→随机播放），长按弹菜单直选。
/// 音乐库页与播放页共用同一真源（MusicController.mode/shuffle），
/// xu 2026-12-14 实锤：音乐库页此前没有方式开关，只能点「随机」
/// 反复弹「随机播放」，以为点按没反应。
class PlayModeButton extends StatelessWidget {
  const PlayModeButton({super.key, this.compact = false});

  /// 紧凑档（本地页播放全部一行与三个图标同排，胶囊做小）
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = MusicController.to;
    return Obx(
      () => OutlinedButton.icon(
        style: compact
            ? OutlinedButton.styleFrom(
                minimumSize: const Size(0, 36),
                padding: const EdgeInsets.symmetric(horizontal: 10),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                textStyle: const TextStyle(fontSize: 13),
              )
            : null,
        icon: Icon(c.modeIcon, size: 16),
        label: Text(c.modeTitle),
        // 按钮本身写着方式名，不再弹提醒挡旁边按钮（xu 2026-12-15）
        onPressed: () => c.cycleMode(remind: false),
        onLongPress: () => showPlayModeMenu(context, c),
      ),
    );
  }
}

/// 播放方式直选菜单：四种方式带图标与当前勾选。
Future<void> showPlayModeMenu(BuildContext context, MusicController c) async {
  final options = <(IconData, String, bool, VoidCallback)>[
    (
      Icons.playlist_play_rounded,
      '顺序播放',
      !c.shuffle.value && c.mode.value == PlayRepeatMode.sequence,
      () => c.selectMode(PlayRepeatMode.sequence, remind: false),
    ),
    (
      Icons.repeat_rounded,
      '列表循环',
      !c.shuffle.value && c.mode.value == PlayRepeatMode.listLoop,
      () => c.selectMode(PlayRepeatMode.listLoop, remind: false),
    ),
    (
      Icons.repeat_one_rounded,
      '单曲循环',
      !c.shuffle.value && c.mode.value == PlayRepeatMode.oneLoop,
      () => c.selectMode(PlayRepeatMode.oneLoop, remind: false),
    ),
    (
      Icons.shuffle_rounded,
      '随机播放',
      c.shuffle.value,
      () => c.setShuffle(true, remind: false),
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
              leading: Icon(icon),
              title: Text(label),
              trailing: selected ? const Icon(Icons.check_rounded) : null,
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
