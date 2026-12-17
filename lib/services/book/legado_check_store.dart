import 'dart:async' show unawaited;

import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';

/// 一条已保存的书源校验结果（xu 2026-12-17：校验过的
/// 源要保留，退出再进来不用重测）。
class LegadoCheckRecord {
  const LegadoCheckRecord({
    required this.ok,
    required this.reason,
    required this.ms,
    required this.checkedAtMs,
  });

  final bool ok;
  final String reason;
  final int ms;

  /// 校验完成时间（毫秒时间戳），页面显示「上次校验」
  final int checkedAtMs;
}

/// 书源校验结果落盘：按源身份（包 id + 地址，即
/// LegadoSource.key）存可用/不可用/原因/耗时/时间，
/// Hive setting box 一份 JSON。源删/包删时由
/// LegadoSourceService 调 [removeKeys] 清对应记录，
/// 重新导入同身份源不继承旧结果（删时已清）。
abstract final class LegadoCheckStore {
  static final _records = <String, LegadoCheckRecord>{};
  static bool _loaded = false;

  /// 测试注入的假后端（key -> JSON 文本），null 走 Hive
  static Map<String, String>? _testBackend;

  static void debugSetTestBackend(Map<String, String>? backend) {
    _testBackend = backend;
    _records.clear();
    _loaded = false;
  }

  static void _ensureLoaded() {
    if (_loaded) return;
    String? raw;
    try {
      raw = _testBackend != null
          ? _testBackend![SettingBoxKey.legadoCheckResults]
          : GStorage.setting
              .get(SettingBoxKey.legadoCheckResults)
              ?.toString();
    } catch (_) {
      // Hive 还没 init：先内存跑，下次访问再读，
      // 读成功前不落盘，免得空表冲掉已存结果
      return;
    }
    _loaded = true;
    final parsed = JsonUtils.parseMap(raw ?? '');
    if (parsed == null) return;
    parsed.forEach((key, v) {
      if (v is! Map) return;
      _records.putIfAbsent(
        key,
        () => LegadoCheckRecord(
          ok: v['ok'] == true,
          reason: v['reason']?.toString() ?? '',
          ms: (v['ms'] as num?)?.toInt() ?? 0,
          checkedAtMs: (v['at'] as num?)?.toInt() ?? 0,
        ),
      );
    });
  }

  /// 某源的上次校验结果，没测过返回 null
  static LegadoCheckRecord? recordFor(String sourceKey) {
    _ensureLoaded();
    return _records[sourceKey];
  }

  /// 记一条新结果并落盘（校验中逐个测完就记，
  /// 中途退出已测的也保留）
  static void save(String sourceKey, LegadoCheckRecord record) {
    _ensureLoaded();
    _records[sourceKey] = record;
    unawaited(flushAsync());
  }

  /// 源删/包删清理对应记录
  static void removeKeys(Iterable<String> keys) {
    _ensureLoaded();
    var changed = false;
    for (final k in keys) {
      if (_records.remove(k) != null) changed = true;
    }
    if (changed) unawaited(flushAsync());
  }

  /// 书源专用备份导出：只导出指定源的校验结果。
  static Map<String, dynamic> exportRecords(Iterable<String> sourceKeys) {
    _ensureLoaded();
    return {
      for (final key in sourceKeys)
        if (_records[key] != null)
          key: {
            'ok': _records[key]!.ok,
            'reason': _records[key]!.reason,
            'ms': _records[key]!.ms,
            'at': _records[key]!.checkedAtMs,
          },
    };
  }

  /// 全部校验结果快照（书源备份恢复失败回滚用）。
  static Map<String, dynamic> exportAllRecords() {
    _ensureLoaded();
    return exportRecords(_records.keys.toList());
  }

  /// 书源专用备份恢复：[keys] 是备份里全部源身份，
  /// 这些源的结果整份换成备份里的（备份里没结果 =
  /// 清掉现有结果）；[clearAll] 时备份外旧结果一起清。
  static Future<void> replaceRecords(
    Map<String, dynamic> records, {
    required Set<String> keys,
    bool clearAll = false,
  }) async {
    _ensureLoaded();
    if (!_loaded) {
      throw StateError('书源校验结果还没加载好，请稍后再试');
    }
    if (clearAll) {
      _records.clear();
    } else {
      for (final key in keys) {
        _records.remove(key);
      }
    }
    for (final key in keys) {
      final raw = records[key];
      if (raw is! Map) continue;
      _records[key] = LegadoCheckRecord(
        ok: raw['ok'] == true,
        reason: raw['reason']?.toString() ?? '',
        ms: (raw['ms'] as num?)?.toInt() ?? 0,
        checkedAtMs: (raw['at'] as num?)?.toInt() ?? 0,
      );
    }
    await flushAsync();
  }

  /// 整表替换（备份恢复）后只留还在的源的记录
  static void pruneTo(Set<String> liveKeys) {
    _ensureLoaded();
    final before = _records.length;
    _records.removeWhere((k, _) => !liveKeys.contains(k));
    if (_records.length != before) unawaited(flushAsync());
  }

  static Future<void> flushAsync() async {
    _ensureLoaded();
    if (!_loaded) return;
    final text = JsonUtils.encode({
      for (final e in _records.entries)
        e.key: {
          'ok': e.value.ok,
          'reason': e.value.reason,
          'ms': e.value.ms,
          'at': e.value.checkedAtMs,
        },
    });
    try {
      if (_testBackend != null) {
        _testBackend![SettingBoxKey.legadoCheckResults] = text;
      } else {
        await GStorage.setting.put(
          SettingBoxKey.legadoCheckResults,
          text,
        );
      }
    } catch (_) {
      // 写失败内存里还在，下次 save/remove 再试
    }
  }
}
