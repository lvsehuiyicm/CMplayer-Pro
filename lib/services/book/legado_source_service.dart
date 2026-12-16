import 'dart:async' show unawaited;
import 'dart:io' show Directory, File;
import 'dart:typed_data' show Uint8List;

import 'package:dio/dio.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_state_store.dart';
import 'package:ds_player/services/book/legado_webview.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/path_utils.dart' show appSupportDirPath;
import 'package:ds_player/utils/txt_codec.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:get/get.dart';
import 'package:path/path.dart' as path;

/// 书源管理：导入（本地 json 文件 / 在线链接）、启停、删除、持久化。
/// 全量原始 JSON 落 appSupport/legado/book_sources.json，
/// 大包（2802 源）解析走 isolate 不卡 UI。不内置任何书源。
///
/// 加载竞态（审计严重项）：ensureLoaded 以前加载中直接
/// 返回空表，导入/删除拿到空表合并后落盘，把盘上全部
/// 书源冲掉。现在所有调用方共享同一加载 future，等真
/// 加载完；全部变更（导入/启停/删除/落盘）走串行链，
/// 两个导入并发也不会互相覆盖。
class LegadoSourceService extends GetxService {
  static LegadoSourceService get to => Get.isRegistered<LegadoSourceService>()
      ? Get.find<LegadoSourceService>()
      : Get.put(LegadoSourceService());

  final sources = RxList<LegadoSource>();
  final loaded = false.obs;
  Future<void>? _loadFuture;

  /// 盘上书源文件读不出来且隔离不掉时的阻塞原因：非空时
  /// 一切变更拒绝执行，绝不拿内存空表覆盖盘上原文件
  /// （审计严重项：读坏后导入/启停/删除冲掉全部书源）。
  String? _loadError;
  String? get loadError => _loadError;

  /// 变更串行链：导入/启停/删除逐个落定
  Future<void> _mutationChain = Future<void>.value();

  File get _file => File(
        path.join(appSupportDirPath, 'legado', 'book_sources.json'),
      );

  Future<void> ensureLoaded() {
    if (loaded.value) return Future<void>.value();
    return _loadFuture ??= _load();
  }

  /// 读一份候选文件并校验：文件不存在返回 null；内容
  /// 损坏/截断/全是无效条目返回 null 并记 [corrupt]；
  /// 合法（含合法空数组）返回源表。读 IO 错向上抛，
  /// 与内容损坏区分（IO 错可能是瞬时故障，不隔离文件）。
  Future<List<Map<String, dynamic>>?> _readCandidate(
    File f,
    void Function() corrupt,
  ) async {
    if (!f.existsSync()) return null;
    final text = await f.readAsString();
    final (ok, list) = await compute(_parsePackChecked, text);
    if (!ok) {
      corrupt();
      return null;
    }
    return list;
  }

  Future<void> _load() async {
    try {
      var mainCorrupt = false;
      List<Map<String, dynamic>>? list;
      try {
        list = await _readCandidate(_file, () => mainCorrupt = true);
      } catch (_) {
        // 主文件 IO 读失败：先试备份，备份也读不出就阻塞
        // 变更保住原文件，不按空表继续
        list = await _readCandidate(
          File('${_file.path}.bak'),
          () {},
        ).catchError((Object _) => null);
        if (list == null) {
          _loadError = '书源文件读取失败，为防覆盖原有书源已暂停导入/删除，'
              '请重启应用再试';
          return;
        }
      }
      if (list == null) {
        // 主文件损坏/不存在：依次试上次落盘的 .tmp 残留与
        // .bak 备份，任一合法就用它并回写主文件自愈
        for (final suffix in const ['.tmp', '.bak']) {
          var bad = false;
          try {
            list = await _readCandidate(
              File('${_file.path}$suffix'),
              () => bad = true,
            );
          } catch (_) {
            list = null;
          }
          if (list != null && !bad) break;
          list = null;
        }
        if (list != null) {
          sources.assignAll(list.map(LegadoSource.new));
          try {
            await _persist();
          } catch (_) {
            // 自愈回写失败不拦使用，内存表已是备份内容
          }
          return;
        }
        if (mainCorrupt) {
          // 主文件确实损坏且无可用备份：把坏文件改名隔离
          // 保存（可找回），再按空表起步；隔离不掉就阻塞
          // 变更，绝不直接覆盖坏文件里的原有书源
          try {
            await _file.rename(
              '${_file.path}.corrupt-'
              '${DateTime.now().millisecondsSinceEpoch}',
            );
          } catch (_) {
            _loadError = '书源文件已损坏且无法隔离，为防覆盖原有书源'
                '已暂停导入/删除';
            return;
          }
        }
        sources.clear();
        return;
      }
      sources.assignAll(list.map(LegadoSource.new));
    } finally {
      loaded.value = true;
    }
  }

