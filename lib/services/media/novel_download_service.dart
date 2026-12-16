import 'package:ds_player/utils/box_backup.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'dart:async' show Completer, TimeoutException, unawaited;
import 'dart:convert' show jsonEncode, utf8;
import 'dart:io' show Directory, File;

import 'package:crypto/crypto.dart' show sha1;
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/book/epub_import.dart';
import 'package:ds_player/services/book/local_book_parse.dart';
import 'package:ds_player/services/book/mobi_import.dart';
import 'package:ds_player/services/site/local_source_limits.dart';
import 'package:ds_player/services/t4/play_resolver.dart';
import 'package:ds_player/services/t4/t4_client.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/utils/path_utils.dart' show appSupportDirPath;
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_pref.dart' show Pref;
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:get/get.dart';
import 'package:path/path.dart' as path;

/// 章节下载状态（novelShelf 逐章模型，docs/reader/READER-DESIGN.md §八 P2）
abstract final class ChapterStatus {
  static const int pending = 0; // 待下载
  static const int done = 1; // 已下载
  static const int failed = 2; // 下载失败（可重试）
  static const int excluded = 3; // 选章时未勾选（不入队）
}

/// 书架条目类型（docs/reader/BOOKSHELF-DESIGN.md §3.1/§3.3）
abstract final class ShelfKind {
  /// 下载书（站源离线下载；旧数据缺省值）
  static const String shelf = 'shelf';

  /// 本地导入（txt 导入按章切文件，site 为空）
  static const String local = 'local';

  /// 在线收藏联动条目（仅元数据，点击跳详情，下载后升级为 shelf）
  static const String online = 'online';

  /// 「阅读」书源在线书（Pro）：目录已落盘，正文逐章抓取缓存
  static const String legado = 'legado';
}

/// 书架条目/下载任务元数据（novelShelf box value，docs/reader/READER-DESIGN.md §5.1）。
/// 正文不进 Hive：`<appSupport>/novels/<key>/<章序>.txt` 一章一文件；
/// 章节名 + 逐章状态在 `<dir>/chapters.json`（防 Hive 大字段膨胀与整箱写坏）。
class NovelShelfItem {
  /// box key = sha1(siteKey:vodId)；本地书 = `local_<id>`
  final String key;
  final Map site;
  final String vodId;
  final String vodName;
  String vodPic;
  String author;

  /// 本地导入格式：''（下载/在线/txt 旧数据）/ txt / epub / mobi /
  /// azw3 / pdf。pdf 条目正文不切章，文件存 bookDir/book.pdf，
  /// chapterTotal = 总页数、lastReadChapter = 当前页（0 起）。
  String format;

  /// 本地导入源文件物理路径（文件夹导入去重依据；单文件导入经
  /// file_picker 拿的是 cache 拷贝路径不稳定，故不记，恒 ''；
  /// 下载书/在线条目亦 ''）。正文已切章落盘，此路径只作身份标记，
  /// 源文件移走/删除不影响已导入书的阅读。
  final String localPath;

  /// 条目类型：shelf 下载书 / local 本地导入 / online 在线收藏（§BOOKSHELF）
  String kind;

  /// 内容形态（书架筛选维）：'novel' / 'comic'（在线条目按源类型判定写入，
  /// 下载书/本地导入恒 novel——漫画下载不在本期范围）
  String sourceKind;

  /// 收藏关联标记（统一书柜：取消收藏时纯在线条目删除，已有内容的仅摘标记）
  bool favMark;

  /// 章节总数（追更追加新章时可变）
  int chapterTotal;
  final int lineIndex;

  /// 逐章状态（与 chapters.json 的 status 同步；空 = 旧前缀模型待迁移）
  List<int> chapterStatus;

  /// 兼容字段：已下章数（= chapterStatus 里 done 的数量；旧版本 UI 依赖）
  int downloadedUpTo;
  String status; // downloading | paused | done | failed | partial
  int lastReadChapter;
  double lastReadRatio;

  /// 最近一次阅读时间（毫秒，Pro 0.0.28）：阅读记录按它排序，
  /// 不是入架时间 shelfTime——旧版记录不跟随最近读就是排错了键
  int lastReadAt;
  final int shelfTime;

  NovelShelfItem({
    required this.key,
    required this.site,
    required this.vodId,
    required this.vodName,
    required this.vodPic,
    required this.author,
    this.localPath = '',
    this.format = '',
    this.kind = ShelfKind.shelf,
    this.sourceKind = 'novel',
    this.favMark = false,
    required this.chapterTotal,
    required this.lineIndex,
    List<int>? chapterStatus,
    this.downloadedUpTo = 0,
    this.status = 'paused',
    this.lastReadChapter = 0,
    this.lastReadRatio = 0,
    this.lastReadAt = 0,
    required this.shelfTime,
  }) : chapterStatus = chapterStatus ?? const [];

  // ===== 逐章状态派生（UI 只读这些，不直接摸 chapterStatus）=====
  int get doneCount =>
      chapterStatus.where((s) => s == ChapterStatus.done).length;
  int get failedCount =>
      chapterStatus.where((s) => s == ChapterStatus.failed).length;
  int get pendingCount =>
      chapterStatus.where((s) => s == ChapterStatus.pending).length;

  /// 队列还有活干吗（待下 > 0 才需要 downloading）
  bool get hasPending => pendingCount > 0;

  factory NovelShelfItem.fromJson(Map<String, dynamic> json) =>
      NovelShelfItem(
        key: json['key'] as String,
        site: Map<String, dynamic>.from(json['site'] as Map),
        vodId: json['vodId'] as String? ?? '',
        vodName: json['vodName'] as String? ?? '',
        vodPic: json['vodPic'] as String? ?? '',
        author: json['author'] as String? ?? '',
        localPath: json['localPath'] as String? ?? '',
        format: json['format'] as String? ?? '',
        kind: json['kind'] as String? ?? ShelfKind.shelf,
        sourceKind: json['sourceKind'] as String? ?? 'novel',
        favMark: json['favMark'] as bool? ?? false,
        chapterTotal: json['chapterTotal'] as int? ?? 0,
        lineIndex: json['lineIndex'] as int? ?? 0,
        chapterStatus: (json['chapterStatus'] as List?)
            ?.map((e) => (e as num).toInt())
            .toList(),
        downloadedUpTo: json['downloadedUpTo'] as int? ?? 0,
        status: json['status'] as String? ?? 'paused',
        lastReadChapter: json['lastReadChapter'] as int? ?? 0,
        lastReadRatio: (json['lastReadRatio'] as num?)?.toDouble() ?? 0,
        lastReadAt: json['lastReadAt'] as int? ?? 0,
        shelfTime: json['shelfTime'] as int? ?? 0,
      );

  Map<String, dynamic> toJson() => {
        'key': key,
        'site': site,
        'vodId': vodId,
        'vodName': vodName,
        'vodPic': vodPic,
        'author': author,
        'localPath': localPath,
        'format': format,
        'kind': kind,
        'sourceKind': sourceKind,
        'favMark': favMark,
        'chapterTotal': chapterTotal,
        'lineIndex': lineIndex,
        'chapterStatus': chapterStatus,
        'downloadedUpTo': doneCount, // 落盘时始终与逐章状态对齐（兼容旧 UI）
        'status': status,
        'lastReadChapter': lastReadChapter,
        'lastReadRatio': lastReadRatio,
        'lastReadAt': lastReadAt,
        'shelfTime': shelfTime,
      };
}

/// 小说离线下载服务（docs/reader/READER-DESIGN.md §5.2 + §八 P2）：
/// 任务队列串行逐章（并发 1 对源友好）；**逐章状态模型**——失败章标记跳过
/// 继续后续章（解「一个坏章卡死整本」），任务收尾按失败章派生 partial；
/// 断点续传（已存在章节文件跳过）；暂停 = 停止取队不删文件。
/// 备份纪律：novelShelf 元数据首期**不进** SiteBackup JSON（正文文件
/// 本就不进），丢失影响 = 书架清空需重新下载，文档明示（§5.3 评估结论）。
class NovelDownloadService extends GetxService {
  static NovelDownloadService get to => Get.find();

