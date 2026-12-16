import 'dart:io' show Directory, File, Platform;

import 'package:ds_player/services/music/music_track.dart';
import 'package:ds_player/services/infra/path_picker.dart';
import 'package:ds_player/services/infra/storage_permission.dart';
import 'package:ds_player/utils/app_root.dart';
import 'package:ds_player/utils/recursive_list.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// 本地音乐（我的音乐升级 §四 + §9.6 v2 对账模型）：Hive 盒 `musicLocal`
/// 为权威（key = 路径 md5），对账 = 存量逐条 existsSync 存活校验 + 主目录
/// （= 下载目录）浅扫补录新文件；全盘新发现只经雷达按需导入，不进常规
/// scan 路径。写路径遵守「put/delete 同步、写后 await + 重载 Rx」范式
/// （MusicFavoriteService 同款）。
class LocalMusicService extends GetxService {
  static LocalMusicService get to => Get.find();

  /// 本地轨（标题排序，Rx：本地分区列表直接订阅）
  final tracks = RxList<MusicTrack>();

  final scanning = false.obs;

  /// 生效目录（Pref 未设置时 onInit 异步解析平台默认；UI 空态说明用）
  final dir = ''.obs;

  /// 自选文件夹（2026-12-14 xu：音乐导入自己选本地文件夹）：物理路径，
  /// '' = 未选；持久化在 Pref.musicPickedFolder，递归扫描登记进盒
  final pickedFolder = ''.obs;

  /// 自选文件夹内已登记的歌数（_load 按路径归属现算，重启不丢口径）
  final pickedFolderCount = 0.obs;

  DateTime? lastScanAt;

  @override
  void onInit() {
    super.onInit();
    pickedFolder.value = Pref.musicPickedFolder;
    _resolveDir();
    _load();
  }

  Future<void> _resolveDir() async {
    final stored = Pref.musicLocalDir;
    if (stored.isNotEmpty) {
      dir.value = stored;
      return;
    }
    dir.value = Platform.isAndroid
        ? '/storage/emulated/0/cmplayer pro/music'
        : p.join((await getApplicationSupportDirectory()).path, 'music');
  }

  /// 本地文件引用（file:// 或裸路径）→ 纯路径（入库与存活校验共用）
  static String pathOf(MusicTrack t) => t.isLocal
      ? (t.url.startsWith('file://') ? Uri.parse(t.url).toFilePath() : t.url)
      : t.url;

  void _load() {
    // 显式 clear+addAll+refresh（clear 非同步实锤，assignAll 清空场景不可靠）
    final entries = GStorage.musicLocal.toMap().values
        .whereType<Map>()
        .map(MusicTrack.fromJson)
        .toList()
      ..sort((a, b) =>
          a.title.toLowerCase().compareTo(b.title.toLowerCase()));
    tracks
      ..clear()
      ..addAll(entries)
      ..refresh();
    final folder = pickedFolder.value;
    pickedFolderCount.value = folder.isEmpty
        ? 0
        : entries
            .where((t) => t.isLocal && p.isWithin(folder, pathOf(t)))
            .length;
  }

  /// 改下载/本地主目录（音乐设置「下载目录」）：落 Pref + 生效目录
  /// 立即切换 + 扫描新目录补录；旧目录已下载的歌登记保留（盒权威，
  /// 文件还在就还能播），新下载落新目录
  /// 返回是否切换成功。先验可写再切换：旧实现先落盘切换
  /// 再扫描，选了不可写目录后下载全落不进去且目录口径
  /// 已变（审计小项：目录口径）。
  Future<bool> setMainDir(String path) async {
    if (path.isEmpty) return false;
    if (path == dir.value) return true;
    final err = await StoragePermission.ensureCompatible();
    if (err != null) {
      SmartDialog.showToast(err);
      return false;
    }
    try {
      final d = Directory(path);
      if (!d.existsSync()) d.createSync(recursive: true);
      final probe = File(p.join(path, '.cmplayer_write_probe'));
      probe.writeAsStringSync('ok');
      probe.deleteSync();
    } catch (_) {
      SmartDialog.showToast('这个目录写不进去，换一个试试');
      return false;
    }
    Pref.musicLocalDir = path;
    dir.value = path;
    await scan();
    return true;
  }

  /// 写入单轨（导入/下载落盘登记共用），已存在覆盖更新
  Future<void> put(MusicTrack track) async {
    await GStorage.musicLocal.put(track.id, track.toJson());
    _load();
  }

  /// 批量导入（雷达勾选导入用），返回实际写入条数
  Future<int> putAll(List<MusicTrack> list) async {
    if (list.isEmpty) return 0;
    await GStorage.musicLocal
        .putAll({for (final t in list) t.id: t.toJson()});
    _load();
    return list.length;
  }

  Future<void> removeById(String id) async {
    if (!GStorage.musicLocal.containsKey(id)) return;
    await GStorage.musicLocal.delete(id);
    _load();
  }

  /// 是否已入库（雷达去重与结果页过滤用）
  bool has(String id) => GStorage.musicLocal.containsKey(id);