  Future<T> _mutate<T>(Future<T> Function() action) {
    final run = _mutationChain.then((_) async {
      await ensureLoaded();
      final err = _loadError;
      if (err != null) throw LegadoException(err);
      // 变更前快照：落盘失败回滚内存表，内存与盘上口径
      // 一致，不出现「界面已删、重启又回来/已导入重启没了」
      final snapshot = [
        for (final src in sources) Map<String, dynamic>.of(src.raw),
      ];
      try {
        return await action();
      } catch (_) {
        sources
          ..assignAll(snapshot.map(LegadoSource.new))
          ..refresh();
        rethrow;
      }
    });
    _mutationChain = run.then<void>((_) {}, onError: (Object _) {});
    return run;
  }

  List<LegadoSource> get enabled =>
      sources.where((s) => s.enabled).toList();

  /// 可搜索源（含小说/音频/漫画/文件/视频全部类型，排序不变）
  List<LegadoSource> get searchable =>
      enabled.where((s) => s.searchable).toList()
        ..sort((a, b) {
          final w = b.weight.compareTo(a.weight);
          return w != 0 ? w : a.customOrder.compareTo(b.customOrder);
        });

  List<String> get groups {
    final set = <String>{};
    for (final s in sources) {
      for (final g in s.group.split(',')) {
        final t = g.trim();
        if (t.isNotEmpty) set.add(t);
      }
    }
    return set.toList()..sort();
  }

  LegadoSource? byUrl(String url) {
    for (final s in sources) {
      if (s.url == url) return s;
    }
    return null;
  }

  /// 导入一段书源 JSON 文本（单个对象或数组）。返回 (新增, 更新)。
  Future<(int, int)> importText(String text) => _mutate(() async {
        final (packOk, list) = await compute(_parsePackChecked, text);
        if (!packOk || list.isEmpty) {
          throw LegadoException('没有识别到书源，请确认是「阅读」格式的 json');
        }
        var added = 0;
        var updated = 0;
        final index = {for (final s in sources) s.key: s};
        for (final raw in list) {
          final src = LegadoSource(raw);
          if (src.url.isEmpty || src.name.isEmpty) continue;
          final old = index[src.key];
          if (old == null) {
            sources.add(src);
            index[src.key] = src;
            added++;
          } else {
            // 更新保留用户启停选择
            raw['enabled'] = old.enabled;
            sources[sources.indexOf(old)] = src;
            index[src.key] = src;
            updated++;
          }
        }
        sources.refresh();
        await _persist();
        return (added, updated);
      });

  Future<(int, int)> importFile(String filePath) async {
    final bytes = await File(filePath).readAsBytes();
    return importText(decodeTxtBytes(bytes));
  }

  Future<(int, int)> importLink(String url) async {
    // 流式限长：超 32MB 立刻断连，不整包进内存才发现过大
    final cancel = CancelToken();
    final resp = await Dio().get<ResponseBody>(
      url.trim(),
      cancelToken: cancel,
      options: Options(
        responseType: ResponseType.stream,
        connectTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(seconds: 30),
        headers: const {'User-Agent': 'Mozilla/5.0'},
      ),
    );
    final bytes = <int>[];
    await for (final chunk in resp.data!.stream) {
      bytes.addAll(chunk);
      if (bytes.length > 32 * 1024 * 1024) {
        cancel.cancel('too large');
        throw LegadoException('书源包过大（超过 32MB）');
      }
    }
    if (bytes.isEmpty) throw LegadoException('链接下载为空');
    return importText(decodeTxtBytes(Uint8List.fromList(bytes)));
  }

  Future<void> setEnabled(LegadoSource source, bool enabled) =>
      _mutate(() async {
        source.enabled = enabled;
        sources.refresh();
        await _persist();
      });

  Future<void> setGroupEnabled(String group, bool enabled) =>
      _mutate(() async {
        for (final s in sources) {
          if (s.group.split(',').map((g) => g.trim()).contains(group)) {
            s.enabled = enabled;
          }
        }
        sources.refresh();
        await _persist();
      });

  Future<void> setAllEnabled(bool enabled) => _mutate(() async {
        for (final s in sources) {
          s.enabled = enabled;
        }
        sources.refresh();
        await _persist();
      });

