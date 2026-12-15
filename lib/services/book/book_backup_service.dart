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
        '-${two(d.hour)}${two(d.minute)}.zip';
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
      'bookSources': [
        for (final s in LegadoSourceService.to.sources) s.raw,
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
    final file = File(path.join(dirPath, backupFileName()));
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
  static Future<Map<String, dynamic>> readBackupFile(File file) async {
    final bytes = await file.readAsBytes();
    Map<String, dynamic>? data;
    try {
      final archive = ZipDecoder().decodeBytes(bytes);
      for (final entry in archive.files) {
        if (path.basename(entry.name) == entryName && entry.isFile) {
          data = JsonUtils.parseMap(utf8.decode(entry.content as List<int>));
          break;
        }
      }
    } catch (_) {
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

  /// 恢复。[replace]=true 覆盖：先清现有书架记录与书源再写入；
  /// false 合并：同 key 书以备份为准（进度取更新的一边），
  /// 书签/划线按 id/时间并集，书源同址以备份为准、其余保留。
  /// 正文文件不动：覆盖也不删已下载正文，重新下载/导入后进度接上。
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

    if (replace) {
      for (final key in service.items.keys.toList()) {
        service.pause(key);
      }
      service.items.clear();
      await GStorage.novelShelf.clear();
    }

    var bookCount = 0;
    for (final raw in shelfRaw) {
      if (raw is! Map) continue;
      final incoming =
          NovelShelfItem.fromJson(Map<String, dynamic>.from(raw));
      final existing = service.items[incoming.key];
      // 合并时进度取最近读更新的一边，其余元数据以备份为准
      if (existing != null && existing.lastReadAt > incoming.lastReadAt) {
        incoming
          ..lastReadChapter = existing.lastReadChapter
          ..lastReadRatio = existing.lastReadRatio
          ..lastReadAt = existing.lastReadAt;
      }
      // 正在下载的状态恢复后无队列，落暂停防假「下载中」
      if (incoming.status == 'downloading') incoming.status = 'paused';
      service.upsertShelfItem(incoming);
      bookCount++;

      final extra = booksRaw[incoming.key];
      if (extra is Map) {
        await _restoreBookExtras(incoming.key, extra, replace: replace);
      }
    }

    // 书源
    final sourcesRaw = (data['bookSources'] as List?) ?? const [];
    var sourceCount = 0;
    if (sourcesRaw.isNotEmpty) {
      final legado = LegadoSourceService.to;
      await legado.ensureLoaded();
      if (replace) {
        await legado.removeMany(legado.sources.toList());
      }
      try {
        final (added, updated) =
            await legado.importText(JsonUtils.encode(sourcesRaw));
        sourceCount = added + updated;
      } catch (_) {
        // 书源包坏不拖垮书架恢复，计数为 0 如实报
      }
    }

    // 设置
    final settings = data['settings'];
    if (settings is Map) {
      for (final e in settings.entries) {
        if (e.value != null) {
          await GStorage.setting.put(e.key.toString(), e.value);
        }
      }
      ReaderExtras.rulesRevision++;
    }

    service.reloadFromBox();
    return (bookCount, sourceCount);
  }

  static Future<void> _restoreBookExtras(
    String key,
    Map<dynamic, dynamic> extra, {
    required bool replace,
  }) async {
    // 书签：合并按 chapter+time 去重并集
    final marks = [
      for (final e in (extra['bookmarks'] as List?) ?? const [])
        if (e is Map) e.cast<String, dynamic>(),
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
    // 章节名表：本机已有正文时不盖状态，只在缺表时补名
    final names = [
      for (final e in (extra['chapterNames'] as List?) ?? const [])
        e.toString(),
    ];
    if (names.isNotEmpty &&
        NovelDownloadService.loadChapterNames(key).isEmpty) {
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