  /// 文件真被删才可删登记（审计：扫描权限/SD 未挂载删登记）：
  /// 父目录不存在/列不出（SD 未挂载、权限被收）时 existsSync
  /// 同样为假，但文件可能还在——一律保留登记，等挂载回来。
  /// [parentListable] 父目录可列缓存（同目录多条失效时
  /// 逐条 listSync 是 O(n²)，审计小项：本地扫描）
  static bool _confirmedGone(String path,
      [Map<String, bool>? parentListable]) {
    if (File(path).existsSync()) return false;
    final parentPath = p.dirname(path);
    final cached = parentListable?[parentPath];
    if (cached != null) return cached;
    final parent = Directory(parentPath);
    var listable = false;
    if (parent.existsSync()) {
      try {
        parent.listSync();
        listable = true;
      } catch (_) {
        listable = false;
      }
    }
    parentListable?[parentPath] = listable;
    return listable;
  }

  /// v2 对账扫描（升级篇 §9.6）：①盒权威——存量逐条 existsSync 剔除失效
  /// （雷达轨与下载轨一视同仁）；②主目录浅扫（不递归）补录新文件，同目录
  /// 同名 .lrc 随轨读入（验收清单 4）。返回 (剔除数, 补录数)。
  /// 权限缺失 → toast + 不动盒（扫描零写入原则）。
  Future<(int, int)> scan() async {
    if (scanning.value) return (0, 0);
    scanning.value = true;
    try {
      final err = await StoragePermission.ensureCompatible();
      if (err != null) {
        SmartDialog.showToast(err);
        return (0, 0);
      }
      final parentListable = <String, bool>{};
      final doomed = [
        for (final t in tracks)
          if (_confirmedGone(pathOf(t), parentListable)) t.id,
      ];
      final removed = doomed.length;
      if (doomed.isNotEmpty) {
        await GStorage.musicLocal.deleteAll(doomed);
        _load();
      }

      final dirPath = dir.value;
      var added = 0;
      // 旧默认目录 cmplayer/music 一并补录（只读），存量下载不丢；
      // 新目录照常创建、新下载落新目录
      for (final scanPath in AppRoot.withLegacy(dirPath)) {
        if (scanPath.isEmpty) continue;
        final d = Directory(scanPath);
        if (!d.existsSync()) {
          if (scanPath != dirPath) continue;
          d.createSync(recursive: true);
        }
        // 目录只列一次（旧实现 .part 清理与补录各 listSync
        // 一遍）；新文件收集后 putAll 一次落盘、_load 一次，
        // 不逐首 await put（大目录 O(n) 次写盘往返）
        final entries = d.listSync();
        for (final e in entries) {
          if (e is File && e.path.endsWith('.part')) {
            // 只清陈年残留：在途下载的 .part 是新文件，
            // 扫描误清会把并发下载写坏（下载完成触发扫描）
            try {
              final age = DateTime.now().difference(e.statSync().modified);
              if (age > const Duration(hours: 24)) e.deleteSync();
            } catch (_) {}
          }
        }
        final fresh = <String, Map<String, dynamic>>{};
        for (final e in entries) {
          if (e is! File) continue;
          final ext = p.extension(e.path).replaceFirst('.', '').toLowerCase();
          if (!kMusicAudioExt.contains(ext)) continue;
          final url = Uri.file(e.path).toString();
          final id = musicTrackId(url);
          if (GStorage.musicLocal.containsKey(id) ||
              fresh.containsKey(id)) {
            continue;
          }
          final (title, artist) = parseLocalMusicName(p.basename(e.path));
          fresh[id] = MusicTrack(
            id: id,
            url: url,
            title: title,
            artist: artist,
            audioExt: ext,
            siteName: '本地',
            lrc: _readSiblingLrc(e.path),
          ).toJson();
        }
        if (fresh.isNotEmpty) {
          await GStorage.musicLocal.putAll(fresh);
          added += fresh.length;
          _load();
        }
      }
      lastScanAt = DateTime.now();
      debugPrint('[DSDEBUG] local_music scan: -$removed +$added '
          'dir=$dirPath total=${tracks.length}');
      return (removed, added);
    } catch (e) {
      debugPrint('[DSDEBUG] local_music scan error: $e');
      SmartDialog.showToast('本地扫描失败：$e');
      return (0, 0);
    } finally {
      scanning.value = false;
    }
  }

  /// 自选文件夹显示名（路径尾段；根目录等取不到尾段时回落全路径）
  String get pickedFolderName {
    final folder = pickedFolder.value;
    if (folder.isEmpty) return '';
    final name = p.basename(folder);
    return name.isEmpty ? folder : name;
  }

