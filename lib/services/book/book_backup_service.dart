import 'dart:convert' show utf8;
import 'dart:io' show Directory, File;

import 'package:archive/archive.dart' show ArchiveFile, ZipDecoder;
import 'package:archive/archive_io.dart' show ZipFileEncoder;
import 'package:ds_player/services/book/legado_source_service.dart';
import 'package:ds_player/services/book/reader_extras_service.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:path/path.dart' as path;

/// 书籍备份与恢复（Pro 0.0.31，xu：书籍设置里边加备份与恢复）。
///
/// 备份包 = 带版本号的 zip，根目录一份 `book_backup.json`：
/// 书架条目（含进度/最近读=阅读记录）、每本书签/划线笔记/每书字体、
/// 章节名表、书源（legado 原样）、阅读设置（字号主题等）、书籍主题、
/// 书架排列、净化规则、搜书记录。
/// **不含书籍正文文件本身**（epub/txt 原文件、已下载章节）：包小、
/// 换机后在线书重新下载、本地书重新导入文件夹即可，进度书签都在。
abstract final class BookBackupService {
  static const int backupVersion = 1;
  static const String entryName = 'book_backup.json';

  /// 备份文件名（带日期，分享/存文件夹都认得出）
  static String backupFileName([DateTime? now]) {
    final d = now ?? DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return 'cmplayer-pro-books-${d.year}${two(d.month)}${two(d.day)}'
        '-${two(d.hour)}${two(d.minute)}${two(d.second)}.zip';
  }

  /// 组装备份数据（纯数据，可单测形状）
  static Future<Map<String, dynamic>> buildBackupData() async {
    await LegadoSourceService.to.ensureLoaded();
    final items = NovelDownloadService.to.items.values.toList();
    return {
      'app': 'cmplayer-pro',
      'kind': 'book-backup',
      'version': backupVersion,
      'exportedAt': DateTime.now().toIso8601String(),
      'note': '不含书籍正文文件；在线书恢复后重新下载，本地书重新导入',
      'shelf': [for (final item in items) item.toJson()],
      'books': {
        for (final item in items)
          item.key: {
            'bookmarks': NovelDownloadService.loadBookmarks(item.key),
            'annotations': [
              for (final a in ReaderExtras.loadAnnotations(item.key))
                a.toJson(),
            ],
            'fontFamily': NovelDownloadService.bookFontFamily(item.key),
            'chapterNames': NovelDownloadService.loadChapterNames(item.key),
          },
      },
      // 书源 raw 里带包信息（_cmPackId/Name/Enabled），
      // 恢复后包还在；另附包清单方便看清备份里有哪几包
      'bookSources': [
        for (final s in LegadoSourceService.to.sources)
          Map<String, dynamic>.of(s.raw),
      ],
      'bookSourcePacks': [
        for (final pack in LegadoSourceService.to.packs)
          {
            'id': pack.id,
            'name': pack.name,
            'enabled': pack.packEnabled,
            'count': pack.total,
          },
      ],
      'settings': {
        SettingBoxKey.readerNovelSettings:
            GStorage.setting.get(SettingBoxKey.readerNovelSettings),
        SettingBoxKey.readerComicSettings:
            GStorage.setting.get(SettingBoxKey.readerComicSettings),
        SettingBoxKey.bookTheme:
            GStorage.setting.get(SettingBoxKey.bookTheme),
        SettingBoxKey.shelfLayoutMode:
            GStorage.setting.get(SettingBoxKey.shelfLayoutMode),
        SettingBoxKey.bookImportFolder:
            GStorage.setting.get(SettingBoxKey.bookImportFolder),
        SettingBoxKey.readerFontFolder:
            GStorage.setting.get(SettingBoxKey.readerFontFolder),
        SettingBoxKey.bookSearchHistory:
            GStorage.setting.get(SettingBoxKey.bookSearchHistory),
        'readerReplaceRules': GStorage.setting.get('readerReplaceRules'),
      },
    };
  }

  /// 写备份 zip 到 [dirPath]，返回文件。目录不可写抛错由 UI 提示。
  static Future<File> exportToDir(String dirPath) async {
    final data = await buildBackupData();
    final bytes = utf8.encode(JsonUtils.encode(data));
    Directory(dirPath).createSync(recursive: true);
    // 同秒重复导出不覆盖上一份：重名加序号
    var file = File(path.join(dirPath, backupFileName()));
    var n = 1;
    while (file.existsSync()) {
      final base = path.basenameWithoutExtension(file.path);
      file = File(path.join(
        dirPath,
        '${base.replaceAll(RegExp(r' \(\d+\)$'), '')} ($n).zip',
      ));
      n++;
    }
    final encoder = ZipFileEncoder()..create(file.path);
    try {
      encoder.addArchiveFile(
        ArchiveFile(entryName, bytes.length, bytes),
      );
    } finally {
      encoder.closeSync();
    }
    return file;
  }

