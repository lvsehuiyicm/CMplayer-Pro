import 'dart:async' show unawaited;

import 'package:ds_player/common/t4_image.dart';
import 'package:ds_player/pages/music/widgets/queue_sheet.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 音乐悬浮播放条（xu 2026-12-14 录屏样式）：只要在音乐界面
/// 就出现——圆角全胶囊 + 阴影 + 两侧留边，圆封面 + 歌名/歌手
/// + 上一首/播放暂停/下一首 + 播放列表钮。挂在全局宿主层
/// （music_overlay_host），推入的歌单/搜索等页面也常驻，
/// 全屏播放页本身不显示。点条身进全屏播放页。
class MusicMiniBar extends StatelessWidget {
  const MusicMiniBar({super.key});

  @override
  Widget build(BuildContext context) {
    final c = MusicController.to;
    return Obx(() {
      final q = c.queue;
      final idx = c.index.value;
      final state = c.playState.value;
      final track = (idx >= 0 && idx < q.length) ? q[idx] : null;
      if (track == null || state == MusicPlayState.stopped) {
        return const SizedBox.shrink();
      }
      final posMs = c.positionMs.value;
      final durMs = c.durationMs.value;
      final playing = state == MusicPlayState.playing;
      final buffering =
          state == MusicPlayState.buffering || c.resolving.value;
      return Material(
        color: Colors.transparent,
        child: Container(
          height: 60,
          decoration: BoxDecoration(
            color: AppColors.bgSurface,
            borderRadius: BorderRadius.circular(999),
            border: AppColors.cardBorder,
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.18),
                blurRadius: 18,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(999),
            onTap: c.openPlayerPage,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(6, 5, 6, 5),
              child: Row(
                children: [
                  ClipOval(
                    child: SizedBox(
                      width: 50,
                      height: 50,
                      child: track.cover != null && track.cover!.isNotEmpty
                          ? T4Image(
                              track.cover!,
                              fit: BoxFit.cover,
                              cacheWidth: 150,
                            )
                          : ColoredBox(
                              color: AppColors.bgHover,
                              child: Icon(
                                Icons.music_note_rounded,
                                size: 24,
                                color: AppColors.text3,
                              ),
                            ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          track.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: AppColors.text1,
                          ),
                        ),
                        const SizedBox(height: 2),
                        // 进度条（0.0.79 补：恢复/播放时看得到播到哪里）
                        ClipRRect(
                          borderRadius: BorderRadius.circular(999),
                          child: LinearProgressIndicator(
                            value: durMs > 0
                                ? (posMs / durMs).clamp(0.0, 1.0)
                                : 0,
                            minHeight: 3,
                            backgroundColor: AppColors.bgHover,
                            color: AppColors.primary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          track.artist,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: AppColors.text3,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '上一首',
                    visualDensity: VisualDensity.compact,
                    iconSize: 24,
                    icon: Icon(Icons.skip_previous_rounded,
                        color: AppColors.text1),
                    onPressed: () => unawaited(c.playPrev()),
                  ),
                  IconButton(
                    tooltip: playing ? '暂停' : '播放',
                    visualDensity: VisualDensity.compact,
                    iconSize: 30,
                    icon: buffering
                        ? SizedBox(
                            width: 22,
                            height: 22,
                            child: CircularProgressIndicator(
                              strokeWidth: 2.2,
                              color: AppColors.text1,
                            ),
                          )
                        : Icon(
                            playing
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                            color: AppColors.text1,
                          ),
                    onPressed: () => unawaited(c.playPause()),
                  ),
                  IconButton(
                    tooltip: '下一首',
                    visualDensity: VisualDensity.compact,
                    iconSize: 24,
                    icon: Icon(Icons.skip_next_rounded,
                        color: AppColors.text1),
                    onPressed: () => unawaited(c.playNext()),
                  ),
                  IconButton(
                    tooltip: '播放列表',
                    visualDensity: VisualDensity.compact,
                    iconSize: 24,
                    icon: Icon(
                      Icons.queue_music_rounded,
                      color: AppColors.text1,
                    ),
                    onPressed: () => unawaited(showQueueSheet(Get.context!)),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    });
  }
}
