import 'dart:async' show Timer;

import 'package:ds_player/pages/music/widgets/rotating_disc.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 贴边小圆钮（xu 2026-12-15 选 A 样式）：影视/书籍里音乐
/// 挂件缩成小圆钮贴在屏幕边（默认右边、约四成高），显示封面
/// 碟+播放状态；点开展开成胶囊（歌名+播放/暂停+下一首+收起），
/// 点胶囊身进播放页，闲置几秒或点收起自动缩回。长按拖动，
/// 松手贴最近的左/右边，位置记住。整体夹在安全区内（不进
/// 状态栏/底部导航），不会再像顶部岛那样拖进状态栏抓不出来。
/// 音乐分区内仍是底部悬浮卡，不用本件。
///
/// 本体恒黑（双主题一致，非主题令牌）。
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
  static const _ball = 52.0;
  static const _capsuleW = 248.0;
  static const _edgeGap = 8.0;

  /// 贴哪边：true=右（默认），false=左
  bool _right = true;

  /// 圆钮顶边纵坐标（逻辑像素）；null=还没定过位，用默认四成高
  double? _top;

  /// 拖动中的自由位置（左上角）；非空即拖动中，不贴边
  Offset? _dragPos;
  Offset? _dragStart;
  bool _expanded = false;
  Timer? _collapseTimer;

  @override
  void initState() {
    super.initState();
    // 位置存 [贴边(0左/1右), 纵向比例]；0.0.13 旧值是
    // [横向比例, 纵向比例]，横向比例<0.5 读作左、其余读作右，
    // 纵向照旧并夹进安全区——拖进状态栏卡住的旧位置自动救回
    final saved = Pref.musicIslandPos;
    if (saved != null) {
      _right = saved[0] >= 0.5;
      _top = saved[1] * widget.screenHeight;
    }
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
    _collapseTimer?.cancel();
    UiActions.unbindOwner('music_island');
    super.dispose();
  }

  double get _width => _expanded ? _capsuleW : _ball;

  /// 纵向夹进安全区：顶不进状态栏，底不压底部导航/手势条
  double _clampTop(BuildContext context, double top) {
    final pad = MediaQuery.paddingOf(context);
    final minTop = pad.top + _edgeGap;
    final maxTop = widget.screenHeight - pad.bottom - _ball - _edgeGap;
    if (maxTop <= minTop) return minTop;
    return top.clamp(minTop, maxTop);
  }

  Offset _pos(BuildContext context) {
    final drag = _dragPos;
    if (drag != null) {
      return Offset(
        drag.dx.clamp(0.0, (widget.screenWidth - _width).clamp(0.0, 9999.0)),
        _clampTop(context, drag.dy),
      );
    }
    final top = _clampTop(
      context,
      _top ?? widget.screenHeight * 0.4,
    );
    final left = _right
        ? widget.screenWidth - _width - _edgeGap
        : _edgeGap;
    return Offset(left.clamp(0.0, 9999.0), top);
  }

  void _save() {
    final top = _top;
    if (top == null || widget.screenHeight <= 0) return;
    Pref.musicIslandPos = [_right ? 1 : 0, top / widget.screenHeight];
  }

  void _armCollapse() {
    _collapseTimer?.cancel();
    _collapseTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _expanded = false);
    });
  }

  void _expand() {
    setState(() => _expanded = true);
    _armCollapse();
  }

  void _collapse() {
    _collapseTimer?.cancel();
    setState(() => _expanded = false);
  }

  @override
  Widget build(BuildContext context) {
    final pos = _pos(context);
    final dragging = _dragPos != null;
    return AnimatedPositioned(
      duration: Duration(milliseconds: dragging ? 0 : 220),
      curve: Curves.easeOut,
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
          onTap: () {
            if (_expanded) {
              _collapse();
              c.openPlayerPage();
            } else {
              _expand();
            }
          },
          onLongPressStart: (_) {
            _collapseTimer?.cancel();
            setState(() {
              _dragPos = pos;
              _dragStart = pos;
            });
          },
          onLongPressMoveUpdate: (d) => setState(() {
            _dragPos = (_dragStart ?? pos) + d.offsetFromOrigin;
          }),
          onLongPressEnd: (_) {
            final p = _pos(context);
            setState(() {
              _right = p.dx + _width / 2 >= widget.screenWidth / 2;
              _top = p.dy;
              _dragPos = null;
              _dragStart = null;
            });
            _save();
            if (_expanded) _armCollapse();
          },
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOut,
            width: _width,
            height: _ball,
            padding: EdgeInsets.symmetric(
              horizontal: _expanded ? 8 : 4,
            ),
            decoration: BoxDecoration(
              color: _bg,
              borderRadius: BorderRadius.circular(999),
              border: dragging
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
            child: _expanded
                ? _capsuleRow(c, track?.title ?? '', track?.cover, playing)
                : _ballFace(track?.cover, playing),
          ),
        );
      }),
    );
  }

  /// 收起态：封面碟 + 右下播放/暂停小徽标
  Widget _ballFace(String? cover, bool playing) {
    return Stack(
      alignment: Alignment.center,
      children: [
        RotatingDisc(
          coverUrl: cover,
          size: 44,
          spinning: playing,
          artRatio: 0.64,
          shadow: false,
        ),
        Positioned(
          right: 0,
          bottom: 0,
          child: DecoratedBox(
            decoration: const BoxDecoration(
              color: Colors.white,
              shape: BoxShape.circle,
            ),
            child: Icon(
              playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
              size: 14,
              color: Colors.black,
            ),
          ),
        ),
      ],
    );
  }

  /// 展开态：小碟+歌名+播放/暂停+下一首+收起（箭头指向贴边）
  Widget _capsuleRow(
    MusicController c,
    String title,
    String? cover,
    bool playing,
  ) {
    return Row(
      children: [
        RotatingDisc(
          coverUrl: cover,
          size: 36,
          spinning: playing,
          artRatio: 0.64,
          shadow: false,
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 13, color: Colors.white),
          ),
        ),
        _button(
          icon: playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
          onTap: () {
            c.playPause();
            _armCollapse();
          },
        ),
        _button(
          icon: Icons.skip_next_rounded,
          onTap: () {
            c.playNext();
            _armCollapse();
          },
        ),
        _button(
          icon: _right
              ? Icons.chevron_right_rounded
              : Icons.chevron_left_rounded,
          onTap: _collapse,
        ),
      ],
    );
  }

  Widget _button({required IconData icon, required VoidCallback onTap}) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
        child: Icon(icon, size: 24, color: Colors.white),
      ),
    );
  }
}
