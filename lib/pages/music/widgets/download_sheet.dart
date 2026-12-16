import 'dart:async' show unawaited;
import 'dart:io' show File;

import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/pages/common/focus/ds_focus_box.dart';
import 'package:ds_player/services/music/music_download_service.dart';
import 'package:ds_player/services/music/local_music_service.dart';
import 'package:ds_player/services/music/music_track.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// 下载管理面板（升级篇 §5.4，原型屏3）：四态分组列表 + 行内进度 +
/// 取消（下载中）/重试（失败）/清除（完成）。进度反馈只在 sheet 与行内，
/// 不做系统通知栏（audio_service 通知通道是媒体会话专用）。
// 审计 A：函数体守卫覆盖三通道（UI 手势/UiActions/adb）防重复弹出
bool _showing = false;
Future<void> showDownloadSheet(BuildContext context) {
  if (_showing) return Future.value();
  _showing = true;
  // 守卫复位必须 whenComplete：函数在 await 完成前就返回了 Future，try/finally 不可用
  return showAppSheetBox<void>(
    context,
    backgroundColor: AppColors.bgSurface,
    builder: (context) => const _DownloadSheet(),
  ).whenComplete(() => _showing = false);
}

class _DownloadSheet extends StatelessWidget {
  const _DownloadSheet();