  /// 解析备份文件（zip 或裸 json 都认），校验版本后返回数据。
  /// 不是书籍备份/版本太新抛中文错误。
  /// 备份文件/解压后 JSON 大小上限（防误选大文件/zip 炸弹
  /// 吃满内存；正常备份含几千书源也只有几 MB）
  static const int _maxBackupBytes = 64 * 1024 * 1024;

  static Future<Map<String, dynamic>> readBackupFile(File file) async {
    if (await file.length() > _maxBackupBytes) {
      throw '备份文件过大（超过 64MB），不像书籍备份';
    }
    final bytes = await file.readAsBytes();
    Map<String, dynamic>? data;
    try {
      final archive = ZipDecoder().decodeBytes(bytes);
      for (final entry in archive.files) {
        if (path.basename(entry.name) == entryName && entry.isFile) {
          if (entry.size > _maxBackupBytes) {
            throw '备份内容过大（超过 64MB），不像书籍备份';
          }
          data = JsonUtils.parseMap(utf8.decode(entry.content as List<int>));
          break;
        }
      }
    } catch (e) {
      if (e is String) rethrow; // 大小上限等明确错误不吞
      // 不是 zip 就按裸 json 再试
    }
    data ??= JsonUtils.parseMap(utf8.decode(bytes, allowMalformed: true));
    if (data == null || data['kind'] != 'book-backup') {
      throw '这不是 CMplayer Pro 的书籍备份文件';
    }
    final version = (data['version'] as num?)?.toInt() ?? 0;
    if (version > backupVersion) {
      throw '备份版本太新（v$version），请先升级应用再恢复';
    }
    return data;
  }

  /// 备份内容概要（恢复前给用户看清再选合并/覆盖）
  static ({int books, int sources, int bookmarks, int annotations, String at})
  summarize(Map<String, dynamic> data) {
    var bookmarks = 0;
    var annotations = 0;
    final books = data['books'];
    if (books is Map) {
      for (final v in books.values) {
        if (v is Map) {
          bookmarks += (v['bookmarks'] as List?)?.length ?? 0;
          annotations += (v['annotations'] as List?)?.length ?? 0;
        }
      }
    }
    return (
      books: (data['shelf'] as List?)?.length ?? 0,
      sources: (data['bookSources'] as List?)?.length ?? 0,
      bookmarks: bookmarks,
      annotations: annotations,
      at: data['exportedAt']?.toString() ?? '',
    );
  }

