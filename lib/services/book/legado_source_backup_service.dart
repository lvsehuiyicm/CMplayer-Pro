import 'dart:convert' show utf8;
import 'dart:io' show Directory, File, FileSystemException, Platform;

import 'package:archive/archive.dart' show ArchiveFile, ZipDecoder;
import 'package:archive/archive_io.dart' show ZipFileEncoder;
import 'package:ds_player/services/book/legado_check_store.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_source_service.dart';
import 'package:ds_player/services/book/legado_state_store.dart';
import 'package:ds_player/services/book/legado_webview.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/path_utils.dart' show appSupportDirPath;
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:path/path.dart' as path;

/// 书源专用备份（Pro 0.0.64，xu 定）：书源管理页
/// 「书源校验」旁边「书源备份」，点进去直接勾选要备份
/// 的书源包，点开始备份才选文件夹、选完直接备份。
///
/// 备份文件 = zip，根目录一份 `book_source_backup.json`：
/// 所选包的源原样（含包名/整包开关/单个启停）、每源
/// 登录状态与运行时状态（登录信息/登录头/变量/cookie）、
/// 校验结果。恢复合并/覆盖二选一，失败整体回滚。
abstract final class LegadoSourceBackupService {
  static const int backupVersion = 1;
  static const String entryName = 'book_source_backup.json';
  static const int _maxBackupBytes = 64 * 1024 * 1024;

  /// 上次备份选的文件夹（选过就记成默认文件夹，
  /// 下次打开备份页最上面直接显示）。
  static String get lastFolder =>
      GStorage.setting
          .get(SettingBoxKey.legadoSourceBackupFolder)
          ?.toString() ??
      '';

  /// 默认文件夹（xu 2026-12-17 定）：备份页最上面显示，
  /// 点开始备份可以自己选文件夹，不选就备份到这里。
  /// 选过文件夹后以选过的为准；没选过落应用默认目录
  /// `cmplayer pro/backup/书源备份`。
  static String get defaultFolder {
    final last = lastFolder.trim();
    if (last.isNotEmpty) return last;
    return Platform.isAndroid
        ? '/storage/emulated/0/cmplayer pro/backup/书源备份'
        : path.join(appSupportDirPath, 'book-source-backup');
  }

  static Future<void> rememberFolder(String dirPath) =>
      GStorage.setting.put(
        SettingBoxKey.legadoSourceBackupFolder,
        dirPath,
      );

  /// 备份文件名带日期时间，同秒重名在导出时加序号，
  /// 绝不覆盖旧备份。
  static String backupFileName([DateTime? now]) {
    final d = now ?? DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return '书源备份_${d.year}${two(d.month)}${two(d.day)}'
        '_${two(d.hour)}${two(d.minute)}${two(d.second)}.zip';
  }

  /// 组装备份数据：[packIds] 是勾选的包，空/包不存在抛错。
  static Future<Map<String, dynamic>> buildBackupData(
    Set<String> packIds,
  ) async {
    final service = LegadoSourceService.to;
    await service.ensureLoaded();
    if (service.loadError != null) {
      throw LegadoException(service.loadError!);
    }
    if (packIds.isEmpty) {
      throw LegadoException('先勾选要备份的书源包');
    }
    final packs = [
      for (final pack in service.packs)
        if (packIds.contains(pack.id)) pack,
    ];
    if (packs.length != packIds.length) {
      throw LegadoException('勾选的书源包有变化，请重新勾选');
    }
    final selected = [
      for (final source in service.sources)
        if (packIds.contains(source.packId)) source,
    ];
    if (selected.isEmpty) {
      throw LegadoException('勾选的书源包里没有书源');
    }
    final keys = [for (final source in selected) source.key];
    return {
      'app': 'cmplayer-pro',
      'kind': 'book-source-backup',
      'version': backupVersion,
      'exportedAt': DateTime.now().toIso8601String(),
      'packs': [
        for (final pack in packs)
          {
            'id': pack.id,
            'name': pack.name,
            'enabled': pack.packEnabled,
            'count': pack.total,
          },
      ],
      'sources': [
        for (final source in selected) _deepCopy(source.raw),
      ],
      'states': LegadoStateStore.exportStates(keys),
      'checks': LegadoCheckStore.exportRecords(keys),
    };
  }

