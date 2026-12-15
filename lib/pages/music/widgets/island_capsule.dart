import 'dart:async' show Timer, unawaited;

import 'package:ds_player/pages/music/widgets/rotating_disc.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 贴边小圆钮（xu 2026-12-15 选 A 样式，0.0.15 改吸附式）：
/// 影视/书籍里音乐挂件缩成小圆钮吸附在手机任意一边（左/右/
/// 上/下），闲置半藏进边里、半透明露个头；手指直接拖动到
/// 任意位置，松手自动吸附到最近的边并记住。点开展开成胶囊
/// （歌名+播放/暂停+下一首+收起+关闭）向屏幕中心伸，点胶囊
/// 身进播放页，闲置几秒自动缩回；点 ❌ 停止音乐并隐藏圆钮，
/// 下一首开始或重新播放时自动回来。音乐分区内仍是底部悬浮卡。
///
/// 拖动用直接 pan（不用长按：0.0.14 长按拖在真机上拖不动，
/// 且旧存位置把圆钮钉在左上角不贴边）。位置存
/// [边(0左/1右/2上/3下), 沿边比例, 15]，第三位是格式标记；
/// 旧格式（无标记）一律忽略、回默认右边四成高，卡住的旧
/// 位置升级后自动救回。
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
  static const _ball = 48.0;
  static const _capsuleW = 272.0;
  static const _edgeGap = 8.0;

  /// 闲置半藏：圆钮向边外收进这么多，只露个头
  static const _peek = 14.0;

  /// 吸附边：0左 1右 2上 3下（默认右）
  int _edge = 1;

  /// 沿边位置：圆钮中心沿该边方向占屏幕宽/高的比例
  double _along = 0.4;

  /// 拖动中的自由位置（左上角）；非空即拖动中，不吸附
  Offset? _dragPos;
  Offset? _downGlobal;
  Offset? _posAtDown;
  bool _expanded = false;
  bool _touching = false;

  /// 点 ❌ 停音乐后整个隐藏；下一首开始/重新播放自动回来
  bool _hidden = false;
  Timer? _collapseTimer;
  Worker? _indexWorker;
  Worker? _playWorker;

  @override
  void initState() {
    super.initState();
    final saved = Pref.musicIslandPos;
    if (saved != null && saved.length >= 3 && saved[2] == 15) {
      _edge = saved[0].round().clamp(0, 3);
      _along = saved[1].clamp(0.0, 1.0);
    }
    // 隐藏后回来：切到下一首（index 变）或重新开始播放。
    // 在音乐分区重新播放再切回来时本件重挂载，天然恢复显示
    _indexWorker = ever<int>(MusicController.to.index, (i) {
      if (i >= 0) _revive();
    });
    _playWorker = ever<MusicPlayState>(
      MusicController.to.playState,
      (s) {
        if (s == MusicPlayState.playing) _revive();
      },
    );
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
    _indexWorker?.dispose();
    _playWorker?.dispose();
    UiActions.unbindOwner('music_island');
    super.dispose();
  }

  void _revive() {
    if (_hidden && mounted) setState(() => _hidden = false);
  }

  double get _width => _expanded ? _capsuleW : _ball;
  bool get _verticalEdge => _edge == 0 || _edge == 1;

  /// 当前左上角：拖动中自由位（夹在屏幕内），否则吸附位。
  /// 收起闲置半藏进边里；展开/拖动/触摸时完整露出
  Offset _pos(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    final w = widget.screenWidth;
    final h = widget.screenHeight;
    final drag = _dragPos;
    if (drag != null) {
      return Offset(
        drag.dx.clamp(0.0, (w - _width).clamp(0.0, 9999.0)),
        drag.dy.clamp(pad.top, (h - pad.bottom - _ball).clamp(pad.top, 9999.0)),
      );
    }
    final tuck = _expanded ? 0.0 : _peek;
    final gap = _expanded ? _edgeGap : -tuck;
    if (_verticalEdge) {
      final left = _edge == 0 ? gap : w - _width - gap;
      final top = (_along * h - _ball / 2).clamp(
        pad.top + _edgeGap,
        (h - pad.bottom - _ball - _edgeGap).clamp(pad.top, 9999.0),
      );
      return Offset(left, top);
    }
    final top = _edge == 2
        ? pad.top + gap
        : h - pad.bottom - _ball - gap;
    final left = (_along * w - _width / 2).clamp(
      _edgeGap,
      (w - _width - _edgeGap).clamp(_edgeGap, 9999.0),
    );
    return Offset(left, top);
  }

  /// 松手吸附：按圆钮中心到四边的距离取最近边，沿边位置
  /// 记中心比例，动画滑过去（AnimatedPositioned 承担）
  void _snap(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    final p = _pos(context);
    final center = Offset(p.dx + _width / 2, p.dy + _ball / 2);
    final dist = <double>[
      center.dx,
      widget.screenWidth - center.dx,
      center.dy - pad.top,
      widget.screenHeight - pad.bottom - center.dy,
    ];
    var edge = 0;
    for (var i = 1; i < dist.length; i++) {
      if (dist[i] < dist[edge]) edge = i;
    }
    setState(() {
      _edge = edge;
      _along = _verticalEdge
          ? (center.dy / widget.screenHeight).clamp(0.0, 1.0)
          : (center.dx / widget.screenWidth).clamp(0.0, 1.0);
      _dragPos = null;
      _downGlobal = null;
      _posAtDown = null;
    });
    Pref.musicIslandPos = [_edge.toDouble(), _along, 15];
    if (_expanded) _armCollapse();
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

  /// ❌：停止音乐并隐藏圆钮。先停再隐藏——停播会改
  /// index/playState，先隐藏会被复活监听立刻拉回来
  void _close() {
    _collapseTimer?.cancel();
    unawaited(MusicController.to.stopAndClear());
    setState(() {
      _expanded = false;
      _hidden = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_hidden) return const SizedBox.shrink();
    final pos = _pos(context);
    final dragging = _dragPos != null;
    final idle = !_expanded && !dragging && !_touching;
    return AnimatedPositioned(
      duration: Duration(milliseconds: dragging ? 0 : 260),
      curve: Curves.easeOutCubic,
      left: pos.dx,
      top: pos.dy,
      child: Obx(() {
        final c = MusicController.to;
        final q = c.queue;
        final i = c.index.value;
        final track = (i >= 0 && i < q.length) ? q[i] : c.current;
        final playing = c.playState.value == MusicPlayState.playing;
        return Listener(
          onPointerDown: (_) => setState(() => _touching = true),
          onPointerUp: (_) => setState(() => _touching = false),
          onPointerCancel: (_) => setState(() => _touching = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {
              if (_expanded) {
                _collapse();
                c.openPlayerPage();
              } else {
                _expand();
              }
            },
            onPanDown: (d) {
              _downGlobal = d.globalPosition;
              _posAtDown = pos;
            },
            onPanStart: (_) {
              _collapseTimer?.cancel();
              setState(() => _dragPos = pos);
            },
            onPanUpdate: (d) {
              final down = _downGlobal;
              final start = _posAtDown;
              if (down == null || start == null) return;
              setState(() => _dragPos = start + (d.globalPosition - down));
            },
            onPanEnd: (_) => _snap(context),
            onPanCancel: () {
              if (_dragPos != null) {
                _snap(context);
              } else {
                _downGlobal = null;
                _posAtDown = null;
              }
            },
            child: AnimatedOpacity(
              duration: const Duration(milliseconds: 200),
              opacity: idle ? 0.65 : 1,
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
                      color: AppColors.text1.withValues(
                        alpha: idle ? 0.12 : 0.28,
                      ),
                      blurRadius: idle ? 8 : 18,
                      offset: const Offset(0, 6),
                    ),
                  ],
                ),
                child: _expanded
                    ? _capsuleRow(c, track?.title ?? '', track?.cover, playing)
                    : _ballFace(track?.cover, playing),
              ),
            ),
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
          size: 40,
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

  /// 展开态：小碟+歌名+播放/暂停+下一首+收起+关闭。
  /// 贴右边时整行反向，胶囊向屏幕中心伸、收起箭头指回边
  Widget _capsuleRow(
    MusicController c,
    String title,
    String? cover,
    bool playing,
  ) {
    final collapseIcon = switch (_edge) {
      0 => Icons.chevron_left_rounded,
      2 => Icons.keyboard_arrow_up_rounded,
      3 => Icons.keyboard_arrow_down_rounded,
      _ => Icons.chevron_right_rounded,
    };
    final children = <Widget>[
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
      _button(icon: collapseIcon, onTap: _collapse),
      _button(icon: Icons.close_rounded, onTap: _close),
    ];
    return Row(
      children: _edge == 1 ? children.reversed.toList() : children,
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
