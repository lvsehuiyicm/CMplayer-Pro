import 'dart:io';

import 'package:ds_player/utils/path_utils.dart' show appSupportDirPath;
import 'package:ds_player/utils/storage_key.dart';
import 'package:hive_ce/hive.dart';
import 'package:path/path.dart' as path;

abstract final class GStorage {
  static late Box<dynamic> setting;
  static late Box<dynamic> localCache;
  static late Box<dynamic> historyWord;
  static late Box<dynamic> video;
  // DsPlayer：站点配置 / 播放历史 / 收藏（值为 JSON Map，免自定义适配器）
  static late Box<dynamic> site;
  static late Box<dynamic> history;
  static late Box<dynamic> favorite;
  // Pro：小说书架 / 音乐收藏 / 本地音乐（原版 DsPlayer 盒名恢复）
  static late Box<dynamic> novelShelf;
  static late Box<dynamic> musicFav;
  static late Box<dynamic> musicLocal;

  /// hive 目录绝对路径（init 时赋值；崩溃兜底备份文件放其父目录——
  /// 与数据同区、同步可得，测试传 dir 即天然隔离）
  static String hiveDir = '';

  /// Web 源桥存储（docs/web/WEB-SOURCE-DESIGN.md §4.5）：
  /// key = `<siteKey>::<ns>::<k>`，值为字符串原样（页面侧 JSON 序列化自决）；
  /// 低频写，KV 语义对齐 fm.cache/ds.store
  static late Box<dynamic> webStore;

  /// 删除全部 box 文件（最终保底：仅当隔离自愈后仍无法 init 时使用）。
  /// G1（BACKUP-RESTORE-DESIGN §四）：删除前先把整个 hive/ 目录 rename 为
  /// `hive-rescue-<13位ts>`——init 失败可能只是瞬时故障误判，rename 而非
  /// 删除，数据保底可捞回；rescue 目录保留最近 1 份，下次 reset 时清理。
  static Future<void> reset() async {
    // init 在首个 await 前已把 hiveDir 赋值（即便 openBox 失败），reset
    // 与 init 用同一目录（含测试注入 dir 场景）；未 init 过时回落默认
    final hivePath =
        hiveDir.isEmpty ? path.join(appSupportDirPath, 'hive') : hiveDir;
    final base = path.dirname(hivePath);
    final dir = Directory(hivePath);
    if (!dir.existsSync()) return;
    // 治理旧 rescue：全删（本次 reset 随后 rename 进新的 1 份，恒保最近 1 份）
    try {
      for (final d in Directory(base)
          .listSync()
          .whereType<Directory>()
          .where((d) => path.basename(d.path).startsWith('hive-rescue-'))) {
        d.deleteSync(recursive: true);
      }
    } catch (_) {}
    try {
      dir.renameSync(
          path.join(base, 'hive-rescue-${DateTime.now().millisecondsSinceEpoch}'));
    } catch (_) {
      // rename 也失败（目录句柄被占——恰是 reset 被触发的场景）：退回删除
      await dir.delete(recursive: true);
    }
  }

  /// 单 box 损坏（进程被杀写坏等）→ 隔离坏文件换新库，不连坐其他 box。
  /// G1 三级降级：隔离 rename → 删除兜底（包 try，失败冒泡走 reset——
  /// reset 的 rescue rename 已先保数据）→ 二次 open 仍失败时把文件挪进
  /// `hive/<name>.rescue/` 子目录换路径三开（磁盘满/lock 被占等极端态，
  /// 换路径绕锁，原文件保名可捞）。
  static Future<Box<dynamic>> _openSafe(
    String name,
    String hivePath,
    Future<Box<dynamic>> Function() open,
  ) async {
    try {
      return await open();
    } catch (_) {
      final stamp = DateTime.now().millisecondsSinceEpoch;
      for (final suffix in const ['.hive', '.lock']) {
        final f = File(path.join(hivePath, '$name$suffix'));
        if (f.existsSync()) {
          try {
            // renameSync（勿改回 rename：那是异步方法，try/catch 接不住
            // 失败——异常溜进 zone 成为未处理错误，fallback 链静默跳过，
            // Windows 上隔离从未真正执行过，2026-10-10 实锤）
            f.renameSync(path.join(hivePath, '$name$suffix.corrupt-$stamp'));
          } catch (_) {
            // rename 失败两因：目录只读（原注释场景，delete 兜底），或
            // **Windows 下 hive 自己开箱失败后仍持有的句柄无
            // FILE_SHARE_DELETE**——POSIX 对打开文件可 rename（Android
            // 验证过的恢复路径），Windows 上 rename/delete 恒 errno 32，
            // 连 GStorage.reset 的整目录删除也被同一句柄挡死
            // （2026-10-10 重启后无外部进程仍复现实锤）。第三兜底 =
            // copy+truncate：经第二句柄写空原文件（hive 句柄共享读写，
            // truncate 恒可行），0 字节空箱合法，数据走备份链还原
            try {
              f.deleteSync();
            } catch (_) {
              _quarantineByTruncate(
                f,
                path.join(hivePath, '$name$suffix.corrupt-$stamp'),
              );
            }
          }
        }
      }
      _pruneCorruptFiles(name, hivePath);
      try {
        return await open();
      } catch (_) {
        // 二次开仍失败：换路径三开——原文件挪进 <name>.rescue/ 子目录
        //（每 box 只留最近一次现场），open() 在原位新建空 box
        final rescueDir = Directory(path.join(hivePath, '$name.rescue'))
          ..createSync(recursive: true);
        for (final old in rescueDir.listSync()) {
          try {
            old.deleteSync(recursive: true);
          } catch (_) {}
        }
        for (final suffix in const ['.hive', '.lock']) {
          final f = File(path.join(hivePath, '$name$suffix'));
          if (f.existsSync()) {
            final dst =
                path.join(rescueDir.path, '$name$suffix.rescue-$stamp');
            try {
              f.renameSync(dst);
            } catch (_) {
              // Windows 句柄语义同上：rename 不通时 copy+truncate 兜底
              _quarantineByTruncate(f, dst);
            }
          }
        }
        return open();
      }
    }
  }

