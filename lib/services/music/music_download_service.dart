import 'dart:async' show StreamSubscription, unawaited;
import 'dart:io' show Directory, File;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:ds_player/services/music/local_music_service.dart';
import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/services/music/lx_source_service.dart';
import 'package:ds_player/services/music/music_track.dart';
import 'package:ds_player/services/infra/storage_permission.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:path/path.dart' as p;

/// 下载任务态（会话态不持久化：done/failed 重启即弃，事实源=目录）
enum MusicDownloadStatus { queued, downloading, done, failed }

/// 单曲下载任务（升级篇 §5.1；不可变，变更经 [_mutate] 整体替换触发 Rx 刷新）
class MusicDownloadTask {
  /// = track.id（url md5，入队幂等键）
  final String key;
  final String title;
  final String artist;
  final String url;
  final Map<String, String> headers;

  /// 音频后缀（落盘扩展名）
  final String ext;

  /// 歌词原文（非空时落盘 <同名>.lrc）
  final String lrc;
  final MusicDownloadStatus status;

  /// 字节计数；total<=0 = 未知大小（进度条转圈态）
  final int received;
  final int total;
  final String error;
  final CancelToken? cancelToken;

  /// 洛雪素材（重试时重新解析直链，旧直链多已失效——
  /// 审计：下载重试不重解析）；非洛雪轨为 null
  final LxMusicInfo? lxInfo;
  final String lxQuality;

  /// 实际落盘文件名（同名冲突时带短哈希后缀，完成后回填）
  final String saveName;

  const MusicDownloadTask({
    required this.key,
    required this.title,
    required this.artist,
    required this.url,
    this.headers = const {},
    required this.ext,
    this.lrc = '',
    this.status = MusicDownloadStatus.queued,
    this.received = 0,
    this.total = 0,
    this.error = '',
    this.cancelToken,
    this.lxInfo,
    this.lxQuality = '320k',
    this.saveName = '',
  });

  MusicDownloadTask copyWith({
    MusicDownloadStatus? status,
    int? received,
    int? total,
    String? error,
    CancelToken? cancelToken,
    String? url,
    Map<String, String>? headers,
    String? saveName,
  }) =>
      MusicDownloadTask(
        key: key,
        title: title,
        artist: artist,
        url: url ?? this.url,
        headers: headers ?? this.headers,
        ext: ext,
        lrc: lrc,
        status: status ?? this.status,
        received: received ?? this.received,
        total: total ?? this.total,
        error: error ?? this.error,
        cancelToken: cancelToken ?? this.cancelToken,
        lxInfo: lxInfo,
        lxQuality: lxQuality,
        saveName: saveName ?? this.saveName,
      );
}

/// 下载文件名（升级篇 §5.2，纯函数）：artist 非空 →「artist - title」，
/// 非法字符 `\/:*?"<>|` 与控制符 → `_`，尾空白/点去净（Windows 目录语义）。
/// 重名不同后缀天然共存（文件名含 .ext）。
String downloadFileName({
  required String title,
  required String artist,
  required String ext,
}) {
  final a = artist.trim();
  final t = title.trim();
  final base = a.isNotEmpty ? '$a - $t' : t;
  final sanitized =
      base.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_').trim();
  final clean = sanitized.replaceAll(RegExp(r'[\s.]+$'), '');
  return '$clean.$ext';
}

/// 任务进度派生（UI 图标与 sheet 进度条共用）：null = 未知大小（转圈态）
double? downloadProgressOf(MusicDownloadTask t) =>
    t.total > 0 ? (t.received / t.total).clamp(0.0, 1.0) : null;

/// 收藏直链下载落盘（升级篇 §五）：串行队列并发 1（NovelDownloadService 模式
/// 裁剪版），dio.download 整文件下载（无断点续传，音频 3-10MB 级）。
/// 落盘目录 = LocalMusicService 主目录（Pref.musicLocalDir 同键双义）；
/// 完成后自动触发一次本地扫描（下载 → 本地分区可见闭环）。
class MusicDownloadService extends GetxService {
  static MusicDownloadService get to => Get.find();

  /// UI 订阅源（key = track.id）
  final tasks = RxMap<String, MusicDownloadTask>();

  final List<String> _queue = [];
  int _running = 0;

  /// 在途落盘路径预留（并发同名互踩防护：先到者占名，
  /// 后到者走短哈希后缀名）
  final Set<String> _reservedPaths = {};
  StreamSubscription<List<ConnectivityResult>>? _netSub;