  /// 恢复。[replace]=true 覆盖；false 合并（同 key 进度取更新的一边，
  /// 书签/划线并集，书源同址以备份为准）。
  ///
  /// 原子性：先全量校验再动手；覆盖也不先清空——新书/新源写好后
  /// 才删旧的，中途失败按快照整体回滚（书架/书源/设置/书签划线），
  /// 不留「清了一半」的空书架。
  /// 死书处理：本地书正文不在备份里，本机也没有正文文件且源文件
  /// 不在的条目不恢复（恢复了也打不开、还占着 localPath 挡重新
  /// 导入）；可重新下载的书把「已下」但文件缺失的章改回待下；
  /// 失效的 file:// 封面/本地路径清掉。
  /// 设置只认白名单键（备份文件可被篡改，任意键能改下载目录等
  /// 敏感设置）；路径类设置在本机不存在的目录直接跳过。
  /// 返回 (书架本数, 书源个数)。
  static Future<(int, int)> restore(
    Map<String, dynamic> data, {
    required bool replace,
  }) async {
    final service = NovelDownloadService.to;
    final shelfRaw = (data['shelf'] as List?) ?? const [];
    final booksRaw = data['books'] is Map
        ? Map<String, dynamic>.from(data['books'] as Map)
        : const <String, dynamic>{};
    final sourcesRaw = (data['bookSources'] as List?) ?? const [];

    // ---- 1) 先校验/清洗全部条目，坏条目跳过不拖垮整包 ----
    final incoming = <String, NovelShelfItem>{};
    for (final raw in shelfRaw) {
      final item = _sanitizeItem(raw);
      if (item != null) incoming[item.key] = item;
    }

    // 下载中恢复：先暂停全部并等在途退出，防下载收尾
    // 把旧条目冲回书架（快照也按暂停后状态拍）
    await service.pauseAllForRestore();

    // ---- 2) 快照（回滚用）----
    final shelfSnapshot = {
      for (final e in service.items.entries) e.key: e.value.toJson(),
    };
    final legado = LegadoSourceService.to;
    await legado.ensureLoaded();
    final sourcesSnapshot = [
      for (final src in legado.sources) Map<String, dynamic>.of(src.raw),
    ];
    final settingsSnapshot = {
      for (final k in _settingWhitelist)
        k: GStorage.setting.get(k),
    };
    // 快照覆盖现有全部书 + 备份书：覆盖删除的旧书、
    // 章节名表（含逐章状态）回滚时都要完整还原
    final extrasSnapshot = <String, Map<String, dynamic>>{
      for (final key in {...service.items.keys, ...incoming.keys})
        key: {
          'bookmarks': NovelDownloadService.loadBookmarks(key),
          'annotations': [
            for (final a in ReaderExtras.loadAnnotations(key)) a.toJson(),
          ],
          'fontFamily': NovelDownloadService.bookFontFamily(key),
          'chapterNames': NovelDownloadService.loadChapterNames(key),
          'chapterStatuses':
              NovelDownloadService.loadChapterStatuses(key),
        },
    };

    var bookCount = 0;
    var sourceCount = 0;
    try {
      // ---- 3) 书源：覆盖整表替换（备份为空也清旧源，
      // 与弹窗「清掉现有书源」一致；被删旧源清登录态，
      // 保留源登录态不动）；合并导入，失败如实抛错回滚，
      // 不报「恢复完成」假口径 ----
      if (replace) {
        final beforeSources = legado.sources.toList();
        sourceCount = await legado.replaceAllForRestore(sourcesRaw);
        final keepKeys = {for (final src in legado.sources) src.key};
        await legado.clearLoginForRemoved(
          beforeSources.where((src) => !keepKeys.contains(src.key)),
        );
      } else if (sourcesRaw.isNotEmpty) {
        // 合并恢复保留备份里的包信息（旧备份没包字段
        // 进未分组），不把全部源并成一个新包
        final (added, updated) = await legado.importText(
          JsonUtils.encode(sourcesRaw),
          preservePack: true,
        );
        sourceCount = added + updated;
      }

      // ---- 4) 书架条目 + 书签划线 ----
      for (final item in incoming.values) {
        if (!_reconcileContent(item)) continue; // 死书不恢复
        final existing = service.items[item.key];
        if (existing != null && existing.lastReadAt > item.lastReadAt) {
          item
            ..lastReadChapter = existing.lastReadChapter
            ..lastReadRatio = existing.lastReadRatio
            ..lastReadAt = existing.lastReadAt;
        }
        service.upsertShelfItem(item, revive: true);
        bookCount++;
        final extra = booksRaw[item.key];
        if (extra is Map) {
          await _restoreBookExtras(item.key, extra, replace: replace);
        }
      }

      // ---- 5) 设置（白名单 + 类型/路径校验）----
      final settings = data['settings'];
      if (settings is Map) {
        for (final e in settings.entries) {
          final key = e.key.toString();
          if (!_settingWhitelist.contains(key) || e.value == null) {
            continue;
          }
          if (!_settingValueOk(key, e.value)) continue;
          await GStorage.setting.put(key, e.value);
        }
        if (replace) {
          // 覆盖彻底：备份里没有/为空的白名单设置清掉
          // 回默认，不留旧设置冒充已覆盖
          for (final key in _settingWhitelist) {
            if (!settings.containsKey(key) || settings[key] == null) {
              await GStorage.setting.delete(key);
            }
          }
        }
        ReaderExtras.rulesRevision++;
      } else if (replace) {
        for (final key in _settingWhitelist) {
          await GStorage.setting.delete(key);
        }
        ReaderExtras.rulesRevision++;
      }

      // ---- 6) 覆盖：最后才删备份里没有的旧书（只删
      // 记录不删正文文件夹，与弹窗承诺一致；墓碑+代次
      // 防迟到预取写回）----
      if (replace) {
        for (final key in service.items.keys.toList()) {
          if (!incoming.containsKey(key)) {
            await service.removeShelfRecordOnly(key);
          }
        }
      }
    } catch (_) {
      // ---- 回滚到快照 ----
      try {
        service.items.clear();
        await GStorage.novelShelf.clear();
        for (final e in shelfSnapshot.entries) {
          await GStorage.novelShelf.put(e.key, e.value);
        }
        service.reloadFromBox();
        // 回滚整表替换不清登录态（以前删光再导入把全部
        // 书源登录态清掉，审计严重项）
        await legado.replaceAllForRestore(sourcesSnapshot);
        for (final e in settingsSnapshot.entries) {
          if (e.value == null) {
            await GStorage.setting.delete(e.key);
          } else {
            await GStorage.setting.put(e.key, e.value);
          }
        }
        for (final e in extrasSnapshot.entries) {
          await _restoreBookExtras(
            e.key,
            e.value,
            replace: true,
            forceChapterNames: true,
          );
        }
      } catch (_) {
        // 回滚本身失败只能如实抛原错，数据可能部分恢复
      }
      rethrow;
    }

    service.reloadFromBox();
    return (bookCount, sourceCount);
  }