  /// 删源连登录态一起清（审计项）：罐/变量/登录头与全局
  /// WebView cookie 都清，重新导入同址源不会继承旧账号。
  Future<void> _clearLoginState(LegadoSource source) async {
    // 只清全局库里与本源罐值完全一致的 cookie：同 host
    // 其它源的登录态值不同，不连坐清掉（审计中等项）
    final owned = LegadoStateStore.cookiePairsByHost(source.key);
    LegadoStateStore.clearSource(source.key);
    await LegadoStateStore.flushAsync();
    await LegadoWebView.clearOwnedCookies(owned);
  }

  /// 备份覆盖恢复删掉的旧源清登录态（整表替换本身不
  /// 清，调用方算出被删集合后调这里；回滚不调）
  Future<void> clearLoginForRemoved(
    Iterable<LegadoSource> removed,
  ) async {
    for (final src in removed) {
      await _clearLoginState(src);
    }
  }

  Future<void> remove(LegadoSource source) => _mutate(() async {
        sources.removeWhere((s) => s.key == source.key);
        await _persist();
        await _clearLoginState(source);
      });

  /// 批量删除（书源校验删不可用）：一次落盘，返回实际删掉个数
  Future<int> removeMany(
    Iterable<LegadoSource> targets, {
    bool clearLogin = true,
  }) =>
      _mutate(() async {
        final list = targets.toList();
        final keys = {for (final t in list) t.key};
        final before = sources.length;
        sources.removeWhere((s) => keys.contains(s.key));
        final removed = before - sources.length;
        if (removed > 0) {
          await _persist();
          if (clearLogin) {
            for (final t in list) {
              await _clearLoginState(t);
            }
          }
        }
        return removed;
      });

  /// 备份恢复/回滚专用：整表替换为 [rawList] 并落盘，
  /// 不清任何源的登录态（回滚把全部源删了再导入会把
  /// 登录态全清掉，审计严重项）。[rawList] 为空即清空。
  /// 返回实际写入个数（无效条目跳过）。
  Future<int> replaceAllForRestore(List<dynamic> rawList) =>
      _mutate(() async {
        final list = <LegadoSource>[];
        final seen = <String>{};
        for (final raw in rawList) {
          if (raw is! Map) continue;
          final src = LegadoSource(Map<String, dynamic>.from(raw));
          if (src.url.isEmpty || src.name.isEmpty) continue;
          if (!seen.add(src.key)) continue;
          list.add(src);
        }
        sources
          ..assignAll(list)
          ..refresh();
        await _persist();
        return list.length;
      });

  /// 落盘：写 .tmp 后 rename 原子替换，替换前把旧主文件
  /// 拷成 .bak（主文件损坏时靠它自愈）。失败向上抛，
  /// 调用方回滚内存表，不假装已保存（审计：状态落盘
  /// 假同步）。
  Future<void> _persist() async {
    try {
      final dir = Directory(path.dirname(_file.path));
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final tmp = File('${_file.path}.tmp');
      await tmp.writeAsString(
        JsonUtils.encode([for (final s in sources) s.raw]),
        flush: true,
      );
      if (_file.existsSync()) {
        try {
          await _file.copy('${_file.path}.bak');
        } catch (_) {
          // 备份拷失败不拦主写
        }
      }
      await tmp.rename(_file.path);
    } catch (e) {
      throw LegadoException('书源保存失败：$e');
    }
  }

  void persistSoon() => unawaited(_mutate(_persist));
}

/// isolate 里解析书源包并校验完整性：顶层数组或单对象，
/// 过滤无名/无址条目。返回 (是否合法, 源表)：文本不是
/// JSON、或非空包里一条有效源都没有 = 不合法（截断/
/// 损坏），合法空数组 = (true, [])，两者必须分清，
/// 否则读坏文件会被当空表覆盖（审计严重项）。
(bool, List<Map<String, dynamic>>) _parsePackChecked(String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return (false, const []);
  final parsed = JsonUtils.parse(trimmed);
  if (parsed == null) return (false, const []);
  final out = <Map<String, dynamic>>[];
  void addOne(Object? v) {
    if (v is Map) {
      final m = Map<String, dynamic>.from(v);
      if ((m['bookSourceName']?.toString() ?? '').isNotEmpty &&
          (m['bookSourceUrl']?.toString() ?? '').isNotEmpty) {
        out.add(m);
      }
    }
  }

  if (parsed is List) {
    if (parsed.isEmpty) return (true, const []);
    parsed.forEach(addOne);
  } else if (parsed is Map) {
    addOne(parsed);
  } else {
    return (false, const []);
  }
  return (out.isNotEmpty, out);
}