  /// 句柄被占（Windows errno 32）时的隔离兜底：坏字节先拷去取证位，
  /// 原文件经**第二句柄**清空（hive 句柄共享读写，truncate 不受
  /// FILE_SHARE_DELETE 缺失影响）——留下 0 字节空箱供重开。
  /// 全程不冒泡（目录只读等硬故障静默跳过，交由上层降级链）
  static void _quarantineByTruncate(File f, String forensicDst) {
    try {
      File(forensicDst).writeAsBytesSync(f.readAsBytesSync(), flush: true);
    } catch (_) {
      // 取证拷贝失败不阻塞：truncate 本身才是恢复动作
    }
    try {
      final raf = f.openSync(mode: FileMode.write);
      try {
        raf.truncateSync(0);
      } finally {
        raf.closeSync();
      }
    } catch (_) {}
  }

  /// 隔离文件治理：history 这类高频写 box 损坏会反复发生（小米真机 20 天
  /// 累积 22 份实锤），每份都是整箱副本大小——只保留最近 3 份供诊断。
  /// 文件名时间戳定长 13 位，字典序 = 时间序。
  static void _pruneCorruptFiles(String name, String hivePath) {
    try {
      final files = Directory(hivePath)
          .listSync()
          .whereType<File>()
          .where((f) =>
              path.basename(f.path).startsWith('$name.hive.corrupt-'))
          .toList()
        ..sort((a, b) => path
            .basename(b.path)
            .compareTo(path.basename(a.path)));
      for (final f in files.skip(3)) {
        try {
          f.deleteSync();
        } catch (_) {}
      }
    } catch (_) {}
  }

  static Future<void> init({String? dir}) async {
    final hivePath = path.join(dir ?? appSupportDirPath, 'hive');
    hiveDir = hivePath;
    Hive.init(hivePath);

    final results = await Future.wait([
      // 阈值放宽（PERF B0-4）：setting 含 siteBackup 大快照，旧阈值 >4 下
      // 滑条逐 tick 直写会每 5 次触发整箱重写（一次拖动 1-10MB 写放大）；
      // >60 对齐 hive 默认后同 key 覆盖写只追加小帧，重写频率降一个量级
      _openSafe('setting', hivePath, () {
        return Hive.openBox(
          'setting',
          compactionStrategy: (entries, deletedEntries) =>
              deletedEntries > 60,
        );
      }),
      _openSafe('localCache', hivePath, () {
        return Hive.openBox(
          'localCache',
          compactionStrategy: (entries, deletedEntries) =>
              deletedEntries > 4,
        );
      }),
      _openSafe('historyWord', hivePath, () => Hive.openBox('historyWord')),
      _openSafe('video', hivePath, () => Hive.openBox('video')),
      _openSafe('site', hivePath, () => Hive.openBox('site')),
      // >60 同上（PERF B2-1 搭车）：播放中每 5s 进度 record 触发的周期性
      // 整箱重写从 ~55s 一次放宽到 ~5 分钟一次
      _openSafe('history', hivePath, () {
        return Hive.openBox(
          'history',
          compactionStrategy: (entries, deletedEntries) =>
              deletedEntries > 60,
        );
      }),
      _openSafe('favorite', hivePath, () => Hive.openBox('favorite')),
      _openSafe('webStore', hivePath, () => Hive.openBox('webStore')),
      _openSafe('novelShelf', hivePath, () => Hive.openBox('novelShelf')),
      _openSafe('musicFav', hivePath, () => Hive.openBox('musicFav')),
      _openSafe('musicLocal', hivePath, () => Hive.openBox('musicLocal')),
    ]);
    setting = results[0];
    localCache = results[1];
    historyWord = results[2];
    video = results[3];
    site = results[4];
    history = results[5];
    favorite = results[6];
    webStore = results[7];
    novelShelf = results[8];
    musicFav = results[9];
    musicLocal = results[10];
  }

  /// 搜索历史（最近在前，去重）
  static List<String> getSearchHistory() {
    final list = historyWord.get(LocalCacheKey.searchHistory);
    if (list is List) {
      return list.whereType<String>().toList();
    }
    return [];
  }