  @override
  Widget build(BuildContext context) {
    final svc = MusicDownloadService.to;
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.62,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 顶部抓取条
            Container(
              width: 38,
              height: 4,
              margin: const EdgeInsets.only(top: 10, bottom: 6),
              decoration: BoxDecoration(
                color: AppColors.border,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            // 头部：标题 + 清除已完成
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: Row(
                children: [
                  Text(
                    '下载管理',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: AppColors.text1,
                    ),
                  ),
                  const Spacer(),
                  // TV：弹层内动作钮（DsFocusBox 补焦点，2026-10-07 审计）
                  DsFocusBox(
                    onActivate: svc.clearFinished,
                    child: GestureDetector(
                      onTap: svc.clearFinished,
                      child: Text(
                        '清除完成',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: AppColors.text2,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: Obx(() {
                final dir = LocalMusicService.to.dir.value;
                return Text(
                  '保存目录：${dir.isEmpty ? '（未就绪）' : dir}'
                  '（在音乐设置→下载里改）',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: AppColors.text3),
                );
              }),
            ),
            Flexible(
              child: Obx(() {
                final tasks = svc.tasks;
                if (tasks.isEmpty) {
                  return Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      '暂无下载任务 · 收藏分区行尾 ⇩ 或播放页下载钮开始',
                      style: TextStyle(fontSize: 12, color: AppColors.text3),
                    ),
                  );
                }
                // 分组序：下载中 → 排队 → 失败 → 完成
                final order = {
                  MusicDownloadStatus.downloading: 0,
                  MusicDownloadStatus.queued: 1,
                  MusicDownloadStatus.failed: 2,
                  MusicDownloadStatus.done: 3,
                };
                final sorted = tasks.values.toList()
                  ..sort(
                    (a, b) => order[a.status]!.compareTo(order[b.status]!),
                  );
                return ListView.builder(
                  shrinkWrap: true,
                  itemCount: sorted.length,
                  padding: const EdgeInsets.only(bottom: 12),
                  itemBuilder: (context, i) {
                    final key = sorted[i].key;
                    // 行级 Obx：进度高频更新只重建命中行（同步段读 tasks）
                    return Obx(() {
                      final t = svc.tasks[key] ?? sorted[i];
                      return _row(context, t);
                    });
                  },
                );
              }),
            ),
          ],
        ),
      ),
    );
  }

  Widget _row(BuildContext context, MusicDownloadTask t) {
    final svc = MusicDownloadService.to;
    final progress = downloadProgressOf(t);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${t.artist.isNotEmpty ? '${t.artist} - ' : ''}${t.title}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: AppColors.text1,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _statusText(t),
                      style: TextStyle(fontSize: 10, color: _statusColor(t)),
                    ),
                    // 只显来源域名，不把带签名的直链整条贴面板
                    // （审计小项：下载面板直链）
                    Text(
                      '来源：${Uri.tryParse(t.url)?.host ?? ''}'
                      '${t.saveName.isEmpty ? '' : ' · ${t.saveName}'}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 10, color: AppColors.text3),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              _action(context, svc, t),
            ],
          ),
          if (t.status == MusicDownloadStatus.downloading) ...[
            const SizedBox(height: 6),
            LinearProgressIndicator(
              value: progress,
              minHeight: 3,
              borderRadius: BorderRadius.circular(2),
              backgroundColor: AppColors.bgHover,
              color: AppColors.primary,
            ),
          ],
        ],
      ),
    );
  }

  Widget _action(
    BuildContext context,
    MusicDownloadService svc,
    MusicDownloadTask t,
  ) {
    switch (t.status) {
      case MusicDownloadStatus.downloading:
      case MusicDownloadStatus.queued:
        return DsFocusBox(
          onActivate: () => svc.cancel(t.key),
          child: GestureDetector(
            onTap: () => svc.cancel(t.key),
            child: Text(
              '取消',
              style: TextStyle(fontSize: 11.5, color: AppColors.danger),
            ),
          ),
        );
      case MusicDownloadStatus.failed:
        return DsFocusBox(
          onActivate: () => svc.retry(t.key),
          child: GestureDetector(
            onTap: () => svc.retry(t.key),
            child: Text(
              '重试',
              style: TextStyle(fontSize: 11.5, color: AppColors.primary),
            ),
          ),
        );
      case MusicDownloadStatus.done:
        return DsFocusBox(
          onActivate: () => svc.cancel(t.key),
          child: GestureDetector(
            onTap: () => svc.cancel(t.key),
            child: Icon(
              Icons.check_circle_outline_rounded,
              size: 18,
              color: AppColors.success,
            ),
          ),
        );
    }
  }

  String _statusText(MusicDownloadTask t) {
    switch (t.status) {
      case MusicDownloadStatus.queued:
        return t.error.isNotEmpty
            ? '排队中 · ${t.error}'
            : '排队中 · .${t.ext}';
      case MusicDownloadStatus.downloading:
        final progress = downloadProgressOf(t);
        return progress == null
            ? '下载中 · .${t.ext}'
            : '下载中 ${(progress * 100).round()}% · '
                  '${_mb(t.received)}/${_mb(t.total)}';
      case MusicDownloadStatus.done:
        return '已完成 · 本地分区可见';
      case MusicDownloadStatus.failed:
        return '失败 · ${t.error.isEmpty ? '未知错误' : t.error}';
    }
  }

  Color _statusColor(MusicDownloadTask t) {
    switch (t.status) {
      case MusicDownloadStatus.queued:
      case MusicDownloadStatus.downloading:
        return AppColors.text3;
      case MusicDownloadStatus.done:
        return AppColors.success;
      case MusicDownloadStatus.failed:
        return AppColors.warning;
    }
  }

  String _mb(int bytes) {
    final m = bytes / 1048576;
    return m >= 1 ? '${m.toStringAsFixed(1)}MB' : '${(bytes / 1024).round()}KB';
  }
}

/// 下载态小图标（收藏行尾/播放页顶栏共用，升级篇 §5.4）：无任务=⇩ 可点入队；
/// 排队/下载中=进度环（未知大小转圈，已知大小叠百分比）；完成=对勾置灰；
/// 失败=叹号可点重试。行级 Obx（同步段读 tasks[track.id]）。
class DownloadBadge extends StatelessWidget {
  final MusicTrack track;

  /// 图标边长（收藏行尾 24 / 播放页顶栏 20）
  final double size;
  const DownloadBadge({super.key, required this.track, this.size = 24});

