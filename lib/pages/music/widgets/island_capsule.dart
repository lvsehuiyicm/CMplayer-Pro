import 'package:ds_player/pages/music/widgets/rotating_disc.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 顶部岛胶囊（xu 2026-12-15）：切到影视/书籍时音乐悬浮条
/// 挡住上边菜单，改成手机最上面原子岛样式的小胶囊——默认
/// 顶部居中、贴在三菜单下方不挡菜单，长按可拖动、松手停住
/// 并记住位置。胶囊含小碟+歌名+播放/暂停+下一首，点胶囊
/// 进全屏播放页。音乐分区内仍是底部悬浮卡，不用本件。
///
/// 岛本体恒黑（灵动岛视觉基准，双主题一致，非主题令牌）。
class IslandCapsule extends StatefulWidget {
  const IslandCapsule({
    required this.screenWidth,
    required this.screenHeight,
    super.key,
  });

  /// 宿主真实布局约束（LayoutBuilder 口径）：定位/拖动夹边用。
  /// 禁用 MediaQuery.sizeOf——builder 层 uiScale≠1 时口径错位
  final double screenWidth;
  final double screenHeight;

  @override
  State<IslandCapsule> createState() => _IslandCapsuleState();
}

class _IslandCapsuleState extends State<IslandCapsule> {
  static const _bg = Color(0xFF0B0B0C);
  static const _width = 232.0;
  static const _height = 40.0;

  /// 左上角位置（逻辑像素）；null=还没定过位，用默认顶部居中
  Offset? _pos;
  Offset? _dragStart;
  bool _dragging = false;

  @override
  void initState() {
    super.initState();
    UiActions.bindScope('music_island', {
      'music.island.open': () => MusicController.to.openPlayerPage(),
      'music.island.play': () => MusicController.to.playPause(),
      'music.island.next': () => MusicController.to.playNext(),
      'music.island.prev': () => MusicController.to.playPrev(),
      'music.island.off': () => MusicController.to.stopAndClear(),
    });
  }

  @override
  void dispose() {
    UiActions.unbindOwner('music_island');
    super.dispose();
  }

  Offset _clamp(Offset p) {
    final maxX = (widget.screenWidth - _width).clamp(0.0, double.infinity);
    final maxY = (widget.screenHeight - _height).clamp(0.0, double.infinity);
    return Offset(p.dx.clamp(0.0, maxX), p.dy.clamp(0.0, maxY));
  }

  Offset _defaultPos(BuildContext context) {
    // 状态栏 + 顶部三菜单行（约 44）下方居中，不挡菜单
    final top = MediaQuery.paddingOf(context).top + 48;
    return _clamp(Offset((widget.screenWidth - _width) / 2, top));
  }

  Offset _currentPos(BuildContext context) {
    final pos = _pos;
    if (pos != null) return _clamp(pos);
    final saved = Pref.musicIslandPos;
    if (saved != null) {
      return _clamp(Offset(
        saved[0] * widget.screenWidth,
        saved[1] * widget.screenHeight,
      ));
    }
    return _defaultPos(context);
  }

  void _savePos(Offset p) {
    Pref.musicIslandPos = [
      widget.screenWidth > 0 ? p.dx / widget.screenWidth : 0,
      widget.screenHeight > 0 ? p.dy / widget.screenHeight : 0,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final pos = _currentPos(context);
    return Positioned(
      left: pos.dx,
      top: pos.dy,
      child: Obx(() {
        final c = MusicController.to;
        final q = c.queue;
        final i = c.index.value;
        final track = (i >= 0 && i < q.length) ? q[i] : c.current;
        final playing = c.playState.value == MusicPlayState.playing;
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: c.openPlayerPage,
          onLongPressStart: (_) => setState(() {
            _pos = pos;
            _dragStart = pos;
            _dragging = true;
          }),
          onLongPressMoveUpdate: (d) => setState(() {
            _pos = _clamp((_dragStart ?? pos) + d.offsetFromOrigin);
          }),
          onLongPressEnd: (_) {
            final p = _pos;
            setState(() => _dragging = false);
            if (p != null) _savePos(p);
          },
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            width: _width,
            height: _height,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            decoration: BoxDecoration(
              color: _bg,
              borderRadius: BorderRadius.circular(999),
              border: _dragging
                  ? Border.all(
                      color: AppColors.gold.withValues(alpha: 0.7),
                      width: 1.2,
                    )
                  : null,
              boxShadow: [
                BoxShadow(
                  color: AppColors.text1.withValues(alpha: 0.28),
                  blurRadius: 18,
                  offset: const Offset(0, 6),
                ),
              ],
            ),
            child: Row(
              children: [
                RotatingDisc(
                  coverUrl: track?.cover,
                  size: 24,
                  spinning: playing,
                  artRatio: 0.64,
                  shadow: false,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    track?.title ?? '',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 12.5,
                      color: Colors.white,
                    ),
                  ),
                ),
                _islandButton(
                  icon: playing
                      ? Icons.pause_rounded
                      : Icons.play_arrow_rounded,
                  onTap: c.playPause,
                ),
                _islandButton(
                  icon: Icons.skip_next_rounded,
                  onTap: c.playNext,
                ),
              ],
            ),
          ),
        );
      }),
    );
  }

  Widget _islandButton({
    required IconData icon,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 8),
        child: Icon(icon, size: 22, color: Colors.white),
      ),
    );
  }
}