  @override
  void onInit() {
    super.onInit();
    // 仅 WiFi 下载：网络恢复 WiFi 时补泵排队任务
    _netSub = Connectivity().onConnectivityChanged.listen((_) {
      unawaited(_pump());
    });
  }

  Future<bool> _wifiOk() async {
    if (!Pref.musicDownloadWifiOnly) return true;
    final net = await Connectivity().checkConnectivity();
    return net.contains(ConnectivityResult.wifi) ||
        net.contains(ConnectivityResult.ethernet);
  }

  /// 独立 Dio：T4Request 全局实例带 responseDecoder（utf8 化响应体），
  /// 二进制音频落盘禁走（py 源下载同坑）
  final _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 15),
    receiveTimeout: const Duration(minutes: 10),
  ));

  MusicDownloadTask? taskOf(String trackId) => tasks[trackId];

  /// 入队（已存在任务任意态幂等静默跳过——批量下载链防 toast 刷屏）；
  /// 权限缺失 toast + 终止
  Future<void> enqueue(MusicTrack track) async {
    final existing = tasks[track.id];
    if (existing != null &&
        existing.status != MusicDownloadStatus.failed &&
        existing.status != MusicDownloadStatus.done) {
      return;
    }
    if (!track.canFavorite) {
      SmartDialog.showToast('仅已解析音频直链可下载');
      return;
    }
    // 先同步占位再 await 校验：并发两次入队同一首时第二次
    // 看到占位直接返回（旧实现校验全在占位前，并发互踩）
    tasks[track.id] = MusicDownloadTask(
      key: track.id,
      title: track.title,
      artist: track.artist,
      url: track.url,
      headers: track.headers,
      ext: track.audioExt,
      lrc: track.lrc,
      lxInfo: track.lxInfo,
      lxQuality: track.lxQuality,
    );
    if (!await _wifiOk()) {
      tasks.remove(track.id);
      SmartDialog.showToast('已开启仅 WiFi 下载，当前不是 WiFi，未加入下载');
      return;
    }
    final err = await StoragePermission.ensureCompatible();
    if (err != null) {
      tasks.remove(track.id);
      SmartDialog.showToast(err);
      return;
    }
    if (!tasks.containsKey(track.id)) return; // 校验期间被取消
    _queue.add(track.id);
    unawaited(_pump());
  }

  /// 取消（下载中）/移除（任意态）；下载中先 cancelToken 中断
  void cancel(String key) {
    final task = tasks[key];
    if (task == null) return;
    final token = task.cancelToken;
    if (task.status == MusicDownloadStatus.downloading && token != null) {
      token.cancel();
      // _run 的 cancel 分支负责移除任务与半截文件清理
      return;
    }
    _queue.remove(key);
    tasks.remove(key);
  }

  /// 失败重试：洛雪轨先重新解析直链（旧直链多已过期，
  /// 拿旧地址重试必再失败）；解析失败如实标失败不入队
  Future<void> retry(String key) async {
    final task = tasks[key];
    if (task == null || task.status != MusicDownloadStatus.failed) return;
    var url = task.url;
    var headers = task.headers;
    final info = task.lxInfo;
    if (info != null) {
      try {
        final resolved = await LxSourceService.to.resolveMusicUrl(
            info, lxPickQuality(info.qualitys, task.lxQuality));
        url = resolved.url;
        headers = resolved.headers;
      } catch (e) {
        _mutate(
            key,
            task.copyWith(
                status: MusicDownloadStatus.failed, error: '重新解析失败：$e'));
        return;
      }
    }
    tasks.remove(key);
    await enqueue(MusicTrack(
      id: task.key,
      url: url,
      headers: headers,
      title: task.title,
      artist: task.artist,
      audioExt: task.ext,
      lrc: task.lrc,
      lxInfo: task.lxInfo,
      lxQuality: task.lxQuality,
    ));
  }

  void clearFinished() {
    tasks.removeWhere((_, t) =>
        t.status == MusicDownloadStatus.done ||
        t.status == MusicDownloadStatus.failed);
  }

  void _mutate(String key, MusicDownloadTask task) => tasks[key] = task;

  /// 下载泵：同时任务数取设置页 Pref.musicDownloadConcurrency（1~3，
  /// 默认 1 = 旧串行语义）；改大后下次入队即按新并发补位
  Future<void> _pump() async {
    if (_queue.isEmpty) return;
    // 仅 WiFi 且当前非 WiFi：整队等网络恢复（监听补泵），
    // 不逐个开跑再回队忙循环
    if (!await _wifiOk()) return;
    while (_queue.isNotEmpty &&
        _running < Pref.musicDownloadConcurrency) {
      final key = _queue.removeAt(0);
      final task = tasks[key];
      if (task == null) continue; // 已被取消/移除
      _running++;
      unawaited(_run(task).whenComplete(() {
        _running--;
        unawaited(_pump());
      }));
    }
  }

  Future<void> _run(MusicDownloadTask task) async {
    // 仅 WiFi 全程查（审计：只在入队查，排队期间切移动
    // 数据照样开下）：开下前复查，不是 WiFi 回队首等恢复
    if (!await _wifiOk()) {
      _queue.insert(0, task.key);
      _mutate(task.key,
          task.copyWith(status: MusicDownloadStatus.queued, error: ''));
      return;
    }
    final dirPath = LocalMusicService.to.dir.value;
    if (dirPath.isEmpty) {
      _mutate(task.key,
          task.copyWith(status: MusicDownloadStatus.failed, error: '下载目录未就绪'));
      return;
    }
    final dir = Directory(dirPath);
    if (!dir.existsSync()) {
      try {
        dir.createSync(recursive: true);
      } catch (e) {
        _mutate(task.key,
            task.copyWith(status: MusicDownloadStatus.failed, error: '$e'));
        return;
      }
    }
    final baseName = downloadFileName(
        title: task.title, artist: task.artist, ext: task.ext);
    // 同名冲突（审计：同名误判/并发破坏）：基础名已被别的歌
    // 占（文件存在但本地登记不是这首）或被并发任务预留时，
    // 走「名 [短哈希].ext」；后缀名存在即本首已落盘。
    final shortKey = task.key.length > 6 ? task.key.substring(0, 6) : task.key;
    final suffixName = task.ext.isEmpty
        ? '$baseName [$shortKey]'
        : '${baseName.substring(0, baseName.length - task.ext.length - 1)}'
            ' [$shortKey].${task.ext}';
    String pathOf(String name) => p.join(dirPath, name);
    bool sameSongAt(String path) => LocalMusicService.to.tracks.any((t) =>
        LocalMusicService.pathOf(t) == path &&
        t.title == task.title &&
        t.artist == task.artist);
    var saveName = baseName;
    final basePath = pathOf(baseName);
    if (_reservedPaths.contains(basePath) ||
        (File(basePath).existsSync() && !sameSongAt(basePath))) {
      saveName = suffixName;
    }
    final savePath = pathOf(saveName);
    final existing = File(savePath);
    if (existing.existsSync() && existing.lengthSync() > 0) {
      _mutate(
          task.key,
          task.copyWith(
            status: MusicDownloadStatus.done,
            received: existing.lengthSync(),
            total: existing.lengthSync(),
            saveName: saveName,
          ));
      return;
    }
    if (!_reservedPaths.add(savePath)) {
      // 同路径已被并发任务预留：回队尾稍后重试，不互踩
      _queue.add(task.key);
      return;
    }
    // 半截文件防护：.part 中转且文件名带任务键+时间戳唯一化
    // （旧实现同名任务共用一个 .part，并发互踩写坏）
    final tmpPath =
        '$savePath.$shortKey.${DateTime.now().millisecondsSinceEpoch}.part';
    final token = CancelToken();
    _mutate(
        task.key,
        task.copyWith(
          status: MusicDownloadStatus.downloading,
          cancelToken: token,
          saveName: saveName,
        ));
    try {
      var received = 0;
      var total = 0;
      await _dio.download(
        task.url,
        tmpPath,
        options: Options(headers: task.headers.isEmpty ? null : task.headers),
        onReceiveProgress: (r, t) {
          received = r;
          total = t;
          final cur = tasks[task.key];
          if (cur != null) {
            _mutate(task.key, cur.copyWith(received: r, total: t));
          }
        },
        cancelToken: token,
      );
      // 假成功校验（审计：下载假成功不校验）：空文件/截断/
      // 错误页 HTML·JSON 冒充音频一律判失败，不落盘不标完成
      final problem = _validateDownload(tmpPath, received, total);
      if (problem != null) {
        _deletePartial(tmpPath);
        _mutate(task.key,
            task.copyWith(status: MusicDownloadStatus.failed, error: problem));
        return;
      }
      // rename 前复查目标：期间被别的任务/用户放了同名文件
      // 就改落后缀名，绝不覆盖已有文件
      var finalPath = savePath;
      var finalName = saveName;
      if (File(finalPath).existsSync()) {
        finalName = suffixName;
        finalPath = pathOf(suffixName);
        if (File(finalPath).existsSync()) {
          _deletePartial(tmpPath);
          _mutate(
              task.key,
              task.copyWith(
                  status: MusicDownloadStatus.done, saveName: finalName));
          return;
        }
      }
      File(tmpPath).renameSync(finalPath);
      // 歌词同写（落盘后按最终名写，utf8）
      final lrc = task.lrc;
      if (lrc.isNotEmpty) {
        try {
          File('${p.withoutExtension(finalPath)}.lrc')
              .writeAsStringSync(lrc);
        } catch (_) {}
      }
      final size = File(finalPath).lengthSync();
      _mutate(
          task.key,
          task.copyWith(
            status: MusicDownloadStatus.done,
            received: size,
            total: size,
            saveName: finalName,
          ));
      // 闭环：落盘即入库 + 自动触发一次扫描（§5.1 完成语义）
      unawaited(LocalMusicService.to.scan());
    } on DioException catch (e) {
      if (CancelToken.isCancel(e)) {
        _deletePartial(tmpPath);
        tasks.remove(task.key);
        return;
      }
      _deletePartial(tmpPath);
      _mutate(task.key, task.copyWith(
        status: MusicDownloadStatus.failed,
        error: e.message ?? e.type.name,
      ));
    } catch (e) {
      _deletePartial(tmpPath);
      _mutate(task.key,
          task.copyWith(status: MusicDownloadStatus.failed, error: '$e'));
    } finally {
      _reservedPaths.remove(savePath);
    }
  }

  /// 下载产物校验：返回问题说明，null=通过。
  /// 空/过小、与 Content-Length 不符、文件头是 HTML/JSON
  /// 错误页都判假成功；音频魔数不认识但体积正常时放行
  /// （格式全要，不能因不认识容器误杀）。
  String? _validateDownload(String tmpPath, int received, int total) {
    final f = File(tmpPath);
    if (!f.existsSync()) return '下载失败：文件未落盘';
    final size = f.lengthSync();
    if (size <= 0) return '下载失败：文件为空';
    if (total > 0 && size != total) {
      return '下载不完整（$size/$total 字节），请重试';
    }
    if (received > 0 && size < received) {
      return '下载不完整，请重试';
    }
    try {
      final raf = f.openSync();
      final head = raf.readSync(size < 512 ? size : 512);
      raf.closeSync();
      final text = String.fromCharCodes(
              head.where((b) => b == 9 || b == 10 || b == 13 || b >= 32))
          .trimLeft()
          .toLowerCase();
      if (text.startsWith('<!doctype') ||
          text.startsWith('<html') ||
          text.startsWith('<?xml') ||
          (text.startsWith('{') && text.contains('"code"')) ||
          (text.startsWith('{') && text.contains('"error"'))) {
        return '下载失败：服务器返回的不是音频文件';
      }
      if (size < 1024) return '下载失败：文件过小，不是完整歌曲';
    } catch (_) {}
    return null;
  }

  void _deletePartial(String savePath) {
    try {
      final f = File(savePath);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }

  @override
  void onClose() {
    // 下载随进程死（无前台服务，§5.5）：中断全部在途任务并清半截文件
    for (final t in tasks.values) {
      if (t.status == MusicDownloadStatus.downloading) {
        t.cancelToken?.cancel();
      }
    }
    _netSub?.cancel();
    _dio.close();
    super.onClose();
  }

  static void logSummary() {
    final s = MusicDownloadService.to;
    debugPrint('[DSDEBUG] music_download: tasks=${s.tasks.length} '
        'queued=${s.tasks.values.where((t) => t.status == MusicDownloadStatus.queued).length} '
        'downloading=${s.tasks.values.where((t) => t.status == MusicDownloadStatus.downloading).length} '
        'done=${s.tasks.values.where((t) => t.status == MusicDownloadStatus.done).length} '
        'failed=${s.tasks.values.where((t) => t.status == MusicDownloadStatus.failed).length}');
  }
}
