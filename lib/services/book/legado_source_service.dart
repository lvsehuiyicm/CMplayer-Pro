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

  /// 变更串行链：导入/启停/删除逐个落定
  Future<void> _mutationChain = Future<void>.value();

  File get _file => File(
        path.join(appSupportDirPath, 'legado', 'book_sources.json'),
      );

  Future<void> ensureLoaded() {
    if (loaded.value) return Future<void>.value();
    return _loadFuture ??= _load();
  }

  Future<void> _load() async {
    try {
      final f = _file;
      if (f.existsSync()) {
        final text = await f.readAsString();
        final list = await compute(_parsePack, text);
        sources.assignAll(list.map(LegadoSource.new));
      }
    } catch (_) {
      // 坏文件按空处理，用户重新导入即可
    } finally {
      loaded.value = true;
    }
  }

  Future<T> _mutate<T>(Future<T> Function() action) {
    final run = _mutationChain.then((_) async {
      await ensureLoaded();
      return action();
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
        final list = await compute(_parsePack, text);
        if (list.isEmpty) {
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
    final resp = await Dio().get<List<int>>(
      url.trim(),
      options: Options(
        responseType: ResponseType.bytes,
        receiveTimeout: const Duration(seconds: 30),
        headers: const {'User-Agent': 'Mozilla/5.0'},
      ),
    );
    final bytes = resp.data ?? const <int>[];
    if (bytes.isEmpty) throw LegadoException('链接下载为空');
    if (bytes.length > 32 * 1024 * 1024) {
      throw LegadoException('书源包过大（超过 32MB）');
    }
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
    final hosts = <String>{
      Uri.tryParse(source.url)?.host ?? '',
      ...LegadoStateStore.cookieHosts(source.key),
    };
    LegadoStateStore.clearSource(source.key);
    LegadoStateStore.flush();
    await LegadoWebView.clearCookiesForHosts(hosts);
  }

  Future<void> remove(LegadoSource source) => _mutate(() async {
        sources.removeWhere((s) => s.key == source.key);
        await _persist();
        await _clearLoginState(source);
      });

  /// 批量删除（书源校验删不可用）：一次落盘，返回实际删掉个数
  Future<int> removeMany(Iterable<LegadoSource> targets) =>
      _mutate(() async {
        final list = targets.toList();
        final keys = {for (final t in list) t.key};
        final before = sources.length;
        sources.removeWhere((s) => keys.contains(s.key));
        final removed = before - sources.length;
        if (removed > 0) {
          await _persist();
          for (final t in list) {
            await _clearLoginState(t);
          }
        }
        return removed;
      });

  Future<void> _persist() async {
    try {
      final dir = Directory(path.dirname(_file.path));
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final tmp = File('${_file.path}.tmp');
      await tmp.writeAsString(
        JsonUtils.encode([for (final s in sources) s.raw]),
        flush: true,
      );
      await tmp.rename(_file.path);
    } catch (_) {
      // 落盘失败不阻断使用，下次变更再试
    }
  }

  void persistSoon() => unawaited(_mutate(_persist));
}

/// isolate 里解析书源包：顶层数组或单对象，过滤无名/无址条目。
List<Map<String, dynamic>> _parsePack(String text) {
  final parsed = JsonUtils.parse(text.trim());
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
    parsed.forEach(addOne);
  } else {
    addOne(parsed);
  }
  return out;
}
