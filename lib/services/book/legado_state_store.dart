import 'dart:async' show scheduleMicrotask;
import 'dart:collection' show MapBase;

import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';

/// 书源运行时状态持久化（中件 part2）：按源落盘，跨搜索/详情/目录/
/// 正文与重启不丢。
///
/// 一份状态 = vars 表 + cookie 罐：
/// - vars 表承载 java.put/@put/@get、source.get/setVariable、
///   source.put/get、cache.put/get/delete、cache.putFile/getFile、
///   login header/info（prelude 里都编码进 vars，键前缀区分）；
///   cache.putMemory/getFromMemory 是内存语义，不落盘。
/// - cookie 罐按 host 存（JS cookie.* 与 legado_http 共用同一罐，
///   JS setCookie 的值普通 fetch 会带、fetch 收的 Set-Cookie JS
///   getCookie 能读到）；JS 显式 set 的 host 记 explicit，
///   enabledCookieJar=false 的源也只发显式 cookie。
/// 落盘走 Hive setting box 一个 JSON（源数多但单源状态小），
/// 变更微任务合并写，不在目录逐章循环里反复序列化。
abstract final class LegadoStateStore {
  static final _states = <String, _SourceState>{};
  static bool _loaded = false;
  static bool _loading = false;
  static bool _dirty = false;
  static bool _writeScheduled = false;

  /// 测试注入的假后端（key -> JSON 文本），null 走 Hive。
  static Map<String, String>? _testBackend;

  static const _maxValueChars = 256 * 1024;

  /// 该源的 vars 表（同一实例常驻，RuleContext 直接持有；
  /// 任何写入自动排队落盘）。
  static Map<String, String> varsFor(String sourceKey) =>
      _state(sourceKey).vars;

  static _SourceState _state(String sourceKey) {
    _ensureLoaded();
    return _states.putIfAbsent(
      sourceKey,
      () => _SourceState(_schedulePersist),
    );
  }

  static void _ensureLoaded() {
    if (_loaded) return;
    String? raw;
    try {
      raw = _testBackend != null
          ? _testBackend![SettingBoxKey.legadoSourceState]
          : GStorage.setting.get(SettingBoxKey.legadoSourceState)?.toString();
    } catch (_) {
      // Hive 还没 init（启动早期）：先内存跑，下次访问再试着读，
      // 读成功前不落盘，免得空表冲掉已存状态
      return;
    }
    _loaded = true;
    final parsed = JsonUtils.parseMap(raw ?? '');
    if (parsed == null) return;
    _loading = true;
    parsed.forEach((sourceKey, v) {
      if (v is! Map) return;
      final state = _states.putIfAbsent(
        sourceKey,
        () => _SourceState(_schedulePersist),
      );
      final vars = v['vars'];
      if (vars is Map) {
        vars.forEach((k, val) {
          // 内存里已有更新的值（Hive 晚到）不被旧盘覆盖
          state.vars.putIfAbsent(k.toString(), () => val?.toString() ?? '');
        });
      }
      final cookies = v['cookies'];
      if (cookies is Map) {
        cookies.forEach((k, val) {
          state.cookies.putIfAbsent(
            k.toString(),
            () => val?.toString() ?? '',
          );
        });
      }
      final explicit = v['explicitCookies'];
      if (explicit is List) {
        state.explicitCookies.addAll(explicit.map((e) => e.toString()));
      }
    });
    _loading = false;
  }

  static void _schedulePersist() {
    if (_loading) return;
    _dirty = true;
    if (_writeScheduled) return;
    _writeScheduled = true;
    scheduleMicrotask(() {
      _writeScheduled = false;
      flush();
    });
  }

  /// 立即落盘（微任务合并的兜底入口，测试/退出前可显式调）。
  static void flush() {
    if (!_dirty) return;
    _ensureLoaded();
    if (!_loaded) return; // Hive 未就绪，dirty 留着下次再写
    final out = <String, Object?>{};
    _states.forEach((sourceKey, state) {
      final vars = <String, String>{
        for (final e in state.vars.entries)
          if (!e.key.startsWith('cachem:') &&
              e.value.length <= _maxValueChars)
            e.key: e.value,
      };
      final cookies = <String, String>{
        for (final e in state.cookies.entries)
          if (e.value.isNotEmpty) e.key: e.value,
      };
      if (vars.isEmpty && cookies.isEmpty) return;
      out[sourceKey] = {
        'vars': vars,
        'cookies': cookies,
        'explicitCookies': state.explicitCookies.toList(),
      };
    });
    final text = JsonUtils.encode(out);
    try {
      if (_testBackend != null) {
        _testBackend![SettingBoxKey.legadoSourceState] = text;
      } else {
        // Hive put 是异步落盘，进程内以内存表为准
        GStorage.setting.put(SettingBoxKey.legadoSourceState, text);
      }
      _dirty = false;
    } catch (_) {
      // 写失败保留 dirty，下次变更再试
    }
  }

  // ===== cookie 罐（JS 与 HTTP 共用） =====

