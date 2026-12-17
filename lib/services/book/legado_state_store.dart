import 'dart:async' show scheduleMicrotask, unawaited;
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

  /// 写代次：flushAsync 等 Hive 落盘期间又有新写时，
  /// 不能把新写的 dirty 一并清掉（假同步/丢写）
  static int _writeGen = 0;

  /// 盘上状态 JSON 损坏时的原文：首次落盘前先另存一份
  /// 备份键再写新表，绝不直接覆盖掉可找回的原状态
  static String? _corruptRaw;
  static bool _corruptStashed = false;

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
    if (parsed == null) {
      if ((raw ?? '').trim().isNotEmpty) _corruptRaw = raw;
      return;
    }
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
      final meta = v['cookieMeta'];
      if (meta is Map) {
        meta.forEach((k, val) {
          if (val is Map) {
            state.cookieMeta.putIfAbsent(
              k.toString(),
              () => Map<String, Object?>.from(val),
            );
          }
        });
      }
    });
    _loading = false;
  }

  static void _schedulePersist() {
    if (_loading) return;
    _dirty = true;
    _writeGen++;
    if (_writeScheduled) return;
    _writeScheduled = true;
    scheduleMicrotask(() {
      _writeScheduled = false;
      flush();
    });
  }

  /// 立即落盘（微任务合并的兜底入口）。Hive put 是异步
  /// 的，这里只是发起；要确证落盘（退出登录/删源/退出
  /// 应用前）必须 await [flushAsync]，别把发起当完成。
  static void flush() => unawaited(flushAsync());

  /// 真落盘：等 Hive put 完成才清 dirty；等待期间的新写
  /// 靠代次区分不清掉，写失败保留 dirty 下次再试。
  static Future<void> flushAsync() async {
    if (!_dirty && _corruptRaw == null) return;
    _ensureLoaded();
    if (!_loaded) return; // Hive 未就绪，dirty 留着下次再写
    final gen = _writeGen;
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
        'cookieMeta': state.cookieMeta,
      };
    });
    final text = JsonUtils.encode(out);
    try {
      if (_testBackend != null) {
        _testBackend![SettingBoxKey.legadoSourceState] = text;
      } else {
        // 盘上原状态损坏：先把原文另存备份键保住可找回
        // 的登录态/变量，再写新表，不直接覆盖
        final corrupt = _corruptRaw;
        if (corrupt != null && !_corruptStashed) {
          await GStorage.setting.put(
            '${SettingBoxKey.legadoSourceState}CorruptBackup',
            corrupt,
          );
          _corruptStashed = true;
          _corruptRaw = null;
        }
        await GStorage.setting.put(
          SettingBoxKey.legadoSourceState,
          text,
        );
      }
      if (_writeGen == gen) _dirty = false;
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
    final uri = Uri.tryParse(url);
    final host = uri?.host.toLowerCase() ?? '';
    if (host.isEmpty) return '';
    final reqPath = (uri?.path.isEmpty ?? true) ? '/' : uri!.path;
    final pairs = <String, String>{};
    void absorb(String cookie) {
      for (final pair in cookie.split(';')) {
        final i = pair.indexOf('=');
        if (i > 0) {
          pairs[pair.substring(0, i).trim()] = pair.substring(i + 1).trim();
        }
      }
    }

    bool domainMatches(String domain, bool hostOnly) =>
        domain.isNotEmpty &&
        (host == domain || (!hostOnly && host.endsWith('.$domain')));
    bool pathMatches(String cookiePath) {
      if (cookiePath.isEmpty || cookiePath == '/') return true;
      if (reqPath == cookiePath) return true;
      return reqPath.startsWith(cookiePath) &&
          (cookiePath.endsWith('/') ||
              reqPath[cookiePath.length] == '/');
    }

    // 旧版单串 cookie（vars.__cookie）作默认罐兼容：只发源站
    // 及其子域，不再发给任意 host（跨站串 cookie，审计项）
    final legacy = state.vars['__cookie'] ?? '';
    final sourceHost = Uri.tryParse(sourceKey)?.host.toLowerCase() ?? '';
    if (legacy.isNotEmpty && domainMatches(sourceHost, false)) {
      absorb(legacy);
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    var pruned = false;
    // 先宽后窄：父域在前、子域/host-only 在后覆盖同名
    final tags = state.cookies.keys.toList()
      ..sort((a, b) => a.length.compareTo(b.length));
    for (final tag in tags) {
      final cookie = state.cookies[tag] ?? '';
      if (cookie.isEmpty) continue;
      if (!domainMatches(tag, false)) continue;
      if (!jarEnabled && !state.explicitCookies.contains(tag)) continue;
      for (final pair in cookie.split(';')) {
        final i = pair.indexOf('=');
        if (i <= 0) continue;
        final name = pair.substring(0, i).trim();
        final meta = state.cookieMeta['$tag|$name'];
        if (meta != null) {
          final expires = (meta['expires'] as num?)?.toInt() ?? 0;
          if (expires > 0 && expires <= nowMs) {
            pruned = true;
            continue;
          }
          if (meta['secure'] == true && uri?.scheme != 'https') continue;
          final domain = meta['domain']?.toString() ?? tag;
          if (!domainMatches(domain, meta['hostOnly'] == true)) continue;
          if (!pathMatches(meta['path']?.toString() ?? '/')) continue;
        }
        pairs[name] = pair.substring(i + 1).trim();
      }
    }
    if (pruned) _schedulePersist();
    return pairs.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  /// 合并 Cookie 头：[base] 静态头垫底，[override] 登录罐
  /// 同名覆盖。以前只要源 header/选项里写了静态 Cookie，
  /// 登录罐整份被挡在外面不发（审计项）。
  static String mergeCookieHeader(String base, String override) =>
      mergeCookieString(base, override);

  /// 该源罐里全部 host（退出登录清 WebView cookie 用）。
  static List<String> cookieHosts(String sourceKey) =>
      _state(sourceKey).cookies.keys.where((k) => k.isNotEmpty).toList();

  /// 该源罐里 host -> {name: value}（含旧版 __cookie 在
  /// 源站 host 下）：退出/删源清全局 WebView cookie 时
  /// 只删值与本源一致的，不连坐同 host 其它源。
  static Map<String, Map<String, String>> cookiePairsByHost(
    String sourceKey,
  ) {
    final state = _state(sourceKey);
    final out = <String, Map<String, String>>{};
    void absorb(String host, String cookie) {
      if (host.isEmpty || cookie.isEmpty) return;
      final map = out.putIfAbsent(host, () => {});
      for (final pair in cookie.split(';')) {
        final i = pair.indexOf('=');
        if (i > 0) {
          map[pair.substring(0, i).trim()] =
              pair.substring(i + 1).trim();
        }
      }
    }

    absorb(
      Uri.tryParse(sourceKey)?.host.toLowerCase() ?? '',
      state.vars['__cookie'] ?? '',
    );
    state.cookies.forEach(absorb);
    return out;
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
    for (final name in removed) {
      state.cookieMeta.remove('$key|$name');
    }
    if (merged.isEmpty) {
      state.cookies.remove(key);
      // 罐空了显式标记一并清，免得日后自动回收的 cookie
      // 借旧标记绕过 enabledCookieJar
      state.explicitCookies.remove(key);
      state.cookieMeta.removeWhere((k, _) => k.startsWith('$key|'));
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
      state.cookieMeta.clear();
      state.vars['__cookie'] = '';
    } else {
      final key = cookieTag(sourceKey, tag);
      state.cookies.remove(key);
      state.explicitCookies.remove(key);
      state.cookieMeta.removeWhere((k, _) => k.startsWith('$key|'));
    }
    _schedulePersist();
  }

  /// HTTP 响应 Set-Cookie 收进罐：Domain/Path/Expires/
  /// Max-Age/Secure 全认（以前只存 name=value，host-only
  /// cookie 被发到子域、路径限定 cookie 全站发、过期
  /// cookie 永久活着，审计项）。Domain 必须与请求 host
  /// 同域或其父域，否则整条拒绝（防跨站种 cookie）。
  static void absorbSetCookie(
    String sourceKey,
    String url,
    List<String> setCookieHeaders,
  ) {
    if (setCookieHeaders.isEmpty) return;
    final state = _state(sourceKey);
    final uri = Uri.tryParse(url);
    final host = uri?.host.toLowerCase() ?? '';
    if (host.isEmpty) return;
    for (final header in setCookieHeaders) {
      final segments = header.split(';');
      final pair = segments.first.trim();
      final i = pair.indexOf('=');
      if (i <= 0) continue;
      final name = pair.substring(0, i).trim();
      final value = pair.substring(i + 1).trim();
      final attrs = <String, String>{};
      for (final seg in segments.skip(1)) {
        final t = seg.trim();
        final eq = t.indexOf('=');
        if (eq > 0) {
          attrs[t.substring(0, eq).trim().toLowerCase()] =
              t.substring(eq + 1).trim();
        } else if (t.isNotEmpty) {
          attrs[t.toLowerCase()] = '';
        }
      }
      var domain = (attrs['domain'] ?? '').toLowerCase();
      if (domain.startsWith('.')) domain = domain.substring(1);
      final hostOnly = domain.isEmpty;
      if (hostOnly) domain = host;
      if (host != domain && !host.endsWith('.$domain')) continue;
      // 公共后缀粗防：单段域名（com/cn 等）不许种
      if (!hostOnly && !domain.contains('.')) continue;
      var cookiePath = attrs['path'] ?? '';
      if (!cookiePath.startsWith('/')) {
        final reqPath = uri?.path ?? '/';
        final slash = reqPath.lastIndexOf('/');
        cookiePath = slash > 0 ? reqPath.substring(0, slash + 1) : '/';
      }
      int? expiresMs;
      final maxAge = int.tryParse(attrs['max-age'] ?? '');
      if (maxAge != null) {
        expiresMs =
            DateTime.now().millisecondsSinceEpoch + maxAge * 1000;
      } else if ((attrs['expires'] ?? '').isNotEmpty) {
        expiresMs = _parseHttpDate(attrs['expires']!)
            ?.millisecondsSinceEpoch;
      }
      final expired = value.isEmpty ||
          (expiresMs != null &&
              expiresMs <= DateTime.now().millisecondsSinceEpoch);
      final metaKey = '$domain|$name';
      if (expired) {
        final current = state.cookies[domain] ?? '';
        final next = mergeCookieString(current, '', remove: {name});
        if (next.isEmpty) {
          state.cookies.remove(domain);
        } else {
          state.cookies[domain] = next;
        }
        state.cookieMeta.remove(metaKey);
        continue;
      }
      state.cookies[domain] = mergeCookieString(
        state.cookies[domain] ?? '',
        '$name=$value',
      );
      state.cookieMeta[metaKey] = {
        'domain': domain,
        'path': cookiePath,
        'hostOnly': hostOnly,
        'secure': attrs.containsKey('secure'),
        'expires': ?expiresMs,
      };
    }
    _schedulePersist();
  }

  static DateTime? _parseHttpDate(String raw) {
    // RFC1123: Wed, 21 Oct 2015 07:28:00 GMT
    final m = RegExp(
      r'(\d{1,2})\s+(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)'
      r'\s+(\d{4})\s+(\d{2}):(\d{2}):(\d{2})',
    ).firstMatch(raw);
    if (m == null) return DateTime.tryParse(raw);
    const months = {
      'Jan': 1, 'Feb': 2, 'Mar': 3, 'Apr': 4, 'May': 5, 'Jun': 6,
      'Jul': 7, 'Aug': 8, 'Sep': 9, 'Oct': 10, 'Nov': 11, 'Dec': 12,
    };
    return DateTime.utc(
      int.parse(m.group(3)!),
      months[m.group(2)!]!,
      int.parse(m.group(1)!),
      int.parse(m.group(4)!),
      int.parse(m.group(5)!),
      int.parse(m.group(6)!),
    );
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
        state.cookieMeta.removeWhere((k, _) => k.startsWith('$tag|'));
      } else {
        state.cookies[tag] = value;
        state.explicitCookies.add(tag);
      }
    });
    for (final tag in snapshot.keys) {
      if (!returned.containsKey(tag)) {
        state.cookies.remove(tag);
        state.explicitCookies.remove(tag);
        state.cookieMeta.removeWhere((k, _) => k.startsWith('$tag|'));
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

  /// host 是否与源站同域/子域/父域关系（登录头发送范围）。
  static bool hostRelatedToSource(String sourceUrl, String url) {
    final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
    final sourceHost =
        Uri.tryParse(sourceUrl)?.host.toLowerCase() ?? '';
    if (host.isEmpty || sourceHost.isEmpty) return false;
    return host == sourceHost ||
        host.endsWith('.$sourceHost') ||
        sourceHost.endsWith('.$host');
  }

  /// 登录头只发给源站同域地址：重定向/规则拼出的陌生
  /// 域名不带 token（审计中等项：登录头跨 host 泄漏）。
  static Map<String, String> loginHeadersForUrl(
    String sourceKey,
    String sourceUrl,
    String url,
  ) =>
      hostRelatedToSource(sourceUrl, url)
          ? loginHeaders(sourceKey)
          : const {};

  /// 删源时清状态（书源管理删除路径可调；不调也只是留一份小状态）。
  static void clearSource(String sourceKey) {
    if (_states.remove(sourceKey) != null) _schedulePersist();
  }

  /// 书源专用备份导出：只导出指定源的完整运行时状态
  /// （登录信息/登录头/变量/cache + cookie 罐/显式标记/
  /// cookie 属性）。内存缓存 cachem: 与落盘口径一致不导出，
  /// 超长值同样不导出，避免备份恢复出落不了盘的状态。
  static Map<String, dynamic> exportStates(Iterable<String> sourceKeys) {
    _ensureLoaded();
    final out = <String, dynamic>{};
    for (final key in sourceKeys) {
      final state = _states[key];
      if (state == null) continue;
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
      if (vars.isEmpty && cookies.isEmpty) continue;
      out[key] = {
        'vars': vars,
        'cookies': cookies,
        'explicitCookies': state.explicitCookies.toList(),
        'cookieMeta': {
          for (final e in state.cookieMeta.entries)
            e.key: Map<String, Object?>.of(e.value),
        },
      };
    }
    return out;
  }

  /// 全部状态快照（书源备份恢复失败回滚用）。
  static Map<String, dynamic> exportAllStates() {
    _ensureLoaded();
    return exportStates(_states.keys.toList());
  }

  /// 书源专用备份恢复：[keys] 是备份里全部源身份，
  /// 这些源的状态整份换成备份里的（备份里没状态 =
  /// 清掉现有登录态/变量，恢复口径与备份一致）；
  /// [clearAll] 时连备份外源的旧状态一起清（覆盖恢复）。
  /// 合并恢复只动 [keys]，别的包登录态不连坐。
  static Future<void> replaceStates(
    Map<String, dynamic> states, {
    required Set<String> keys,
    bool clearAll = false,
  }) async {
    _ensureLoaded();
    if (!_loaded) {
      throw StateError('书源登录状态还没加载好，请稍后再试');
    }
    if (clearAll) {
      _states.clear();
    } else {
      for (final key in keys) {
        _states.remove(key);
      }
    }
    for (final key in keys) {
      final raw = states[key];
      if (raw is! Map) continue;
      final state = _SourceState(_schedulePersist);
      final vars = raw['vars'];
      if (vars is Map) {
        vars.forEach((k, v) {
          final value = v?.toString() ?? '';
          if (!k.toString().startsWith('cachem:') &&
              value.length <= _maxValueChars) {
            state.vars[k.toString()] = value;
          }
        });
      }
      final cookies = raw['cookies'];
      if (cookies is Map) {
        cookies.forEach((k, v) {
          final value = v?.toString() ?? '';
          if (value.isNotEmpty) state.cookies[k.toString()] = value;
        });
      }
      final explicit = raw['explicitCookies'];
      if (explicit is List) {
        state.explicitCookies.addAll(explicit.map((e) => e.toString()));
      }
      final meta = raw['cookieMeta'];
      if (meta is Map) {
        meta.forEach((k, v) {
          if (v is Map) {
            state.cookieMeta[k.toString()] =
                Map<String, Object?>.from(v);
          }
        });
      }
      if (state.vars.isNotEmpty || state.cookies.isNotEmpty) {
        _states[key] = state;
      }
    }
    _schedulePersist();
    await flushAsync();
    if (_dirty) {
      throw StateError('书源登录状态保存失败');
    }
  }

  /// 测试隔离：换假后端并清空内存（模拟重启 = 同后端再 reset）。
  static void resetForTest(Map<String, String> backend) {
    _states.clear();
    _loaded = false;
    _dirty = false;
    _writeGen = 0;
    _corruptRaw = null;
    _corruptStashed = false;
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

  /// cookie 属性表：`domain|name` -> {domain,path,hostOnly,
  /// secure,expires}，Set-Cookie 收进时记，发送时按它过滤。
  final cookieMeta = <String, Map<String, Object?>>{};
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
