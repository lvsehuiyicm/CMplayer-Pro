import 'dart:async' show unawaited;
import 'dart:math' show sin;

import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/pages/common/focus/ds_focus_box.dart';
import 'package:ds_player/pages/music/widgets/quality_badge.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 默认播放列表面板（xu 2026-12-14 录屏样式）：底部抽屉，标题
/// 「默认播放列表」+ 右上关闭 ×；编号队列行（序号 + 歌名 +
/// 音质徽标/歌手），当前曲主题色高亮、行尾是跳动均衡器图标，
/// 其余行尾 × 移出队列；点行跳播，打开时滚到当前曲。
// 审计 A：函数体守卫覆盖三通道（UI 手势/UiActions/adb）防重复弹出
bool _showing = false;

Future<void> showQueueSheet(BuildContext context) {
  if (_showing) return Future.value();
  _showing = true;
  // 守卫复位必须 whenComplete：函数在 await 完成前就返回了 Future，try/finally 不可用
  return showAppSheetBox<void>(
    context,
    backgroundColor: AppColors.bgSurface,
    builder: (context) => const _QueueSheet(),
  ).whenComplete(() => _showing = false);
}

class _QueueSheet extends StatefulWidget {
  const _QueueSheet();

  @override
  State<_QueueSheet> createState() => _QueueSheetState();
}

class _QueueSheetState extends State<_QueueSheet> {
  static const _rowExtent = 56.0;
  late final ScrollController _scroll;

  @override
  void initState() {
    super.initState();
    // 打开即滚到当前曲（当前曲上方留两行上下文）
    final cur = MusicController.to.index.value;
    final offset = cur > 2 ? (cur - 2) * _rowExtent : 0.0;
    _scroll = ScrollController(initialScrollOffset: offset);
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = MusicController.to;
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.68,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 8, 6),
              child: Row(
                children: [
                  Text(
                    '默认播放列表',
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                      color: AppColors.text1,
                    ),
                  ),
                  const Spacer(),
                  _modeChip(c),
                  IconButton(
                    tooltip: '清空播放列表',
                    icon: Icon(
                      Icons.delete_outline_rounded,
                      size: 20,
                      color: AppColors.text2,
                    ),
                    onPressed: () => unawaited(_confirmClear(context, c)),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    icon: Icon(
                      Icons.close_rounded,
                      size: 22,
                      color: AppColors.text1,
                    ),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),
            Flexible(
              child: Obx(() {
                final q = c.queue;
                final cur = c.index.value;
                final playing = c.playState.value == MusicPlayState.playing;
                if (q.isEmpty) {
                  return Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      '播放列表为空',
                      style: TextStyle(fontSize: 12, color: AppColors.text3),
                    ),
                  );
                }
                return ListView.builder(
                  controller: _scroll,
                  shrinkWrap: true,
                  itemExtent: _rowExtent,
                  itemCount: q.length,
                  padding: const EdgeInsets.only(bottom: 12),
                  itemBuilder: (context, i) {
                    final t = q[i];
                    final isCur = i == cur;
                    final accent = AppColors.primary;
                    return InkWell(
                      onTap: t.dead ? null : () => unawaited(c.playTrackAt(i)),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(20, 6, 8, 6),
                        child: Row(
                          children: [
                            SizedBox(
                              width: 26,
                              child: Text(
                                '${i + 1}',
                                style: TextStyle(
                                  fontSize: 14,
                                  color: isCur ? accent : AppColors.text3,
                                ),
                              ),
                            ),
                            Expanded(
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    t.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 15,
                                      color: isCur
                                          ? accent
                                          : t.dead
                                              ? AppColors.text3
                                              : AppColors.text1,
                                    ),
                                  ),
                                  const SizedBox(height: 3),
                                  Row(
                                    children: [
                                      QualityBadge(track: t),
                                      if (musicQualityLabel(t) != null)
                                        const SizedBox(width: 5),
                                      Flexible(
                                        child: Text(
                                          t.dead
                                              ? '${t.artist} · 已跳过'
                                              : t.artist,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            color: isCur
                                                ? accent.withValues(alpha: 0.8)
                                                : AppColors.text3,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                            if (isCur)
                              Padding(
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 14),
                                child: _EqualizerIcon(
                                  color: accent,
                                  animated: playing,
                                ),
                              )
                            else
                              IconButton(
                                tooltip: '移出播放列表',
                                icon: Icon(
                                  Icons.close_rounded,
                                  size: 19,
                                  color: AppColors.text3,
                                ),
                                onPressed: () =>
                                    unawaited(c.removeTrackAt(i)),
                              ),
                          ],
                        ),
                      ),
                    );
                  },
                );
              }),
            ),
          ],
        ),
      ),
    );
  }

  /// 清空队列先确认（审计小项：误触垃圾桶整队没了）
  Future<void> _confirmClear(BuildContext context, MusicController c) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清空播放列表', style: TextStyle(fontSize: 16)),
        content: const Text('将停止播放并清空当前队列。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;
    Navigator.pop(context);
    unawaited(c.stopAndClear());
  }

  Widget _modeChip(MusicController c) {
    // TV：循环模式 chip（DsFocusBox 补焦点）
    return Builder(
      builder: (context) => DsFocusBox(
        borderRadius: 999,
        onActivate: () => c.cycleMode(remind: false),
        child: GestureDetector(
          onTap: () => c.cycleMode(remind: false),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: AppColors.primary.withValues(alpha: 0.45),
            ),
            color: AppColors.primary.withValues(alpha: 0.07),
          ),
          child: Obx(
            () => Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  c.modeIcon,
                  size: 12,
                  color: AppColors.primary,
                ),
                const SizedBox(width: 4),
                Text(
                  c.modeTitle,
                  style: TextStyle(fontSize: 11, color: AppColors.primary),
                ),
              ],
            ),
          ),
          ),
        ),
      ),
    );
  }
}

/// 当前曲行尾的均衡器小图标：四根竖条错相跳动（暂停时静止）
class _EqualizerIcon extends StatefulWidget {
  const _EqualizerIcon({required this.color, required this.animated});

  final Color color;
  final bool animated;

  @override
  State<_EqualizerIcon> createState() => _EqualizerIconState();
}

class _EqualizerIconState extends State<_EqualizerIcon>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );

  @override
  void initState() {
    super.initState();
    if (widget.animated) _ctrl.repeat();
  }

  @override
  void didUpdateWidget(_EqualizerIcon old) {
    super.didUpdateWidget(old);
    if (widget.animated && !_ctrl.isAnimating) {
      _ctrl.repeat();
    } else if (!widget.animated && _ctrl.isAnimating) {
      _ctrl.stop();
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _ctrl,
      builder: (context, _) {
        return Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            for (var i = 0; i < 4; i++) ...[
              if (i > 0) const SizedBox(width: 2.5),
              Container(
                width: 3,
                height: widget.animated
                    ? 6 + 9 * (0.5 + 0.5 * sin((_ctrl.value * 6.283) + i * 1.7))
                    : 6.0 + i * 2.5,
                decoration: BoxDecoration(
                  color: widget.color,
                  borderRadius: BorderRadius.circular(1.5),
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}