  /// 备份所选包到 [dirPath]，返回写好的文件。
  /// 文件夹不可写/权限失效抛错由页面提示重选；
  /// 重名加序号并独占创建，绝不覆盖旧备份，
  /// 写失败删掉半成品不留坏文件冒充备份。
  static Future<File> exportToDir(
    String dirPath,
    Set<String> packIds,
  ) async {
    final data = await buildBackupData(packIds);
    final bytes = utf8.encode(JsonUtils.encode(data));
    if (bytes.length > _maxBackupBytes) {
      throw LegadoException('书源备份内容过大（超过 64MB），请少选几个包分开备份');
    }
    Directory(dirPath).createSync(recursive: true);
    final baseName = backupFileName();
    final stem = path.basenameWithoutExtension(baseName);
    File? file;
    for (var n = 0; file == null; n++) {
      final candidate = File(path.join(
        dirPath,
        n == 0 ? baseName : '$stem ($n).zip',
      ));
      try {
        // 独占创建占位：同名已有备份时换序号，
        // 不截断、不覆盖旧文件
        candidate.createSync(exclusive: true);
        file = candidate;
      } on FileSystemException {
        if (!candidate.existsSync()) rethrow;
      }
    }
    try {
      final encoder = ZipFileEncoder()..create(file.path);
      try {
        encoder.addArchiveFile(
          ArchiveFile(entryName, bytes.length, bytes),
        );
      } finally {
        encoder.closeSync();
      }
    } catch (_) {
      try {
        if (file.existsSync()) file.deleteSync();
      } catch (_) {}
      rethrow;
    }
    return file;
  }

  /// 解析备份文件（zip 或裸 json 都认），不是书源专用
  /// 备份/版本太新/没有书源抛中文错误。
  static Future<Map<String, dynamic>> readBackupFile(File file) async {
    if (!file.existsSync()) {
      throw '备份文件不存在了，请重新选择';
    }
    if (await file.length() > _maxBackupBytes) {
      throw '备份文件过大（超过 64MB），不像书源备份';
    }
    final bytes = await file.readAsBytes();
    Map<String, dynamic>? data;
    try {
      final archive = ZipDecoder().decodeBytes(bytes);
      for (final entry in archive.files) {
        if (path.basename(entry.name) == entryName && entry.isFile) {
          if (entry.size > _maxBackupBytes) {
            throw '备份内容过大（超过 64MB），不像书源备份';
          }
          data = JsonUtils.parseMap(
            utf8.decode(entry.content as List<int>),
          );
          break;
        }
      }
    } catch (e) {
      if (e is String) rethrow;
      // 不是 zip 就按裸 json 再试
    }
    data ??= JsonUtils.parseMap(utf8.decode(bytes, allowMalformed: true));
    if (data == null || data['kind'] != 'book-source-backup') {
      throw '这不是 CMplayer Pro 的书源备份文件';
    }
    final version = (data['version'] as num?)?.toInt() ?? 0;
    if (version > backupVersion) {
      throw '备份版本太新（v$version），请先升级应用再恢复';
    }
    if (_normalizedSources(data).isEmpty) {
      throw '备份里没有可恢复的书源';
    }
    return data;
  }

  /// 备份内容概要（恢复前给用户看清再选合并/覆盖）。
  static ({
    int packs,
    int sources,
    int states,
    int checks,
    String packNames,
    String at,
  }) summarize(Map<String, dynamic> data) {
    final sources = _normalizedSources(data);
    final packs = groupLegadoPacks(sources);
    final states = data['states'];
    final checks = data['checks'];
    final keys = {for (final source in sources) source.key};
    return (
      packs: packs.length,
      sources: sources.length,
      states: states is Map
          ? states.keys.where(keys.contains).length
          : 0,
      checks: checks is Map
          ? checks.keys.where(keys.contains).length
          : 0,
      packNames: packs.map((pack) => pack.name).join('、'),
      at: data['exportedAt']?.toString() ?? '',
    );
  }

