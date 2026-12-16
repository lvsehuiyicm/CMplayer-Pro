import 'dart:async' show unawaited;

import 'package:audio_service/audio_service.dart' as mas;

import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/services/music/music_track.dart';

/// audio_service BaseAudioHandler（docs/music/MUSIC-PLAYER-DESIGN.md §四）：
/// 发布 MediaItem/queue/playbackState → 系统渲染通知栏 MediaStyle 与锁屏
/// MediaSession；系统控键（通知栏/锁屏/耳机线控/蓝牙）回调转发
/// MusicController。UI 状态只经 [publishTrack]/[publishProgress] 推入。
class MusicMediaHandler extends mas.BaseAudioHandler with mas.SeekHandler {
  MusicMediaHandler();

  static MusicMediaHandler? instance;

  /// main() AudioService.init 创建后回填（锁屏/通知只对 Android 生效）
  static void attach(MusicMediaHandler handler) => instance = handler;

  @override
  Future<void> play() async =>
      unawaited(MusicController.to.resumeFromSystem());

  @override
  Future<void> pause() async => unawaited(MusicController.to.pause());

  @override
  Future<void> skipToNext() async =>
      unawaited(MusicController.to.playNext(fromSystem: true));

  @override
  Future<void> skipToPrevious() async =>
      unawaited(MusicController.to.playPrev(fromSystem: true));

  @override
  Future<void> seek(Duration position) async =>
      unawaited(MusicController.to.seek(position));

  /// 锁屏/穿戴队列点选跳播（此前未实现，点队列无反应）
  @override
  Future<void> skipToQueueItem(int index) async =>
      unawaited(MusicController.to.playTrackAt(index));

  @override
  Future<void> stop() async => unawaited(MusicController.to.stopAndClear());

  // ===== 状态发布（MusicController 单向推送）=====

  /// 切轨/播放态变化：重发 MediaItem + playbackState + queue。
  /// [artPath] = 海报本地缓存文件路径（T4ImageCache.fetchFile 落盘，设计 §八：
  /// 系统通知不拉网络图）；null = 无封面
  void publishTrack({
    required MusicTrack? track,
    int queueIndex = -1,
    required bool playing,
    required bool buffering,
    required int positionMs,
    required int durationMs,
    String? artPath,
  }) {
    if (track == null || track.url.isEmpty) return;
    // id 用轨道 id + 队列下标：直链/本地路径含中文空格不是合法 URI，
    // 且同曲在队列出现两次时 id 重复会让 MediaSession 队列错乱；
    // 当前项 id 与 queue 同下标项一致，锁屏高亮才对得上
    mediaItem.add(mas.MediaItem(
      id: _itemId(track, queueIndex),
      title: track.title,
      artist: track.artist.isEmpty ? 'CMplayer' : track.artist,
      album: _albumOf(track),
      duration: durationMs > 0 ? Duration(milliseconds: durationMs) : null,
      // Uri.file 正确转义中文/空格路径（裸拼 file:// 会断）
      artUri: (artPath != null && artPath.isNotEmpty)
          ? Uri.file(artPath)
          : null,
    ));
    // queue 元数据：锁屏/穿戴设备队列预览 + 点选跳播
    final tracks = MusicController.to.queue;
    queue.add([
      for (var i = 0; i < tracks.length; i++)
        mas.MediaItem(
          id: _itemId(tracks[i], i),
          title: tracks[i].title,
          artist: tracks[i].artist.isEmpty ? 'CMplayer' : tracks[i].artist,
          album: _albumOf(tracks[i]),
          duration: tracks[i].durationMs > 0
              ? Duration(milliseconds: tracks[i].durationMs)
              : null,
        ),
    ]);
    publishProgress(
      playing: playing,
      buffering: buffering,
      positionMs: positionMs,
      durationMs: durationMs,
    );
  }

  /// 进度/播放态变化（节流推送）
  void publishProgress({
    required bool playing,
    required bool buffering,
    bool stopped = false,
    required int positionMs,
    required int durationMs,
  }) {
    playbackState.add(mas.PlaybackState(
      controls: [
        mas.MediaControl.skipToPrevious,
        playing ? mas.MediaControl.pause : mas.MediaControl.play,
        mas.MediaControl.skipToNext,
        mas.MediaControl.stop,
      ],
      // 紧凑通知只露前三键：上一首/播放暂停/下一首
      // （审计：通知栏上一首不出现——不声明紧凑下标时
      // 部分机型只露播放/下一首/关闭）
      androidCompactActionIndices: const [0, 1, 2],
      queueIndex: MusicController.to.index.value >= 0
          ? MusicController.to.index.value
          : null,
      // 锁屏/耳机/蓝牙动作全集：只声明 seek 时部分机型锁屏
      // 只出进度条不出上下首
      systemActions: const {
        mas.MediaAction.seek,
        mas.MediaAction.play,
        mas.MediaAction.pause,
        mas.MediaAction.skipToNext,
        mas.MediaAction.skipToPrevious,
        mas.MediaAction.stop,
      },
      // 已停止（顺序播完/定时关闭）报 completed，锁屏按钮回落
      // 为播放态且进度归零语义正确；此前恒报 ready
      processingState: stopped
          ? mas.AudioProcessingState.completed
          : buffering
              ? mas.AudioProcessingState.buffering
              : mas.AudioProcessingState.ready,
      playing: playing,
      updatePosition: Duration(milliseconds: positionMs),
      bufferedPosition: Duration(milliseconds: positionMs),
      speed: 1.0,
    ));
  }

  String _itemId(MusicTrack track, int index) =>
      index >= 0 ? '${track.id}#$index' : track.id;

  String _albumOf(MusicTrack track) {
    final album = track.lxInfo?.albumName ?? '';
    if (album.isNotEmpty) return album;
    final site = track.siteName ?? '';
    return site.isNotEmpty ? site : 'CMplayer';
  }

  /// 队列清空/退出：撤通知
  void publishStopped() {
    mediaItem.add(null);
    queue.add([]);
    playbackState.add(mas.PlaybackState(
      processingState: mas.AudioProcessingState.idle,
      playing: false,
    ));
  }

  /// 停 audio_service 前台服务并撤通知（app 退出/清队列收尾）：前台服务
  /// 会把进程拉住不退——实测连按返回退出后音乐仍在播、通知残留。
  /// 0.18 中静态 stop() 虽标弃用，仍是唯一可靠的服务停止入口：
  /// AudioHandler.stop 已被本类 override 成业务清理（stopAndClear），
  /// 走它会无限递归，不可用
  Future<void> stopService() async {
    try {
      // ignore: deprecated_member_use
      await mas.AudioService.stop();
    } catch (_) {
      // 桌面无插件注册/服务未起：静默
    }
  }
}