  @override
  Widget build(BuildContext context) {
    final svc = MusicDownloadService.to;
    return Obx(() {
      final task = svc.tasks[MusicDownloadService.taskKeyOf(track)];
      final progress = task == null ? null : downloadProgressOf(task);
      if (task == null) {
        // 会话无任务：目录事实源探测——已落盘直接 ✓（任务态重启即弃，
        // 净化文件名确定性纯函数，同轨必同名；读 dir.value 注册依赖）
        if (downloadedToLocal(track)) {
          return IconButton(
            visualDensity: VisualDensity.compact,
            icon: Icon(
              Icons.check_circle_outline_rounded,
              size: size,
              color: AppColors.text3,
            ),
            tooltip: '已下载（本地分区可见）',
            onPressed: null,
          );
        }
        return IconButton(
          visualDensity: VisualDensity.compact,
          icon: Icon(
            Icons.download_outlined,
            size: size,
            color: AppColors.text2,
          ),
          tooltip: '下载到本地',
          onPressed: () => unawaited(svc.enqueue(track)),
        );
      }
      switch (task.status) {
        case MusicDownloadStatus.queued:
        case MusicDownloadStatus.downloading:
          return SizedBox(
            width: size + 8,
            height: size + 8,
            child: Stack(
              alignment: Alignment.center,
              children: [
                CircularProgressIndicator(
                  value: progress,
                  strokeWidth: 2,
                  color: AppColors.primary,
                  backgroundColor: AppColors.bgHover,
                ),
                if (progress != null)
                  Text(
                    '${(progress * 100).round()}',
                    style: TextStyle(fontSize: 8, color: AppColors.text2),
                  ),
              ],
            ),
          );
        case MusicDownloadStatus.done:
          return IconButton(
            visualDensity: VisualDensity.compact,
            icon: Icon(
              Icons.check_circle_outline_rounded,
              size: size,
              color: AppColors.text3,
            ),
            tooltip: '已下载（本地分区可见）',
            onPressed: null,
          );
        case MusicDownloadStatus.failed:
          return IconButton(
            visualDensity: VisualDensity.compact,
            icon: Icon(
              Icons.error_outline_rounded,
              size: size,
              color: AppColors.warning,
            ),
            tooltip: '下载失败，点按重试',
            onPressed: () => unawaited(svc.retry(task.key)),
          );
      }
    });
  }
}

/// 已下载判定：本地登记身份一致（洛雪 dedupeKey）且文件
/// 还在，或身份后缀名文件存在，或基础名文件与本地登记
/// 时长双知接近——同名同歌手的基础名文件不算数（同名
/// 异版误判已下载会封死下载入口，审计中等项）。
bool downloadedToLocal(MusicTrack track) {
  if (!track.canFavorite) return false;
  final lx = track.lxInfo;
  for (final t in LocalMusicService.to.tracks) {
    if (lx != null && t.lxInfo?.dedupeKey == lx.dedupeKey) {
      if (File(LocalMusicService.pathOf(t)).existsSync()) return true;
    }
  }
  final dir = LocalMusicService.to.dir.value;
  if (dir.isEmpty) return false;
  final ext = kMusicAudioExt.contains(track.audioExt)
      ? track.audioExt
      : (musicAudioExtOf(track.url) ??
          (track.lxQuality.startsWith('flac') ? 'flac' : 'mp3'));
  final base = downloadFileName(
    title: track.title,
    artist: track.artist,
    ext: ext,
  );
  final key = MusicDownloadService.taskKeyOf(track);
  final shortKey = key.length > 6 ? key.substring(0, 6) : key;
  final suffix =
      '${base.substring(0, base.length - ext.length - 1)} [$shortKey].$ext';
  if (File(p.join(dir, suffix)).existsSync()) return true;
  // 基础名：本地登记在该路径且时长双知接近才认同首
  final basePath = p.join(dir, base);
  if (!File(basePath).existsSync()) return false;
  return LocalMusicService.to.tracks.any((t) =>
      LocalMusicService.pathOf(t) == basePath &&
      t.durationMs > 0 &&
      track.durationMs > 0 &&
      (t.durationMs - track.durationMs).abs() <= 3000);
}