  /// UI 订阅源：key → item（与 novelShelf box 同步）
  final items = RxMap<String, NovelShelfItem>();

  /// 会话内章节表缓存（重启恢复任务时重新 detail 填充）
  final Map<String, List<T4Episode>> _episodes = {};

  /// 书架 key → 线路名（T4 协议的 flag=playFrom 段）：逐章 play 传参用。
  /// 阅读链恒传 playFlag（detail_controller 三处 resolve），下载链此前
  /// 硬编码空串——多线路源 playerContent 按 flag 分线路会拿错/拿空
  /// （2026-10-10 补齐）。会话级内存：重启后 _resumeInterrupted 从 detail
  /// 重拉时回填，无需持久化
  final Map<String, String> _lineFlags = {};

  /// 串行队列（并发 1）
  final List<String> _queue = [];
  String? _runningKey;
  bool _stopped = false;

  /// 任务代次：删除/清空/改目录时 +1，在途下载 await 回来见代次
  /// 变化即丢弃结果——不写文件、不落盘，防删掉的书复活
  final Map<String, int> _taskGen = {};

  /// 已删书墓碑：旧 item 对象的迟到 _persist（封面/进度/下载收尾）
  /// 不得把条目写回书架；明确重新加入（下载/导入/恢复）才清除
  final Set<String> _deletedKeys = {};

  /// 在途任务完成信号（改目录前等它真正退出，防搬移中写回旧目录）
  Future<void>? _runningDone;

  /// 书代次：删除/清空/改目录时 +1。后台预取封面/预取
  /// 章节/本地封面提取在写盘前核对代次，删后同 key 重新
  /// 入架也不会把旧书的封面/章节串进新书（审计严重项）
  final Map<String, int> _bookGen = {};
  int generationOf(String key) => _bookGen[key] ?? 0;
  void _bumpGeneration(String key) =>
      _bookGen[key] = generationOf(key) + 1;

  /// 改下载目录进行中：书文件夹写入口（章节 meta/书签/
  /// 字体/划线）等它完成再写，防搬移期写回旧目录复活
  /// 旧文件夹/丢数据（审计严重项：搬移期写竞态）
  static Completer<void>? _rootMoveGate;
  static Future<void> waitRootMove() async {
    final gate = _rootMoveGate;
    if (gate != null) await gate.future;
  }

  static bool get rootMoving => _rootMoveGate != null;

  int _genOf(String key) => _taskGen[key] ?? 0;
  void _cancelTask(String key) {
    _taskGen[key] = _genOf(key) + 1;
    _queue.remove(key);
  }

  /// 下载速度采样：key → 最近若干章完成时间戳（进度条旁速度/剩余估算）
  final Map<String, List<DateTime>> _speedStamps = {};

  static String shelfKey(String siteKey, String vodId) =>
      sha1.convert(utf8.encode('$siteKey:$vodId')).toString();

  /// 书籍下载根目录（Pro 0.0.31 下载地址管理）：自选目录优先，
  /// 未选 = 应用目录 novels（旧行为不变）
  static String get downloadRootPath {
    final custom = Pref.bookDownloadDir.trim();
    return custom.isEmpty
        ? path.join(appSupportDirPath, 'novels')
        : custom;
  }

  static bool get hasCustomDownloadDir =>
      Pref.bookDownloadDir.trim().isNotEmpty;