  /// 恢复。[replace]=true 覆盖：现有书源/登录状态/
  /// 校验结果整份换成备份里的；false 合并：备份里的
  /// 包与源整份恢复（启停/登录/校验以备份为准），
  /// 备份外包不动。中途失败按快照整体回滚。
  /// 返回 (恢复源数, 新增, 更新)。
  static Future<(int, int, int)> restore(
    Map<String, dynamic> data, {
    required bool replace,
  }) async {
    final incoming = _normalizedSources(data);
    if (incoming.isEmpty) {
      throw LegadoException('备份里没有可恢复的书源');
    }
    final incomingKeys = {for (final source in incoming) source.key};
    final service = LegadoSourceService.to;
    await service.ensureLoaded();
    if (service.loadError != null) {
      throw LegadoException(service.loadError!);
    }

    final sourcesSnapshot = [
      for (final source in service.sources) _deepCopy(source.raw),
    ];
    final statesSnapshot = LegadoStateStore.exportAllStates();
    final checksSnapshot = LegadoCheckStore.exportAllRecords();
    // 恢复会换掉这些源的登录态：先记旧 cookie，
    // 恢复后清全局 WebView 库里的旧值，防旧登录复活/
    // 串给同站其它源（新登录态在罐里，渲染时重新种）
    final affectedKeys = replace
        ? {for (final source in service.sources) source.key}
        : incomingKeys;
    final ownedCookies = <String, Map<String, String>>{};
    for (final key in affectedKeys) {
      LegadoStateStore.cookiePairsByHost(key).forEach((host, pairs) {
        ownedCookies.putIfAbsent(host, () => {}).addAll(pairs);
      });
    }

    try {
      final (added, updated, _) = await service.restoreBackupSources(
        [for (final source in incoming) source.raw],
        replace: replace,
      );
      final states = data['states'];
      await LegadoStateStore.replaceStates(
        states is Map
            ? Map<String, dynamic>.from(states)
            : const <String, dynamic>{},
        keys: incomingKeys,
        clearAll: replace,
      );
      final checks = data['checks'];
      await LegadoCheckStore.replaceRecords(
        checks is Map
            ? Map<String, dynamic>.from(checks)
            : const <String, dynamic>{},
        keys: incomingKeys,
        clearAll: replace,
      );
      try {
        await LegadoWebView.clearOwnedCookies(ownedCookies);
      } catch (_) {
        // 清全局旧 cookie 失败不连坐已恢复的源/登录态，
        // 罐里是新状态，渲染回收有基线 diff 防旧值复活
      }
      return (incoming.length, added, updated);
    } catch (_) {
      try {
        await service.replaceAllForRestore(sourcesSnapshot);
        await LegadoStateStore.replaceStates(
          statesSnapshot,
          keys: statesSnapshot.keys.toSet(),
          clearAll: true,
        );
        await LegadoCheckStore.replaceRecords(
          checksSnapshot,
          keys: checksSnapshot.keys.toSet(),
          clearAll: true,
        );
      } catch (_) {
        // 回滚本身失败只能如实抛原错
      }
      rethrow;
    }
  }

  /// 备份源归一：与书源加载同口径补包身份、去重，
  /// 保证状态/校验结果的键与恢复后的源身份对得上。
  static List<LegadoSource> _normalizedSources(
    Map<String, dynamic> data,
  ) {
    final rawList = data['sources'];
    if (rawList is! List) return const [];
    final out = <LegadoSource>[];
    final seen = <String>{};
    final packSwitch = <String, bool>{};
    for (final raw in rawList) {
      if (raw is! Map) continue;
      final source = LegadoSource(Map<String, dynamic>.from(raw));
      if (source.url.isEmpty || source.name.isEmpty) continue;
      if (source.packId.isEmpty &&
          !source.raw.containsKey('_cmPackId') &&
          source.packName != legadoUngroupedPackName) {
        source.packId = legadoPackIdForName(source.packName);
      }
      if (source.packId.isNotEmpty &&
          source.raw['_cmPackName']?.toString().trim().isEmpty != false) {
        source.packName = source.packId.startsWith('pack:')
            ? source.packId.substring(5)
            : source.packId;
      }
      final enabled = packSwitch.putIfAbsent(
        source.packId,
        () => source.packEnabled,
      );
      source.packEnabled = enabled;
      if (!seen.add(source.key)) continue;
      out.add(source);
    }
    return out;
  }

  static Map<String, dynamic> _deepCopy(Map<String, dynamic> raw) =>
      JsonUtils.parseMap(JsonUtils.encode(raw)) ??
      Map<String, dynamic>.of(raw);
}