  static void addSearchHistory(String keyword) {
    if (keyword.trim().isEmpty) return;
    final list = getSearchHistory()
      ..remove(keyword)
      ..insert(0, keyword);
    if (list.length > 20) {
      list.removeRange(20, list.length);
    }
    historyWord.put(LocalCacheKey.searchHistory, list);
  }

  static void removeSearchHistory(String keyword) {
    final list = getSearchHistory()..remove(keyword);
    historyWord.put(LocalCacheKey.searchHistory, list);
  }

  static void clearSearchHistory() {
    historyWord.delete(LocalCacheKey.searchHistory);
  }

  /// 聚合搜索勾选按接口作用域分键存（审计修复）：旧版全局一份
  /// key 列表，切接口后同名源串选、另一接口的勾选被覆盖全丢。
  /// 值形 `{selected: [...], known: [...]}`：known = 上次亲手编辑时
  /// 面板里见过的全部可搜索源 key；不在 known 里的源是新增源，
  /// 默认勾选（旧版只存 selected，新增源永远漏搜）。selected 可为
  /// 空列表且必须原样保留——用户亲手全不选后搜索应提示未勾选，
  /// 旧版把空列表当未设置反转成全选搜全部（2.1.14 规则作废）。
  static const searchSelectionScopePrefix = 'searchSiteKeys:scope:';

  static String _searchSelectionKey(String scope) =>
      '$searchSelectionScopePrefix$scope';

  /// 读某作用域的勾选；null = 该作用域从未亲手编辑过（默认全选）。
  static ({List<String> selected, List<String> known})? getSearchSelection(
      String scope) {
    final raw = historyWord.get(_searchSelectionKey(scope));
    if (raw is! Map) return null;
    List<String> strs(Object? v) =>
        v is List ? v.whereType<String>().toList() : <String>[];
    return (selected: strs(raw['selected']), known: strs(raw['known']));
  }

  static void setSearchSelection(
      String scope, List<String> selected, List<String> known) {
    historyWord.put(_searchSelectionKey(scope), {
      'selected': selected,
      'known': known,
    });
  }

  /// 旧版全局勾选（迁移用）：null = 从未存过。空列表在旧版语义下
  /// 是「全不选被清掉」的残留，与未设置同义，迁移时不继承。
  static List<String>? getLegacySearchSiteKeys() {
    final list = historyWord.get(LocalCacheKey.searchSiteKeys);
    return list is List ? list.whereType<String>().toList() : null;
  }

  static void clearLegacySearchSiteKeys() {
    historyWord.delete(LocalCacheKey.searchSiteKeys);
  }

  /// 清掉全部作用域的搜索源勾选（恢复出厂用）。
  static void clearAllSearchSelections() {
    final doomed = [
      for (final k in historyWord.keys)
        if (k.toString().startsWith(searchSelectionScopePrefix)) k,
    ];
    historyWord.deleteAll(doomed);
    clearLegacySearchSiteKeys();
  }

  /// 源改名迁移：全部作用域的 selected/known 跟随新 key，
  /// 旧版全局列表一并迁移（还没被作用域迁移消费时）。
  static void migrateSearchSiteKey(String oldKey, String newKey) {
    List<String> swap(List<String> xs) =>
        [for (final k in xs) k == oldKey ? newKey : k];
    for (final k in historyWord.keys) {
      final ks = k.toString();
      if (!ks.startsWith(searchSelectionScopePrefix)) continue;
      final raw = historyWord.get(k);
      if (raw is! Map) continue;
      final selected =
          (raw['selected'] as List?)?.whereType<String>().toList() ??
              <String>[];
      final known =
          (raw['known'] as List?)?.whereType<String>().toList() ?? <String>[];
      if (selected.contains(oldKey) || known.contains(oldKey)) {
        historyWord.put(k, {
          'selected': swap(selected),
          'known': swap(known),
        });
      }
    }
    final legacy = getLegacySearchSiteKeys();
    if (legacy != null && legacy.contains(oldKey)) {
      historyWord.put(LocalCacheKey.searchSiteKeys, swap(legacy));
    }
  }

  /// 聚合搜索「只搜默认源」开关：新用户默认开启（未设置 = true），
  /// 显式关闭过（存了 false）才关闭
  static bool getSearchOnlyDefault() =>
      historyWord.get(LocalCacheKey.searchOnlyDefault) != false;

  static void setSearchOnlyDefault(bool value) {
    historyWord.put(LocalCacheKey.searchOnlyDefault, value);
  }

  static Future<List<void>> compact() => Future.wait([
    setting.compact(),
    localCache.compact(),
    historyWord.compact(),
    video.compact(),
    site.compact(),
    history.compact(),
    favorite.compact(),
    novelShelf.compact(),
    musicFav.compact(),
    musicLocal.compact(),
  ]);

  // G1（R10 高危死代码）：clear() / importAllSettings / importAllJsonSettings /
  // exportAllSettings 已删除——零调用点却提供「整库清除」入口，被误接 UI 即成
  // 数据事故；全量导出导入由 BackupService（services/backup）承担
}