  static const Set<String> _settingWhitelist = {
    SettingBoxKey.readerNovelSettings,
    SettingBoxKey.readerComicSettings,
    SettingBoxKey.bookTheme,
    SettingBoxKey.shelfLayoutMode,
    SettingBoxKey.bookImportFolder,
    SettingBoxKey.readerFontFolder,
    SettingBoxKey.bookSearchHistory,
    'readerReplaceRules',
  };

  static bool _settingValueOk(String key, Object? value) {
    switch (key) {
      case SettingBoxKey.readerNovelSettings:
      case SettingBoxKey.readerComicSettings:
        return value is String || value is Map;
      case SettingBoxKey.bookImportFolder:
      case SettingBoxKey.readerFontFolder:
        // 路径类：别的手机的目录在本机不存在就别写，免得导入/
        // 字体扫描对着死路径空转（甚至指向不该扫的目录）
        return value is String &&
            (value.isEmpty || Directory(value).existsSync());
      default:
        return value is String;
    }
  }

  /// 条目清洗：key 必须安全（防 ../ 穿越写文件）、数值夹界、
  /// 状态白名单；解析不了的条目返回 null 跳过
  static NovelShelfItem? _sanitizeItem(Object? raw) {
    if (raw is! Map) return null;
    try {
      final map = Map<String, dynamic>.from(raw);
      final key = map['key']?.toString() ?? '';
      if (!RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]*$').hasMatch(key)) {
        return null;
      }
      if (map['site'] is! Map) map['site'] = <String, dynamic>{};
      final item = NovelShelfItem.fromJson(map);
      item.chapterTotal = item.chapterTotal.clamp(0, 100000);
      item.lastReadChapter = item.chapterTotal == 0
          ? 0
          : item.lastReadChapter.clamp(0, item.chapterTotal - 1);
      item.lastReadRatio = item.lastReadRatio.clamp(0.0, 1.0);
      if (!const {'downloading', 'paused', 'done', 'failed', 'partial'}
          .contains(item.status)) {
        item.status = 'paused';
      }
      if (item.status == 'downloading') item.status = 'paused';
      // 逐章状态与章数对齐
      item.chapterStatus = [
        for (var i = 0; i < item.chapterTotal; i++)
          i < item.chapterStatus.length &&
                  item.chapterStatus[i] >= 0 &&
                  item.chapterStatus[i] <= 3
              ? item.chapterStatus[i]
              : ChapterStatus.pending,
      ];
      return item;
    } catch (_) {
      return null;
    }
  }

  /// 正文对账：返回 false = 死书不恢复。
  /// 本地书本机无正文且源文件不在 → 死；可下载书缺文件的
  /// done 章改回待下；失效 file:// 封面与死 localPath 清掉
  static bool _reconcileContent(NovelShelfItem item) {
    final hasAnyChapter = item.chapterTotal > 0 &&
        List.generate(item.chapterTotal, (i) => i)
            .any((i) => NovelDownloadService.hasChapter(item.key, i));
    final pdfOk = item.format == 'pdf' &&
        File(NovelDownloadService.pdfFilePath(item.key)).existsSync();
    final localFileOk =
        item.localPath.isNotEmpty && File(item.localPath).existsSync();
    if (item.kind == ShelfKind.local && !hasAnyChapter && !pdfOk) {
      // pdf 源文件还在可拷回；其余本地书需重新导入，不留死条目
      if (item.format == 'pdf' && localFileOk) {
        try {
          NovelDownloadService.bookDir(item.key);
          File(item.localPath)
              .copySync(NovelDownloadService.pdfFilePath(item.key));
        } catch (_) {
          return false;
        }
      } else {
        return false;
      }
    }
    // localPath 是 final 清不掉：本地死书已在上面拦下，
    // 可下载书的 localPath 本就应为空，异常值不影响打开
    if (item.vodPic.startsWith('file://')) {
      final p = item.vodPic.substring('file://'.length);
      if (!File(p).existsSync()) item.vodPic = '';
    }
    if (item.kind != ShelfKind.local) {
      var changed = false;
      for (var i = 0; i < item.chapterStatus.length; i++) {
        if (item.chapterStatus[i] == ChapterStatus.done &&
            !NovelDownloadService.hasChapter(item.key, i)) {
          item.chapterStatus[i] = ChapterStatus.pending;
          changed = true;
        }
      }
      if (changed && item.status == 'done') item.status = 'paused';
    }
    return true;
  }

  static Future<void> _restoreBookExtras(
    String key,
    Map<dynamic, dynamic> extra, {
    required bool replace,
    bool forceChapterNames = false,
  }) async {
    // 书签：合并按 chapter+time 去重并集
    final marks = [
      for (final e in (extra['bookmarks'] as List?) ?? const [])
        if (e is Map && (e['chapter'] as num?) != null)
          {
            'chapter': (e['chapter'] as num).toInt().clamp(0, 100000),
            'ratio': ((e['ratio'] as num?)?.toDouble() ?? 0)
                .clamp(0.0, 1.0),
            'label': e['label']?.toString() ?? '书签',
            'time': (e['time'] as num?)?.toInt() ?? 0,
          },
    ];
    if (marks.isNotEmpty || replace) {
      final merged = replace
          ? marks
          : _mergeBy(
              NovelDownloadService.loadBookmarks(key),
              marks,
              (m) => '${m['chapter']}_${m['time']}',
            );
      await NovelDownloadService.saveBookmarks(key, merged);
    }
    // 划线笔记：合并按 id 并集
    final notes = [
      for (final e in (extra['annotations'] as List?) ?? const [])
        if (e is Map) ReaderAnnotation.fromJson(e.cast<String, dynamic>()),
    ];
    if (notes.isNotEmpty || replace) {
      final existing = replace
          ? const <ReaderAnnotation>[]
          : ReaderExtras.loadAnnotations(key);
      final seen = {for (final a in existing) a.id};
      await ReaderExtras.saveAnnotations(key, [
        ...existing,
        for (final a in notes)
          if (!seen.contains(a.id)) a,
      ]);
    }
    // 每书字体
    final font = extra['fontFamily']?.toString() ?? '';
    if (font.isNotEmpty || replace) {
      await NovelDownloadService.setBookFontFamily(key, font);
    }
    // 章节名表：合并时本机已有表不盖（正文与名表配套）；
    // 覆盖/回滚以备份/快照为准整表写（含空表清掉恢复
    // 时写进去的名表，回滚完整，审计严重项）
    var names = [
      for (final e in (extra['chapterNames'] as List?) ?? const [])
        e.toString(),
    ];
    final total = NovelDownloadService.to.items[key]?.chapterTotal ?? 0;
    if (total > 0 && names.length != total && !forceChapterNames) {
      names = [
        for (var i = 0; i < total; i++)
          i < names.length ? names[i] : '第 ${i + 1} 章',
      ];
    }
    final statuses = [
      for (final e in (extra['chapterStatuses'] as List?) ?? const [])
        (e as num).toInt(),
    ];
    if (forceChapterNames) {
      await NovelDownloadService.writeChapterMeta(
        key,
        names,
        statuses.isNotEmpty
            ? statuses
            : (NovelDownloadService.to.items[key]?.chapterStatus ??
                const []),
      );
    } else if (names.isNotEmpty &&
        (replace ||
            NovelDownloadService.loadChapterNames(key).isEmpty)) {
      final item = NovelDownloadService.to.items[key];
      await NovelDownloadService.writeChapterMeta(
        key,
        names,
        item?.chapterStatus ?? const [],
      );
    }
  }

  static List<Map<String, dynamic>> _mergeBy(
    List<Map<String, dynamic>> existing,
    List<Map<String, dynamic>> incoming,
    String Function(Map<String, dynamic>) idOf,
  ) {
    final seen = {for (final m in existing) idOf(m)};
    return [
      ...existing,
      for (final m in incoming)
        if (!seen.contains(idOf(m))) m,
    ];
  }
}