  /// tag 归一：完整地址取 host，裸域名原样，空 tag 用源站 host。
  static String cookieTag(String sourceKey, String? tag) {
    final t = (tag ?? '').trim();
    if (t.isEmpty) return Uri.tryParse(sourceKey)?.host ?? '';
    final host = Uri.tryParse(t)?.host ?? '';
    return host.isNotEmpty ? host : t.toLowerCase();
  }

  /// 某地址应带的 Cookie 头（无则空串）。
  /// [jarEnabled]=源 enabledCookieJar；关着时只发 JS 显式 set 的。
  static String cookieForUrl(
    String sourceKey,
    String url, {
    required bool jarEnabled,
  }) {
    final state = _state(sourceKey);
    final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
    final pairs = <String, String>{};
    void absorb(String cookie) {
      for (final pair in cookie.split(';')) {
        final i = pair.indexOf('=');
        if (i > 0) {
          pairs[pair.substring(0, i).trim()] = pair.substring(i + 1).trim();
        }
      }
    }

    // 旧版单串 cookie（vars.__cookie）作默认罐兼容
    final legacy = state.vars['__cookie'] ?? '';
    if (legacy.isNotEmpty) absorb(legacy);
    state.cookies.forEach((tag, cookie) {
      if (cookie.isEmpty) return;
      final match = tag.isEmpty ||
          host == tag ||
          host.endsWith('.$tag');
      if (!match) return;
      if (!jarEnabled && !state.explicitCookies.contains(tag)) return;
      absorb(cookie);
    });
    return pairs.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  /// JS cookie.setCookie/setWebCookie：显式写入（合并同名覆盖）。
  /// [explicit]=false 时只进罐不标显式（WebView 自动回收走这条，
  /// enabledCookieJar 关着的源不会因为回收被绕过开关）。
  static void setCookie(
    String sourceKey,
    String? tag,
    String cookie, {
    bool explicit = true,
  }) {
    final state = _state(sourceKey);
    final key = cookieTag(sourceKey, tag);
    state.cookies[key] = mergeCookieString(state.cookies[key] ?? '', cookie);
    if (explicit) state.explicitCookies.add(key);
    _schedulePersist();
  }

  /// WebView cookie 回收（按种前快照 diff）：[baseline] 是种
  /// cookie 前全局库里该 host 的存量合并本次种入值，[current]
  /// 是渲染/浏览后全局库的现状。只把相对 baseline 新增/改值
  /// 的存进本源罐、被页面删掉的从罐里删——全局库里别的源/
  /// 旧登录残留的同名 cookie 未变化时不进本源罐（防跨源串扰
  /// 与已删登录态复活）。[explicit] 只给用户在可见浏览器里
  /// 主动登录的回收用，无头渲染自动回收传 false 尊重罐开关。
  static void absorbWebViewCookies(
    String sourceKey,
    String url,
    Map<String, String> baseline,
    Map<String, String> current, {
    bool explicit = false,
  }) {
    final state = _state(sourceKey);
    final key = cookieTag(sourceKey, url);
    final changed = <String, String>{
      for (final e in current.entries)
        if (e.key.isNotEmpty && baseline[e.key] != e.value)
          e.key: e.value,
    };
    // 页面删掉的 cookie：罐里存的正是 baseline 那份才删，
    // 罐里是别的值（并发写入）不动
    final jarPairs = <String, String>{};
    for (final pair in (state.cookies[key] ?? '').split(';')) {
      final i = pair.indexOf('=');
      if (i > 0) {
        jarPairs[pair.substring(0, i).trim()] =
            pair.substring(i + 1).trim();
      }
    }
    final removed = <String>{
      for (final e in baseline.entries)
        if ((!current.containsKey(e.key) ||
                (current[e.key] ?? '').isEmpty) &&
            jarPairs[e.key] == e.value)
          e.key,
    };
    if (changed.isEmpty && removed.isEmpty) return;
    final merged = mergeCookieString(
      state.cookies[key] ?? '',
      changed.entries.map((e) => '${e.key}=${e.value}').join('; '),
      remove: removed,
    );
    if (merged.isEmpty) {
      state.cookies.remove(key);
      // 罐空了显式标记一并清，免得日后自动回收的 cookie
      // 借旧标记绕过 enabledCookieJar
      state.explicitCookies.remove(key);
    } else {
      state.cookies[key] = merged;
      if (explicit && changed.isNotEmpty) {
        state.explicitCookies.add(key);
      }
    }
    _schedulePersist();
  }

  /// JS cookie.removeCookie：带 tag 清该 host，不带清全源。
  static void removeCookie(String sourceKey, [String? tag]) {
    final state = _state(sourceKey);
    if (tag == null || tag.trim().isEmpty) {
      state.cookies.clear();
      state.explicitCookies.clear();
      state.vars['__cookie'] = '';
    } else {
      final key = cookieTag(sourceKey, tag);
      state.cookies.remove(key);
      state.explicitCookies.remove(key);
    }
    _schedulePersist();
  }

  /// HTTP 响应 Set-Cookie 收进罐（同名覆盖，空值/过期删除）。
  static void absorbSetCookie(
    String sourceKey,
    String url,
    List<String> setCookieHeaders,
  ) {
    if (setCookieHeaders.isEmpty) return;
    final state = _state(sourceKey);
    final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
    if (host.isEmpty) return;
    var current = state.cookies[host] ?? '';
    for (final header in setCookieHeaders) {
      final pair = header.split(';').first.trim();
      final i = pair.indexOf('=');
      if (i <= 0) continue;
      final name = pair.substring(0, i).trim();
      final value = pair.substring(i + 1).trim();
      final expired = value.isEmpty ||
          RegExp(r'max-age\s*=\s*0\b', caseSensitive: false)
              .hasMatch(header);
      current = expired
          ? mergeCookieString(current, '', remove: {name})
          : mergeCookieString(current, '$name=$value');
    }
    if (current.isEmpty) {
      state.cookies.remove(host);
    } else {
      state.cookies[host] = current;
    }
    _schedulePersist();
  }

  /// cookie 串合并：[add] 同名覆盖，[remove] 删名。
  static String mergeCookieString(
    String base,
    String add, {
    Set<String> remove = const {},
  }) {
    final pairs = <String, String>{};
    void absorb(String s) {
      for (final pair in s.split(';')) {
        final i = pair.indexOf('=');
        if (i > 0) {
          pairs[pair.substring(0, i).trim()] =
              pair.substring(i + 1).trim();
        }
      }
    }

    absorb(base);
    absorb(add);
    for (final name in remove) {
      pairs.remove(name);
    }
    return pairs.entries
        .where((e) => e.value.isNotEmpty)
        .map((e) => '${e.key}=${e.value}')
        .join('; ');
  }

  /// JS 求值前注入的 cookie 罐快照（tag -> cookie 串）。
  static Map<String, String> cookiesSnapshot(String sourceKey) =>
      Map.of(_state(sourceKey).cookies);

  /// JS 求值后回写 cookie 罐：只应用相对快照的变化，
  /// 并发求值互不冲掉对方新写的 host。
  static void applyCookiesFromJs(
    String sourceKey,
    Map<String, String> snapshot,
    Map<String, dynamic> returned,
  ) {
    final state = _state(sourceKey);
    var changed = false;
    returned.forEach((tag, v) {
      final value = v?.toString() ?? '';
      if (snapshot[tag] == value) return;
      changed = true;
      if (value.isEmpty) {
        state.cookies.remove(tag);
        state.explicitCookies.remove(tag);
      } else {
        state.cookies[tag] = value;
        state.explicitCookies.add(tag);
      }
    });
    for (final tag in snapshot.keys) {
      if (!returned.containsKey(tag)) {
        state.cookies.remove(tag);
        state.explicitCookies.remove(tag);
        changed = true;
      }
    }
    if (changed) _schedulePersist();
  }

  /// putLoginHeader 存的登录头（JSON 对象或 key: value 行式）。
  static Map<String, String> loginHeaders(String sourceKey) {
    final raw = _state(sourceKey).vars['__loginHeader']?.trim() ?? '';
    if (raw.isEmpty) return const {};
    final parsed = JsonUtils.parse(raw);
    if (parsed is Map) {
      return {
        for (final e in parsed.entries)
          if ((e.value?.toString() ?? '').isNotEmpty)
            e.key.toString(): e.value.toString(),
      };
    }
    final out = <String, String>{};
    for (final line in raw.split(RegExp(r'[\n;]'))) {
      final i = line.indexOf(':');
      if (i > 0) {
        out[line.substring(0, i).trim()] = line.substring(i + 1).trim();
      }
    }
    return out;
  }

  /// 删源时清状态（书源管理删除路径可调；不调也只是留一份小状态）。
  static void clearSource(String sourceKey) {
    if (_states.remove(sourceKey) != null) _schedulePersist();
  }

  /// 测试隔离：换假后端并清空内存（模拟重启 = 同后端再 reset）。
  static void resetForTest(Map<String, String> backend) {
    _states.clear();
    _loaded = false;
    _dirty = false;
    _writeScheduled = false;
    _testBackend = backend;
  }
}

class _SourceState {
  _SourceState(void Function() onMutate)
      : vars = _PersistentVars(onMutate);

  final _PersistentVars vars;
  final cookies = <String, String>{};
  final explicitCookies = <String>{};
}

/// 写即排队落盘的 vars 表。
class _PersistentVars extends MapBase<String, String> {
  _PersistentVars(this._onMutate);

  final void Function() _onMutate;
  final _inner = <String, String>{};

  @override
  String? operator [](Object? key) => _inner[key];

  @override
  void operator []=(String key, String value) {
    if (_inner[key] == value) return;
    _inner[key] = value;
    _onMutate();
  }

  @override
  void clear() {
    if (_inner.isEmpty) return;
    _inner.clear();
    _onMutate();
  }

  @override
  Iterable<String> get keys => _inner.keys;

  @override
  String? remove(Object? key) {
    final v = _inner.remove(key);
    if (v != null) _onMutate();
    return v;
  }
}