  /// 选择文件夹导入（2026-12-14 xu）：权限 → 系统目录选择器
  /// （PathPicker 与文件夹导入源同通道，Android SAF 拿物理路径）→
  /// 递归扫描登记。取消/无权限/不可读均中文 toast、不动已选文件夹。
  Future<void> pickFolder() async {
    if (scanning.value) return;
    // 没权限先走授权流程再进选择器（folder_import 同款：否则选完
    // dart:io 列不出文件，误报空文件夹）
    if (!await StoragePermission.has()) {
      final err = await StoragePermission.ensureCompatible();
      if (err != null) {
        SmartDialog.showToast(err);
        return;
      }
    }
    final folderPath = await PathPicker.pickDirectory();
    if (folderPath == null || folderPath.isEmpty) {
      // PathPicker 解析失败已 toast 引导，此处补取消提示
      SmartDialog.showToast('已取消，未选择文件夹');
      return;
    }
    await _scanPickedFolder(folderPath, isNewPick: true);
  }

  /// 重新扫描已选文件夹（新增补录 + 文件已删的登记剔除）
  Future<void> rescanPickedFolder() async {
    if (scanning.value) return;
    final folder = pickedFolder.value;
    if (folder.isEmpty) {
      SmartDialog.showToast('还没选择文件夹，先选一个吧');
      return;
    }
    await _scanPickedFolder(folder, isNewPick: false);
  }

  /// 递归扫描自选文件夹并登记（只登记不搬运、按路径 md5 去重；
  /// 同目录同名 .lrc 随轨读入，与 scan() 同约定）。
  /// 不可读/不存在 → toast 且不落盘（保留旧选择）；空文件夹 → 落盘
  /// 并 toast（之后往里放歌可重新扫描）。
  Future<void> _scanPickedFolder(String folderPath,
      {required bool isNewPick}) async {
    if (scanning.value) return;
    scanning.value = true;
    try {
      final d = Directory(folderPath);
      if (!d.existsSync()) {
        SmartDialog.showToast('文件夹不存在或无法访问');
        return;
      }
      // 可读性探测：列不出 = 没权限，别当成空文件夹报 0 首
      try {
        d.listSync();
      } catch (_) {
        SmartDialog.showToast(
            '文件夹无法读取：请先在系统设置里给 CMplayer 开「所有文件访问」权限');
        return;
      }
      final folderName = p.basename(folderPath);
      var found = 0;
      final fresh = <String, Map<String, dynamic>>{};
      for (final e in listFilesDeep(d, maxDepth: 8)) {
        final ext =
            p.extension(e.path).replaceFirst('.', '').toLowerCase();
        if (!kMusicAudioExt.contains(ext)) continue;
        found++;
        final url = Uri.file(p.normalize(e.path)).toString();
        final id = musicTrackId(url);
        if (GStorage.musicLocal.containsKey(id) ||
            fresh.containsKey(id)) {
          continue;
        }
        final (title, artist) = parseLocalMusicName(p.basename(e.path));
        fresh[id] = MusicTrack(
          id: id,
          url: url,
          title: title,
          artist: artist,
          audioExt: ext,
          siteName: folderName.isEmpty ? '本地' : folderName,
          lrc: _readSiblingLrc(e.path),
        ).toJson();
      }
      if (fresh.isNotEmpty) {
        await GStorage.musicLocal.putAll(fresh);
      }
      final added = fresh.length;
      // 重新扫描时剔除该文件夹下文件已删的登记（新选不剔旧文件夹的，
      // 换文件夹不删歌，只登记不搬运）
      var removed = 0;
      if (!isNewPick) {
        final parentListable = <String, bool>{};
        final doomed = [
          for (final t in tracks)
            if (t.isLocal &&
                p.isWithin(folderPath, pathOf(t)) &&
                _confirmedGone(pathOf(t), parentListable))
              t.id,
        ];
        removed = doomed.length;
        if (doomed.isNotEmpty) {
          await GStorage.musicLocal.deleteAll(doomed);
        }
      }
      // 扫通了才落盘选择（空文件夹也落盘，UI 显示 0 首可重新扫描）
      Pref.musicPickedFolder = folderPath;
      pickedFolder.value = folderPath;
      _load();
      lastScanAt = DateTime.now();
      debugPrint('[DSDEBUG] local_music folder: $folderPath '
          'found=$found +$added -$removed total=${tracks.length}');
      if (found == 0) {
        SmartDialog.showToast('这个文件夹里没有找到音乐文件');
      } else if (added > 0) {
        SmartDialog.showToast('已添加 $added 首，共找到 $found 首');
      } else {
        SmartDialog.showToast(
            removed > 0 ? '扫描完成，移除失效 $removed 首' : '扫描完成，没有新增歌曲');
      }
    } catch (e) {
      debugPrint('[DSDEBUG] local_music folder error: $e');
      SmartDialog.showToast('文件夹扫描失败：$e');
    } finally {
      scanning.value = false;
    }
  }

  /// 同目录同名 .lrc 歌词随轨恢复（下载服务同写约定）；读失败忽略
  static String _readSiblingLrc(String audioPath) {
    final lrcPath = '${p.withoutExtension(audioPath)}.lrc';
    try {
      final f = File(lrcPath);
      return f.existsSync() ? f.readAsStringSync() : '';
    } catch (_) {
      return '';
    }
  }
}