  /// key → 目录名：正常 key（sha1/local_…）原样；含路径分隔符/
  /// `..` 的异常 key（坏备份注入）哈希化，绝不穿出下载根目录
  static String dirNameForKey(String key) =>
      RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]*$').hasMatch(key)
          ? key
          : 'k_${sha1.convert(utf8.encode(key))}';

  /// 正文目录路径（不建目录，纯读路径用它，防删书后
  /// 读一次就把空文件夹写回成孤儿目录）
  static String bookDirPath(String key) =>
      path.join(downloadRootPath, dirNameForKey(key));

  /// 正文目录：`<下载根目录>/<key>`（每书一文件夹）。
  /// [create]=false 只给路径不建目录（读路径用）。
  static Directory bookDir(String key, {bool create = true}) {
    final dir = Directory(bookDirPath(key));
    if (create && !dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }

  /// 每本书的来源地址（下载管理页展示）：本地书显源文件路径，
  /// 书源书显源名+源址，站源书显源 key/api，拿不到显「—」
  static String sourceAddressOf(NovelShelfItem item) {
    if (item.localPath.isNotEmpty) return item.localPath;
    final name = item.site['sourceName']?.toString() ?? '';
    final api = item.site['api']?.toString() ?? '';
    final key = item.site['key']?.toString() ?? '';
    final addr = api.isNotEmpty ? api : key;
    if (name.isNotEmpty && addr.isNotEmpty) return '$name · $addr';
    if (name.isNotEmpty) return name;
    return addr.isEmpty ? '—' : addr;
  }

  /// 改下载目录：把旧根目录下每本书的文件夹整体搬到新根目录
  /// （正文/书签/划线/原版资源都在书文件夹里，一起搬），
  /// 搬完才落 Pref；任一本搬失败回滚已搬的并抛错，旧目录继续用。
  /// [newRoot] 空串 = 恢复默认应用目录。
  Future<void> changeDownloadRoot(String newRoot) async {
    final oldRoot = downloadRootPath;
    final target = newRoot.trim().isEmpty
        ? path.join(appSupportDirPath, 'novels')
        : newRoot.trim();
    if (path.equals(oldRoot, target)) return;
    // 新旧目录互为父子会套娃（搬进自己肚子里/把父目录搬走），直接拒
    final oldNorm = path.normalize(path.absolute(oldRoot));
    final targetNorm = path.normalize(path.absolute(target));
    if (path.isWithin(oldNorm, targetNorm) ||
        path.isWithin(targetNorm, oldNorm)) {
      throw '新目录不能放在旧下载目录里面，也不能把旧目录包含进去，'
          '请选一个不相干的文件夹';
    }
    if (_rootMoveGate != null) throw '正在改下载目录，请等它完成';
    final gate = Completer<void>();
    _rootMoveGate = gate;
    try {
      // 停队并取消在途：等正在跑的那章真正退出再搬，防它 await
      // 回来把章节写回旧目录（搬完又冒出旧文件夹/丢章）；
      // 代次 +1 让后台封面/章节预取写盘前自弃
      for (final key in items.keys.toList()) {
        _cancelTask(key);
        _bumpGeneration(key);
        final item = items[key];
        if (item != null && item.status == 'downloading') {
          item.status = 'paused';
          _persist(item);
        }
      }
      _queue.clear();
      final running = _runningDone;
      if (running != null) {
        try {
          await running;
        } catch (_) {}
      }
      final moved = <(Directory, Directory)>[];
      try {
        Directory(target).createSync(recursive: true);
        // 写探针：唯一文件名独占创建，只删自己这份——固定名
        // .cm_write_test 会删掉用户同名文件（审计严重项）
        final probe = File(path.join(
          target,
          '.cm_write_test_${DateTime.now().microsecondsSinceEpoch}'
          '_${identityHashCode(this)}',
        ));
        try {
          probe
            ..createSync(exclusive: true)
            ..writeAsStringSync('1', flush: true);
        } finally {
          try {
            if (probe.existsSync()) probe.deleteSync();
          } catch (_) {}
        }
        // 预检全部目标：任一同名文件夹存在就整批不搬，
        // 不搬一半才发现冲突再回滚
        for (final key in items.keys) {
          final src = Directory(path.join(oldRoot, dirNameForKey(key)));
          if (!src.existsSync()) continue;
          final dest = Directory(path.join(target, dirNameForKey(key)));
          if (dest.existsSync()) {
            throw '新目录里已有同名文件夹 ${dirNameForKey(key)}，未搬动';
          }
        }
        // 只搬书架里每本书自己的文件夹：自选目录里用户放的其它
        // 文件/文件夹一律不动（旧版把根下全部子文件夹都搬走）
        for (final key in items.keys) {
          final src = Directory(path.join(oldRoot, dirNameForKey(key)));
          if (!src.existsSync()) continue;
          final dest =
              Directory(path.join(target, dirNameForKey(key)));
          if (dest.existsSync()) {
            throw '新目录里已有同名文件夹 ${dirNameForKey(key)}，未搬动';
          }
          try {
            src.renameSync(dest.path);
          } catch (_) {
            // 跨存储 rename 不行就复制后删；复制中途失败清掉半成品
            try {
              await _copyTree(src, dest);
            } catch (_) {
              try {
                if (dest.existsSync()) {
                  await dest.delete(recursive: true);
                }
              } catch (_) {}
              rethrow;
            }
            await src.delete(recursive: true);
          }
          moved.add((dest, src));
        }
      } catch (err) {
        for (final (dest, back) in moved.reversed) {
          try {
            if (dest.existsSync() && !back.existsSync()) {
              try {
                dest.renameSync(back.path);
              } catch (_) {
                await _copyTree(dest, back);
                await dest.delete(recursive: true);
              }
            }
          } catch (_) {}
        }
        rethrow;
      }
      Pref.setBookDownloadDir(newRoot.trim());
      // 条目里 file:// 封面是绝对路径：随目录搬移改写到
      // 新根，手动封面不因改目录永久变书脊（审计严重项）
      for (final item in items.values) {
        final pic = item.vodPic;
        if (!pic.startsWith('file://')) continue;
        String fp;
        try {
          fp = Uri.parse(pic).toFilePath();
        } catch (_) {
          fp = pic.substring(7);
        }
        if (path.isWithin(oldNorm, path.normalize(fp))) {
          final rel = path.relative(path.normalize(fp), from: oldNorm);
          item.vodPic = 'file://${path.join(targetNorm, rel)}';
          _persist(item);
        }
      }
      items.refresh();
    } finally {
      _rootMoveGate = null;
      if (!gate.isCompleted) gate.complete();
    }
  }

  static Future<void> _copyTree(Directory src, Directory dest) async {
    dest.createSync(recursive: true);
    await for (final e in src.list(recursive: true, followLinks: false)) {
      final rel = path.relative(e.path, from: src.path);
      if (e is Directory) {
        Directory(path.join(dest.path, rel)).createSync(recursive: true);
      } else if (e is File) {
        final out = File(path.join(dest.path, rel));
        out.parent.createSync(recursive: true);
        await e.copy(out.path);
      }
    }
  }

  static File chapterFile(String key, int index) =>
      File(path.join(bookDirPath(key), '$index.txt'));

  static File chaptersMetaFile(String key) =>
      File(path.join(bookDirPath(key), 'chapters.json'));

  // ===== 纯函数（单测覆盖，test/reader_download_test.dart）=====

  /// 旧前缀模型 → 逐章状态迁移：前 downloadedUpTo 个视为已下，其余待下
  static List<int> migrateChapterStatus({
    required int total,
    required int downloadedUpTo,
  }) {
    final done = downloadedUpTo.clamp(0, total);
    return [
      for (var i = 0; i < total; i++)
        i < done ? ChapterStatus.done : ChapterStatus.pending,
    ];
  }

  /// 选章 → 状态数组：selection 为 null = 全部；previous 有值时保留
  /// 既有 done/failed 语义（重复下载不重下已成功章），只调整勾选范围
  static List<int> initialStatusFor({
    required int total,
    List<int>? selection,
    List<int>? previous,
  }) {
    final inRange =
        selection?.toSet();
    return [
      for (var i = 0; i < total; i++)
        if (inRange != null && !inRange.contains(i))
          ChapterStatus.excluded
        else if (previous != null &&
            i < previous.length &&
            (previous[i] == ChapterStatus.done ||
                previous[i] == ChapterStatus.failed))
          previous[i]
        else
          ChapterStatus.pending,
    ];
  }

  /// 任务收尾状态派生：有失败章 → partial；无待下 → done（excluded 不算
  /// 待办）；其余 → paused
  static String deriveTaskStatus(List<int> status) {
    if (status.any((s) => s == ChapterStatus.failed)) return 'partial';
    if (!status.any((s) => s == ChapterStatus.pending)) return 'done';
    return 'paused';
  }

  /// 下载速度（章/分钟）：按最近完成时间戳的首尾差估算；样本 <2 或时间跨
  /// 度过短返回 null（显示不出来比显示 0 好）
  static double? chaptersPerMin(List<DateTime> stamps) {
    if (stamps.length < 2) return null;
    final sorted = stamps.toList()..sort();
    final seconds =
        sorted.last.difference(sorted.first).inMilliseconds / 1000;
    if (seconds < 5) return null;
    return (stamps.length - 1) / (seconds / 60);
  }

  // ===== 章节元数据读写 =====

  /// 章节名列表（离线阅读章节表；兼容旧 List 与新 {names, status} 两种格式）
  static List<String> loadChapterNames(String key) {
    try {
      final f = chaptersMetaFile(key);
      if (!f.existsSync()) return const [];
      final raw = JsonUtils.parseStrict(f.readAsStringSync());
      if (raw is List) return raw.whereType<String>().toList();
      if (raw is Map && raw['names'] is List) {
        return (raw['names'] as List).whereType<String>().toList();
      }
    } catch (_) {}
    return const [];
  }

  /// 逐章状态（chapters.json 的 status；缺文件/旧格式返回空 = 待迁移）
  static List<int> loadChapterStatuses(String key) {
    try {
      final f = chaptersMetaFile(key);
      if (!f.existsSync()) return const [];
      final raw = JsonUtils.parseStrict(f.readAsStringSync());
      if (raw is Map && raw['status'] is List) {
        return (raw['status'] as List).map((e) => (e as num).toInt()).toList();
      }
    } catch (_) {}
    return const [];
  }

  /// 章节名 + 状态全量落盘（覆盖式，章名/状态以最新队列为准）
  static Future<void> writeChapterMeta(
    String key,
    List<String> names,
    List<int> statuses,
  ) async {
    await waitRootMove();
    try {
      bookDir(key);
      await chaptersMetaFile(key).writeAsString(
        jsonEncode({'names': names, 'status': statuses}),
        flush: true,
      );
    } catch (_) {}
  }

  /// 是否已有第 [index] 章正文
  static bool hasChapter(String key, int index) =>
      chapterFile(key, index).existsSync();

  /// 读章正文（离线渲染用）
  static Future<String?> readChapter(String key, int index) async {
    try {
      final f = chapterFile(key, index);
      if (!f.existsSync()) return null;
      return await f.readAsString();
    } catch (_) {
      return null;
    }
  }

  @override
  void onInit() {
    super.onInit();
    _loadFromBox();
    unawaited(_resumeInterrupted());
  }

  /// 备份恢复后的重载入口（BACKUP-RESTORE §5.5 分发重载）：重建书架内存态。
  /// 正在进行的下载任务引用旧 item 对象，属恢复与下载并发的低概率竞态，
  /// 不做暂停编排（恢复是重操作，用户不会边下边恢复）
  void reloadFromBox() => _loadFromBox();

  void _loadFromBox() {
    items
      ..clear()
      ..addAll({
        for (final e in GStorage.novelShelf.toMap().entries)
          e.key as String:
              NovelShelfItem.fromJson(Map<String, dynamic>.from(e.value as Map)),
      });
    // 旧前缀模型迁移：chapterStatus 空 → 按 downloadedUpTo 前缀生成并落盘
    for (final item in items.values) {
      if (item.format != 'pdf' &&
          item.chapterStatus.isEmpty &&
          item.chapterTotal > 0) {
        item.chapterStatus = migrateChapterStatus(
          total: item.chapterTotal,
          downloadedUpTo: item.downloadedUpTo,
        );
        _persist(item);
      }
    }
  }

  void _persist(NovelShelfItem item) {
    if (_deletedKeys.contains(item.key)) return; // 已删不复活
    GStorage.novelShelf.put(item.key, item.toJson());
    items[item.key] = item;
    items.refresh();
    // L1 防损拍点（G2c）：下载期每章都会 _persist，BoxBackup 内部 60s 节流
    BoxBackups.novelShelf.save();
  }

  /// 启动下载/收进书架（详情页「下载」选章入口 / 阅读器顶栏「下载整本」）。
  /// [episodes] 当前线路完整章节表（含章名，写 chapters.json）；
  /// [lineName] 当前线路名（T4 协议的 flag=playFrom 段——逐章 play 必传，
  /// 多线路源的 playerContent 按 flag 分线路，空 flag 会拿错/拿空播放信息）；
  /// [indices] 选中的章节序号（null = 全部；追加新章节时保留既有状态）。
  Future<NovelShelfItem> startDownload({
    required SiteTuple tuple,
    required String vodId,
    required String vodName,
    required String vodPic,
    required String author,
    required int lineIndex,
    required String lineName,
    required List<T4Episode> episodes,
    List<int>? indices,
  }) async {
    final key = shelfKey(tuple.key, vodId);
    _deletedKeys.remove(key); // 明确重新下载，清墓碑
    final prev = items[key]?.chapterStatus;
    final item = items[key] ??
        NovelShelfItem(
          key: key,
          site: tuple.toMap(),
          vodId: vodId,
          vodName: vodName,
          vodPic: vodPic,
          author: author,
          chapterTotal: episodes.length,
          lineIndex: lineIndex,
          shelfTime: DateTime.now().millisecondsSinceEpoch,
        );
    // ignore: cascade_invocations
    item
      ..chapterTotal = episodes.length
      ..chapterStatus = initialStatusFor(
        total: episodes.length,
        selection: indices,
        previous: prev,
      )
      ..status = 'downloading';
    _episodes[key] = episodes;
    _lineFlags[key] = lineName;
    // 章节名 meta 全量落盘（覆盖式，章名以最新 detail 为准）
    await writeChapterMeta(
        key, [for (final e in episodes) e.name], item.chapterStatus);
    _persist(item);
    _enqueue(key);
    return item;
  }

  void pause(String key) {
    final item = items[key];
    if (item == null || item.status == 'done' || item.status == 'partial') {
      return;
    }
    item.status = 'paused';
    _persist(item);
    _queue.remove(key);
    // 不清 _runningKey：正在 await 的那章还没退出，清了队列会
    // 立刻放行下一本并发跑（旧版并发 bug）；循环见 paused 自行
    // 退出后由 _runTask 收尾清 running 并 pump 下一本
  }

  void resume(String key) {
    final item = items[key];
    if (item == null || !item.hasPending) return;
    item.status = 'downloading';
    _persist(item);
    _enqueue(key);
  }

  /// 重试全部失败章（任务卡「重试失败章」/ DebugAutomation download retry_failed）
  void retryFailed(String key) {
    final item = items[key];
    if (item == null || item.failedCount == 0) return;
    for (var i = 0; i < item.chapterStatus.length; i++) {
      if (item.chapterStatus[i] == ChapterStatus.failed) {
        item.chapterStatus[i] = ChapterStatus.pending;
      }
    }
    unawaited(_writeStatus(key, item));
    item.status = 'downloading';
    _persist(item);
    _enqueue(key);
  }

  /// 清空书架：停队 + 删全部记录，只删每本书自己的文件夹——
  /// 自选下载目录里用户放的其它文件一律不动（旧版递归删整个根）
  Future<void> clearAll() async {
    final keys = items.keys.toList();
    for (final key in keys) {
      _cancelTask(key);
      _bumpGeneration(key);
      _deletedKeys.add(key);
    }
    _queue.clear();
    items.clear();
    await GStorage.novelShelf.clear();
    // 清空语义闭环（G2d）：作废 L1 备份，防「清空后下次启动书架复活」
    BoxBackups.novelShelf.discard();
    _speedStamps.clear();
    _episodes.clear();
    _lineFlags.clear();
    for (final key in keys) {
      try {
        final dir =
            Directory(path.join(downloadRootPath, dirNameForKey(key)));
        if (dir.existsSync()) await dir.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// 删除任务 + 正文文件：在途下载取消代次，await 回来丢弃结果，
  /// 不写文件不落盘（防复活）；队列等它真正退出才放行下一本
  Future<void> remove(String key) async {
    _cancelTask(key);
    _bumpGeneration(key);
    _deletedKeys.add(key);
    items.remove(key);
    _episodes.remove(key);
    _lineFlags.remove(key);
    _speedStamps.remove(key);
    await GStorage.novelShelf.delete(key);
    try {
      final dir =
          Directory(path.join(downloadRootPath, dirNameForKey(key)));
      if (dir.existsSync()) await dir.delete(recursive: true);
    } catch (_) {}
  }

  /// 备份恢复前暂停全部下载并等在途章退出：恢复写书架
  /// 时下载收尾 _persist 会把旧条目冲回来（审计中等项：
  /// 下载中恢复被冲）。恢复后保持暂停，用户手动继续。
  Future<void> pauseAllForRestore() async {
    for (final key in items.keys.toList()) {
      _cancelTask(key);
      _bumpGeneration(key);
      final item = items[key];
      if (item != null && item.status == 'downloading') {
        item.status = 'paused';
        _persist(item);
      }
    }
    _queue.clear();
    final running = _runningDone;
    if (running != null) {
      try {
        await running;
      } catch (_) {}
    }
  }

  /// 只删书架记录不删正文文件夹（备份覆盖恢复用，弹窗
  /// 承诺正文文件不删）：取消任务+代次+墓碑防迟到写回
  Future<void> removeShelfRecordOnly(String key) async {
    _cancelTask(key);
    _bumpGeneration(key);
    _deletedKeys.add(key);
    items.remove(key);
    _episodes.remove(key);
    _lineFlags.remove(key);
    _speedStamps.remove(key);
    await GStorage.novelShelf.delete(key);
  }

  /// 批量删除（书架长按多选，xu 2026-12-16）
  Future<int> removeMany(Iterable<String> keys) async {
    var n = 0;
    for (final key in keys.toList()) {
      if (!items.containsKey(key)) continue;
      await remove(key);
      n++;
    }
    return n;
  }

  /// 书架条目站点解析：**运行时站点优先**。存量条目的 site 只存了
  /// SiteTuple 三字段（key/api/ext），`T4Site.fromJson` 对缺失 sourceType
  /// 回落 't4'——py/qjs/drpy3/cms 源会降级走 HTTP 通道，playRaw 打到
  /// 源站的 T4 端点必挂（py 书源下载「非小说内容」全灭实锤，2026-10-10
  /// 七猫）。运行时站点 sourceType 完整；源已删时按存量数据兜底重建
  /// （新条目经 SiteTuple.sourceType 已自带正确类型）。
  T4Site _resolveSite(Map raw) {
    final live = SiteController.to.byKey(raw['key']?.toString());
    if (live != null) return live;
    return T4Site.fromJson(Map<String, dynamic>.from(raw));
  }

  /// 追更检查（书架长按「检查更新」）：重新 detail 对比章节数，新增章以
  /// 待下状态追加并自动入队。返回新增章数（源拉取失败返回 -1）。
  Future<int> checkUpdates(String key) async {
    final item = items[key];
    if (item == null) return -1;
    try {
      final site = _resolveSite(item.site);
      final vod = await T4Client(site).detail(item.vodId);
      final line = vod?.lines.isEmpty == false
          ? vod!.lines[item.lineIndex.clamp(0, vod.lines.length - 1)]
          : null;
      if (line == null || line.episodes.isEmpty) return -1;
      final names = loadChapterNames(key);
      final oldCount = names.isEmpty ? item.chapterTotal : names.length;
      final episodes = line.episodes;
      if (episodes.length <= oldCount) return 0;
      // 追加新章：状态待下，名字并入 meta
      final newNames = [for (final e in episodes) e.name];
      final newStatus = [
        ...loadChapterStatuses(key).take(oldCount),
        for (var i = oldCount; i < episodes.length; i++)
          ChapterStatus.pending,
      ];
      while (newStatus.length < episodes.length) {
        newStatus.add(ChapterStatus.pending);
      }
      item
        ..chapterTotal = episodes.length
        ..chapterStatus = newStatus;
      _episodes[key] = episodes;
      _lineFlags[key] = line.name;
      await writeChapterMeta(key, newNames, newStatus);
      item.status = 'downloading';
      _persist(item);
      _enqueue(key);
      return episodes.length - oldCount;
    } catch (e) {
      debugPrint('[DSDEBUG] shelf checkUpdates ${item.vodName}: $e');
      return -1;
    }
  }

  /// 外部服务（书源）写入/更新书架条目。[revive]=true 仅用于
  /// 明确重新加入书架/备份恢复（清墓碑）；封面/改名等迟到更新
  /// 默认不复活已删的书
  void upsertShelfItem(NovelShelfItem item, {bool revive = false}) {
    if (revive) _deletedKeys.remove(item.key);
    _persist(item);
  }

  /// 章节正文已缓存落盘：逐章状态置 done 并同步 meta
  void markChapterCached(String key, int index) {
    final item = items[key];
    if (item == null) return;
    if (index >= item.chapterStatus.length) {
      item.chapterStatus = [
        ...item.chapterStatus,
        for (var i = item.chapterStatus.length; i <= index; i++)
          ChapterStatus.pending,
      ];
    }
    item.chapterStatus[index] = ChapterStatus.done;
    _persist(item);
    unawaited(writeChapterMeta(
      key,
      loadChapterNames(key),
      item.chapterStatus,
    ));
  }

  /// 更新阅读进度记忆（书架副标/续读）
  void updateReadProgress(String key, int chapter, double ratio) {
    final item = items[key];
    if (item == null) return;
    item
      ..lastReadChapter = chapter
      ..lastReadRatio = ratio
      ..lastReadAt = DateTime.now().millisecondsSinceEpoch;
    _persist(item);
  }

  // ===== 统一书柜 / 本地导入 / 导出（docs/reader/BOOKSHELF-DESIGN.md §3.1-§3.3）=====

  /// 收藏联动：收藏小说/漫画时在书架生成在线条目（仅元数据）。
  /// [sourceKind] 为源类型判定结果（'novel'/'comic'）。
  /// 已有条目（下载过/本地导入）只置收藏标记不重建。
  void addOnlineEntry({
    required SiteTuple tuple,
    required String vodId,
    required String vodName,
    required String vodPic,
    required String author,
    required String sourceKind,
  }) {
    final key = shelfKey(tuple.key, vodId);
    _deletedKeys.remove(key);
    final existing = items[key];
    if (existing != null) {
      existing.favMark = true;
      _persist(existing);
      return;
    }
    _persist(NovelShelfItem(
      key: key,
      site: tuple.toMap(),
      vodId: vodId,
      vodName: vodName,
      vodPic: vodPic,
      author: author,
      kind: ShelfKind.online,
      sourceKind: sourceKind,
      favMark: true,
      chapterTotal: 0,
      lineIndex: 0,
      status: 'paused',
      shelfTime: DateTime.now().millisecondsSinceEpoch,
    ));
  }

  /// 收藏联动：取消收藏时移除在线条目——已有内容（下载过/本地导入）的
  /// 仅摘收藏标记保留条目，纯在线条目删除。
  Future<void> removeOnlineEntry({
    required SiteTuple tuple,
    required String vodId,
  }) async {
    final item = items[shelfKey(tuple.key, vodId)];
    if (item == null || !item.favMark) return;
    if (item.kind == ShelfKind.online && item.doneCount == 0) {
      await remove(item.key);
      return;
    }
    item.favMark = false;
    _persist(item);
  }

  /// 本地 TXT 导入：按章切文件落盘（与下载书同一目录约定），条目入库。
  /// [chapters] 为断章结果；阅读/进度/删除零改动复用离线管线。
  /// [localPath] 文件夹导入时传源文件物理路径（去重身份，见
  /// [NovelShelfItem.localPath]）；去重判定在调用方（扫前比对存量
  /// localPath 集合），此处只负责落盘记录。
  Future<NovelShelfItem> importLocalBook({
    required String title,
    required List<({String title, String content})> chapters,
    String localPath = '',
    String author = '',
    String format = 'txt',
    List<int>? coverBytes,
    String coverExt = 'jpg',
    List<String> htmlChapters = const [],
    List<BookTocEntry> toc = const [],
    Map<String, List<int>> assets = const {},
  }) async {
    // key 唯一性：文件夹批量导入小书连发，同毫秒 + 同章数会撞 key
    // 互相覆盖——微秒时间戳 + 源路径哈希后缀双保险
    final suffix = localPath.isEmpty
        ? ''
        : '_${sha1.convert(utf8.encode(localPath)).toString().substring(0, 8)}';
    final key =
        'local_${DateTime.now().microsecondsSinceEpoch}_${chapters.length}$suffix';
    _deletedKeys.remove(key);
    final item = NovelShelfItem(
      key: key,
      site: const {},
      vodId: key,
      vodName: title,
      vodPic: '',
      author: author,
      localPath: localPath,
      format: format,
      kind: ShelfKind.local,
      chapterTotal: chapters.length,
      lineIndex: 0,
      status: 'done',
      shelfTime: DateTime.now().millisecondsSinceEpoch,
    );
    // ignore: cascade_invocations
    item.chapterStatus = [
      for (var i = 0; i < chapters.length; i++) ChapterStatus.done,
    ];
    bookDir(key);
    for (var i = 0; i < chapters.length; i++) {
      await chapterFile(key, i).writeAsString(chapters[i].content, flush: true);
    }
    await writeChapterMeta(
      key,
      [for (final c in chapters) c.title],
      item.chapterStatus,
    );
    if (htmlChapters.isNotEmpty) {
      await writeOriginal(key,
          htmlChapters: htmlChapters, toc: toc, assets: assets);
    }
    if (coverBytes != null && coverBytes.isNotEmpty) {
      // 封面落 bookDir，vodPic 走 file:// 管线（T4Image 网关代理本地图）
      final coverFile =
          File(path.join(bookDir(key).path, 'cover.$coverExt'));
      await coverFile.writeAsBytes(coverBytes, flush: true);
      item.vodPic = 'file://${coverFile.path}';
    }
    _persist(item);
    return item;
  }

  /// PDF 本地导入：原文件拷进 bookDir/book.pdf（单文件导入的 cache
  /// 路径不稳定、文件夹源文件可能被移走，拷一份保证能读；删除书时
  /// 随 bookDir 一并清掉）。总页数打开时由阅读页回填。
  Future<NovelShelfItem> importPdfBook({
    required String title,
    required String sourcePath,
    String localPath = '',
  }) async {
    final suffix = localPath.isEmpty
        ? ''
        : '_${sha1.convert(utf8.encode(localPath)).toString().substring(0, 8)}';
    final key =
        'local_${DateTime.now().microsecondsSinceEpoch}_pdf$suffix';
    _deletedKeys.remove(key);
    final item = NovelShelfItem(
      key: key,
      site: const {},
      vodId: key,
      vodName: title,
      vodPic: '',
      author: '',
      localPath: localPath,
      format: 'pdf',
      kind: ShelfKind.local,
      chapterTotal: 0,
      lineIndex: 0,
      status: 'done',
      shelfTime: DateTime.now().millisecondsSinceEpoch,
    );
    await File(sourcePath)
        .copy(path.join(bookDir(key).path, 'book.pdf'));
    _persist(item);
    return item;
  }

  /// PDF 条目文件路径（bookDir/book.pdf）
  static String pdfFilePath(String key) =>
      path.join(bookDirPath(key), 'book.pdf');

  // ===== 原版排版（epub/mobi，0.0.22）=====
  // bookDir/original/<章序>.html + original/<资源相对路径> +
  // original/toc.json；纯文本章文件照旧（听书/导出/搜索用）

  static Directory originalDir(String key) =>
      Directory(path.join(bookDirPath(key), 'original'));

  static File originalChapterFile(String key, int index) =>
      File(path.join(originalDir(key).path, '$index.html'));

  /// 该书是否有原版排版数据（旧导入的书没有，见 ensureOriginal）
  static bool hasOriginal(String key) =>
      originalChapterFile(key, 0).existsSync();

  static Future<void> writeOriginal(
    String key, {
    required List<String> htmlChapters,
    required List<BookTocEntry> toc,
    required Map<String, List<int>> assets,
  }) async {
    await waitRootMove();
    final dir = originalDir(key);
    if (!dir.existsSync()) dir.createSync(recursive: true);
    for (var i = 0; i < htmlChapters.length; i++) {
      await originalChapterFile(key, i)
          .writeAsString(htmlChapters[i], flush: true);
    }
    for (final entry in assets.entries) {
      // 资源路径来自书包内，防 ../ 穿越出 original/
      final rel = path.normalize(entry.key);
      if (rel.startsWith('..') || path.isAbsolute(rel)) continue;
      final file = File(path.join(dir.path, rel));
      if (!file.parent.existsSync()) {
        file.parent.createSync(recursive: true);
      }
      await file.writeAsBytes(entry.value, flush: true);
    }
    await File(path.join(dir.path, 'toc.json')).writeAsString(
      jsonEncode([
        for (final e in toc)
          {
            'title': e.title,
            'chapterIndex': e.chapterIndex,
            'level': e.level,
            'anchor': e.anchor,
          },
      ]),
      flush: true,
    );
  }

  static List<BookTocEntry> loadToc(String key) {
    try {
      final file = File(path.join(originalDir(key).path, 'toc.json'));
      if (!file.existsSync()) return const [];
      final raw = JsonUtils.parseList(file.readAsStringSync()) ?? const [];
      return [
        for (final e in raw)
          if (e is Map)
            (
              title: e['title']?.toString() ?? '',
              chapterIndex: (e['chapterIndex'] as num?)?.toInt() ?? 0,
              level: (e['level'] as num?)?.toInt() ?? 0,
              anchor: e['anchor']?.toString() ?? '',
            ),
      ];
    } catch (_) {
      return const [];
    }
  }

  /// 旧导入的 epub/mobi 补原版数据：源文件还在（文件夹导入记了
  /// localPath）就重解析只写 original/，不动车架条目与进度。
  /// 返回是否有原版可读。单文件导入没记路径的旧书需重新导入。
  Future<bool> ensureOriginal(NovelShelfItem item) async {
    if (hasOriginal(item.key)) {
      await ensureLocalCover(item);
      return true;
    }
    if (item.format != 'epub' &&
        item.format != 'mobi' &&
        item.format != 'azw3') {
      return false;
    }
    if (item.localPath.isEmpty || !File(item.localPath).existsSync()) {
      return false;
    }
    try {
      final bytes = await File(item.localPath).readAsBytes();
      final parsed = item.format == 'epub'
          ? EpubImport.parse(bytes, fallbackTitle: item.vodName)
          : MobiImport.parse(bytes,
              fallbackTitle: item.vodName, isAzw3: item.format == 'azw3');
      if (parsed.htmlChapters.length != item.chapterTotal) {
        // 章数对不上（解析口径变过）不写，免目录/进度错位
        return false;
      }
      await writeOriginal(item.key,
          htmlChapters: parsed.htmlChapters,
          toc: parsed.toc,
          assets: parsed.assets);
      if (item.vodPic.isEmpty &&
          parsed.coverBytes != null &&
          parsed.coverBytes!.isNotEmpty) {
        await _saveLocalCover(item, parsed.coverBytes!, parsed.coverExt);
      }
      return true;
    } catch (e) {
      debugPrint('[original] ensure failed: $e');
      return false;
    }
  }


  Future<void> _saveLocalCover(
      NovelShelfItem item, List<int> bytes, String ext) async {
    if (!identical(items[item.key], item)) return; // 已删/已换代不复活
    if (bytes.length > 8 * 1024 * 1024) return;
    final file = File(path.join(bookDir(item.key).path, 'cover.$ext'));
    await file.writeAsBytes(bytes, flush: true);
    if (!identical(items[item.key], item)) {
      // 写盘期间被删/换代：不把封面留给同 key 的新书
      try {
        if (!items.containsKey(item.key)) await file.delete();
      } catch (_) {}
      return;
    }
    item.vodPic = 'file://${file.path}';
    _persist(item);
  }

  /// 本地封面文件拷贝落盘：只读文件头验真是图片，
  /// 不全量 readAsBytes（大文件卡，审计项）。
  Future<bool> _copyLocalCover(NovelShelfItem item, File source) async {
    if (!identical(items[item.key], item)) return false;
    final size = source.lengthSync();
    if (size < 100 || size > 8 * 1024 * 1024) return false;
    final raf = await source.open();
    try {
      final head = await raf.read(16);
      final ext = _localImageExt(head);
      if (ext == null) return false;
      final file = File(path.join(bookDir(item.key).path, 'cover.$ext'));
      await source.copy(file.path);
      if (!identical(items[item.key], item)) {
        try {
          if (!items.containsKey(item.key)) await file.delete();
        } catch (_) {}
        return false;
      }
      item.vodPic = 'file://${file.path}';
      _persist(item);
      return true;
    } finally {
      await raf.close();
    }
  }

  static String? _localImageExt(List<int> b) {
    if (b.length > 3 && b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF) {
      return 'jpg';
    }
    if (b.length > 4 &&
        b[0] == 0x89 &&
        b[1] == 0x50 &&
        b[2] == 0x4E &&
        b[3] == 0x47) {
      return 'png';
    }
    if (b.length > 12 &&
        String.fromCharCodes(b.sublist(0, 4)) == 'RIFF' &&
        String.fromCharCodes(b.sublist(8, 12)) == 'WEBP') {
      return 'webp';
    }
    if (b.length > 4 && String.fromCharCodes(b.sublist(0, 4)) == 'GIF8') {
      return 'gif';
    }
    if (b.length > 2 && b[0] == 0x42 && b[1] == 0x4D) return 'bmp';
    return null;
  }

  /// 旧本地书自动补封面（不重导入，xu 2026-12-16）：书文件夹里
  /// 已有 cover.* / original 资源里的封面图 → 源文件还在就只
  /// 提取封面（epub/mobi）→ 源文件同名图片（txt/epub 旁边的
  /// 同名 jpg/png）。pdf 首页渲染在 BookCoverService（pdfx）。
  /// 成功回填 vodPic 返回 true；本地没有返回 false 走联网补。
  Future<bool> ensureLocalCover(NovelShelfItem item) async {
    if (item.vodPic.isNotEmpty) return true;
    if (item.kind != ShelfKind.local) return false;
    final gen = generationOf(item.key);
    bool stale() =>
        gen != generationOf(item.key) ||
        !identical(items[item.key], item);
    if (stale()) return false;
    try {
      final dir = bookDir(item.key, create: false);
      // 1) bookDir 已有封面文件（导入时落过但条目没记上）
      for (final ext in ['jpg', 'png', 'webp', 'gif', 'bmp']) {
        for (final name in ['cover.$ext', 'cover_net.$ext']) {
          final f = File(path.join(dir.path, name));
          if (f.existsSync() && f.lengthSync() > 100) {
            item.vodPic = 'file://${f.path}';
            _persist(item);
            return true;
          }
        }
      }
      // 2) original 资源：只认文件名含 cover/封面 的明确封面图，
      //    不再拿最大图冒充封面（审计项：插图被贴成封面）；
      //    超 8MB 不读（大文件卡），验头后文件拷贝不全量进内存
      final orig = originalDir(item.key);
      if (orig.existsSync()) {
        File? named;
        await for (final e in orig.list(recursive: true, followLinks: false)) {
          if (e is! File) continue;
          final lower = e.path.toLowerCase();
          if (!['.jpg', '.jpeg', '.png', '.webp', '.gif', '.bmp']
              .any(lower.endsWith)) {
            continue;
          }
          if (!lower.contains('cover') && !lower.contains('封面')) {
            continue;
          }
          final size = e.lengthSync();
          if (size < 100 || size > 8 * 1024 * 1024) continue;
          named ??= e;
          break;
        }
        if (stale()) return false;
        if (named != null && await _copyLocalCover(item, named)) {
          return true;
        }
      }
      if (stale()) return false;
      // 3) 源文件还在：只提取封面 / 同名图片
      if (item.localPath.isNotEmpty && File(item.localPath).existsSync()) {
        final fmt = item.format.isEmpty
            ? path
                .extension(item.localPath)
                .toLowerCase()
                .replaceFirst('.', '')
            : item.format;
        if (fmt == 'epub' || fmt == 'mobi' || fmt == 'azw3') {
          final bytes = await File(item.localPath).readAsBytes();
          final cover = fmt == 'epub'
              ? EpubImport.extractCover(bytes)
              : MobiImport.extractCover(bytes);
          if (cover != null) {
            await _saveLocalCover(item, cover.bytes, cover.ext);
            return true;
          }
        }
        final base = path.withoutExtension(item.localPath);
        for (final ext in ['jpg', 'jpeg', 'png', 'webp', 'gif', 'bmp']) {
          final f = File('$base.$ext');
          if (!f.existsSync()) continue;
          final size = f.lengthSync();
          if (size < 100 || size > 8 * 1024 * 1024) continue;
          if (await _copyLocalCover(item, f)) return true;
        }
      }
    } catch (e) {
      debugPrint('[cover] ensureLocalCover failed: $e');
    }
    return false;
  }

  // ===== 每本书阅读偏好（字体）与书签：bookDir 下小 JSON =====

  static File _readerPrefsFile(String key) =>
      File(path.join(bookDirPath(key), 'reader_prefs.json'));

  static String bookFontFamily(String key) {
    try {
      final file = _readerPrefsFile(key);
      if (!file.existsSync()) return '';
      final m = JsonUtils.parseMap(file.readAsStringSync());
      return m?['fontFamily']?.toString() ?? '';
    } catch (_) {
      return '';
    }
  }

  static Future<void> setBookFontFamily(String key, String family) async {
    await waitRootMove();
    bookDir(key);
    await _readerPrefsFile(key).writeAsString(
      jsonEncode({'fontFamily': family}),
      flush: true,
    );
  }

  static File _bookmarksFile(String key) =>
      File(path.join(bookDirPath(key), 'bookmarks.json'));

  /// 书签：[{chapter, ratio, label, time}]
  /// 文件损坏时回落 .bak；保存走临时文件+rename 原子替换，
  /// 损坏的原文件先留 .corrupt 副本，绝不一写清空全部书签
  static List<Map<String, dynamic>> loadBookmarks(String key) {
    for (final file in [
      _bookmarksFile(key),
      File('${_bookmarksFile(key).path}.bak'),
    ]) {
      try {
        if (!file.existsSync()) continue;
        final raw = file.readAsStringSync();
        if (raw.trim().isEmpty) continue;
        final list = JsonUtils.parseList(raw);
        if (list == null) continue; // 损坏：试备份
        return [
          for (final e in list)
            if (e is Map) e.cast<String, dynamic>(),
        ];
      } catch (_) {}
    }
    return const [];
  }

  /// 书签写串行链（按书）：load-改-save 并发（连点加书签、
  /// 加/删同时）旧版互相覆盖丢书签，tmp 文件也同名相撞
  static final Map<String, Future<void>> _bookmarkChains = {};
  static int _tmpSeq = 0;

  static Future<T> _serializeBookmarks<T>(
      String key, Future<T> Function() action) {
    final prev = _bookmarkChains[key] ?? Future<void>.value();
    final run = prev.then((_) => action());
    _bookmarkChains[key] = run.then((_) {}, onError: (_) {});
    return run;
  }

  static Future<void> _saveBookmarksUnlocked(
      String key, List<Map<String, dynamic>> marks) async {
    await waitRootMove();
    bookDir(key);
    final file = _bookmarksFile(key);
    await writeJsonListAtomic(file, jsonEncode(marks));
  }

  static Future<void> saveBookmarks(
          String key, List<Map<String, dynamic>> marks) =>
      _serializeBookmarks(key, () => _saveBookmarksUnlocked(key, marks));

  /// 加书签（串行 + 去重）：同章近同位置已有书签返回 false，
  /// 连点不堆一串重复书签
  static Future<bool> addBookmark(
      String key, Map<String, dynamic> mark) {
    return _serializeBookmarks(key, () async {
      final marks = loadBookmarks(key).toList();
      final chapter = (mark['chapter'] as num?)?.toInt();
      final ratio = (mark['ratio'] as num?)?.toDouble() ?? 0;
      final dup = marks.any((m) =>
          (m['chapter'] as num?)?.toInt() == chapter &&
          (((m['ratio'] as num?)?.toDouble() ?? 0) - ratio).abs() <
              0.005);
      if (dup) return false;
      marks.add(mark);
      await _saveBookmarksUnlocked(key, marks);
      return true;
    });
  }

  /// 删书签（串行）：按 chapter/time/ratio 三元组定位
  static Future<void> removeBookmark(
      String key, Map<String, dynamic> mark) {
    return _serializeBookmarks(key, () async {
      final marks = loadBookmarks(key).toList()
        ..removeWhere((m) =>
            m['chapter'] == mark['chapter'] &&
            m['time'] == mark['time'] &&
            m['ratio'] == mark['ratio']);
      await _saveBookmarksUnlocked(key, marks);
    });
  }

  /// JSON 列表文件原子写（书签/划线共用）：旧文件可解析时先
  /// 备份 .bak，损坏时留 .corrupt 副本供找回，再 tmp+rename
  static Future<void> writeJsonListAtomic(
      File file, String content) async {
    try {
      if (file.existsSync()) {
        final raw = file.readAsStringSync();
        if (raw.trim().isNotEmpty) {
          if (JsonUtils.parseList(raw) != null) {
            await file.copy('${file.path}.bak');
          } else {
            await file.copy(
                '${file.path}.corrupt.${DateTime.now().millisecondsSinceEpoch}');
          }
        }
      }
    } catch (_) {}
    // tmp 唯一名：并发写同一文件不互相踩（书签/划线共用）
    final tmp = File('${file.path}.tmp.'
        '${DateTime.now().microsecondsSinceEpoch}_${_tmpSeq++}');
    await tmp.writeAsString(content, flush: true);
    await tmp.rename(file.path);
  }

  /// PDF 阅读进度回填：总页数 + 当前页（书架副标/续读共用字段）
  void updatePdfProgress(String key, int page, int totalPages) {
    final item = items[key];
    if (item == null) return;
    item
      ..chapterTotal = totalPages
      ..lastReadChapter = page;
    _persist(item);
  }

  /// 导出 TXT 内容拼接（DrPlayer 同款格式：书名头 + 章节名/正文/--- 分隔）。
  /// 仅含已下章节（partial 书导出已下部分并在文件头标注）；无可导章节抛异常。
  Future<String> buildTxtContent(String key) async {
    final item = items[key];
    final names = loadChapterNames(key);
    if (item == null || names.isEmpty) {
      throw '没有可导出的章节';
    }
    final buf = StringBuffer('${item.vodName}\n\n');
    if (item.status == 'partial') {
      buf.writeln('（未完成：已含 ${item.doneCount}/${item.chapterTotal} 章）');
    }
    buf.writeln();
    var count = 0;
    for (var i = 0; i < names.length; i++) {
      if (item.chapterStatus.isNotEmpty &&
          item.chapterStatus[i] != ChapterStatus.done) {
        continue;
      }
      final content = await readChapter(key, i);
      if (content == null) continue;
      buf
        ..writeln(names[i])
        ..writeln()
        ..writeln(content)
        ..writeln()
        ..writeln('---')
        ..writeln();
      count++;
    }
    if (count == 0) throw '没有已下载章节';
    return buf.toString();
  }

  /// 正文目录磁盘占用（字节；存储统计弹层用）
  static Future<int> shelfDiskUsage() async {
    var total = 0;
    // 只算书架每本书的文件夹，自选目录里用户的其它文件不算书籍占用
    for (final key in to.items.keys) {
      final dir =
          Directory(path.join(downloadRootPath, dirNameForKey(key)));
      if (!dir.existsSync()) continue;
      try {
        await for (final entity
            in dir.list(recursive: true, followLinks: false)) {
          if (entity is File) total += entity.lengthSync();
        }
      } catch (_) {}
    }
    return total;
  }

  /// 速度文案（下载管理页任务卡用）：null = 样本不足不显示
  String? speedLabel(String key) {
    final perMin = chaptersPerMin(_speedStamps[key] ?? const []);
    if (perMin == null) return null;
    return '${perMin.toStringAsFixed(1)} 章/分钟';
  }

  /// 剩余时间估算文案（速度样本足够时）
  String? etaLabel(String key) {
    final item = items[key];
    final perMin = chaptersPerMin(_speedStamps[key] ?? const []);
    if (item == null || perMin == null || perMin <= 0) return null;
    final minutes = item.pendingCount / perMin;
    if (minutes < 1) return '剩余不足 1 分钟';
    if (minutes > 120) return '剩余约 ${(minutes / 60).toStringAsFixed(1)} 小时';
    return '剩余约 ${minutes.toStringAsFixed(0)} 分钟';
  }

  void _enqueue(String key) {
    if (_runningKey == key || _queue.contains(key)) return;
    _queue.add(key);
    _pump();
  }

  void _pump() {
    if (_runningKey != null || _queue.isEmpty || _stopped) return;
    _runningKey = _queue.removeAt(0);
    _runningDone = _runTask(_runningKey!, _genOf(_runningKey!));
    unawaited(_runningDone);
  }

  /// app 重启后恢复中断任务：重新 detail 拉章节表（§5.2 断点续传）
  Future<void> _resumeInterrupted() async {
    for (final item in items.values) {
      if (item.status != 'downloading') continue;
      if (_episodes.containsKey(item.key)) continue;
      try {
        final site = _resolveSite(item.site);
        final vod = await T4Client(site).detail(item.vodId);
        final line = vod?.lines.isEmpty == false
            ? vod!.lines[item.lineIndex.clamp(0, vod.lines.length - 1)]
            : null;
        if (line == null || line.episodes.isEmpty) throw '章节表为空';
        if (_deletedKeys.contains(item.key) ||
            !items.containsKey(item.key)) {
          continue; // 恢复期间被删，不再入队复活
        }
        _episodes[item.key] = line.episodes;
        _lineFlags[item.key] = line.name;
        _enqueue(item.key);
      } catch (e) {
        debugPrint('[DSDEBUG] shelf resume failed ${item.vodName}: $e');
        item.status = 'paused';
        _persist(item);
      }
    }
  }

  Future<void> _writeStatus(String key, NovelShelfItem item) async {
    if (_deletedKeys.contains(key)) return;
    final names = loadChapterNames(key);
    if (names.isNotEmpty) {
      await writeChapterMeta(key, names, item.chapterStatus);
    }
  }

  Future<void> _runTask(String key, int gen) async {
    final item = items[key];
    if (item == null || gen != _genOf(key)) {
      if (_runningKey == key) _runningKey = null;
      _pump();
      return;
    }
    final episodes = _episodes[key];
    var retries = 0;
    // 逐章推进：失败章标记后**跳过继续**（不 break），收尾统一派生任务状态
    while (gen == _genOf(key) &&
        items[key]?.status == 'downloading' &&
        _runningKey == key) {
      final idx = _nextPending(item);
      if (idx == null || episodes == null || idx >= episodes.length) {
        item.status = deriveTaskStatus(item.chapterStatus);
        _persist(item);
        break;
      }
      // 断点续传：已有文件直接标记完成
      if (hasChapter(key, idx)) {
        _markChapter(item, idx, ChapterStatus.done);
        retries = 0;
        continue;
      }
      try {
        final site = _resolveSite(item.site);
        final client = T4Client(site);
        // 批量下载链：本地引擎源跟「本地源限速」档位，但无限制档折 120s
        //（整队后台任务必须有结束点——单章卡死会拖住全部后续章节）；
        // HTTP 源维持 30s
        final result = await LocalSourceLimits.runForSite(
          site,
          PlayResolver(client).resolve(
            playUrl: episodes[idx].url,
            // 线路 flag（playFrom 段）：与阅读链同参——多线路源
            // playerContent 按 flag 分线路，空 flag 拿错/拿空
            flag: _lineFlags[key] ?? '',
          ),
          'play',
          httpFallback: const Duration(seconds: 30),
          unlimitedCap: const Duration(seconds: 120),
        );
        // 在途期间被删/清空/改目录取消：结果丢弃，不写文件
        if (gen != _genOf(key) || _deletedKeys.contains(key)) break;
        if (result.type != PlayType.novel) {
          throw '第 ${idx + 1} 章非小说内容';
        }
        final content = PlayResolver.parseNovelPayload(result.url);
        bookDir(key);
        await chapterFile(key, idx)
            .writeAsString(content.content, flush: true);
        _markChapter(item, idx, ChapterStatus.done);
        _speedStamps.putIfAbsent(key, () => []).add(DateTime.now());
        final stamps = _speedStamps[key]!;
        if (stamps.length > 12) stamps.removeRange(0, stamps.length - 12);
        retries = 0;
      } on TimeoutException {
        retries++;
      } catch (e) {
        debugPrint('[DSDEBUG] shelf download ch$idx failed: $e');
        retries++;
      }
      if (gen != _genOf(key) || _deletedKeys.contains(key)) break;
      if (retries >= 2) {
        // 重试耗尽：标记失败章并跳过继续（队列不被坏章卡死）
        _markChapter(item, idx, ChapterStatus.failed);
        unawaited(_writeStatus(key, item));
        retries = 0;
      }
    }
    if (_runningKey == key) _runningKey = null;
    _pump();
  }

  /// 下一个待处理章节序号（状态待下；文件已存在的情况交给主循环补标记）
  int? _nextPending(NovelShelfItem item) {
    for (var i = 0; i < item.chapterStatus.length; i++) {
      if (item.chapterStatus[i] == ChapterStatus.pending) {
        return i;
      }
    }
    return null;
  }

  void _markChapter(NovelShelfItem item, int index, int status) {
    item.chapterStatus[index] = status;
    item.downloadedUpTo = item.doneCount;
    _persist(item);
  }

  @override
  void onClose() {
    _stopped = true;
    super.onClose();
  }
}
