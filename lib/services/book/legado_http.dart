import 'dart:async' show TimeoutException, unawaited;
import 'dart:convert' show utf8;
import 'dart:typed_data' show Uint8List;

import 'package:charset/charset.dart' show gbk;
import 'package:dio/dio.dart';
import 'package:ds_player/services/book/legado_js.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_state_store.dart';
import 'package:ds_player/services/book/legado_webview.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/txt_codec.dart';

/// 书源网络层：地址后可带 ,{选项JSON}（method/body/headers/
/// charset/webView/webJs），源 header + putLoginHeader 登录头
/// 注入，cookie 走 [LegadoStateStore] 按源落盘的罐（与 JS
/// cookie.* 同一罐：enabledCookieJar 的源自动收/带，JS 显式
/// set 的恒带）。选项 webView:true 的地址改走真 WebView 渲染
/// （[LegadoWebView.render]），渲染失败回落普通直连拉取。
abstract final class LegadoHttp {
  static final _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 12),
      receiveTimeout: const Duration(seconds: 20),
      responseType: ResponseType.bytes,
      followRedirects: true,
      maxRedirects: 6,
      validateStatus: (s) => s != null && s < 500,
    ),
  );

  /// concurrentRate 节流状态：每源上次放行时刻 + 串行链
  static final _rateLast = <String, DateTime>{};
  static final _rateChain = <String, Future<void>>{};

  // 与 WebView 渲染同一 UA，单一来源在 LegadoWebView
  static const _ua = LegadoWebView.userAgent;

  /// 抓取并解码为文本。返回 (文本, 最终地址)。
  static Future<(String, String)> fetch(
    LegadoSource source,
    String urlWithOption, {
    String? referer,
    Duration timeout = const Duration(seconds: 20),
    LegadoWebViewCancelToken? cancelToken,
  }) async {
    final deadline = DateTime.now().add(timeout);
    cancelToken?.throwIfCancelled();
    await _throttle(source, cancelToken: cancelToken);
    cancelToken?.throwIfCancelled();
    final (url, option) = splitOption(urlWithOption);
    // header 是 JS/带模板时先求值（签名头源），失败回落静态解析
    Map<String, String> sourceHeaders;
    try {
      sourceHeaders =
          await LegadoJs.evalHeader(source) ?? _sourceHeaders(source);
    } catch (_) {
      sourceHeaders = _sourceHeaders(source);
    }
    final headers = <String, String>{
      'User-Agent': _ua,
      'Accept':
          'text/html,application/xhtml+xml,application/json,*/*;q=0.8',
      if (referer != null && referer.isNotEmpty) 'Referer': referer,
      ...sourceHeaders,
      // putLoginHeader 存的登录头（登录后 token 等），
      // 优先级高于源 header、低于地址选项显式头
      ...LegadoStateStore.loginHeaders(source.key),
    };
    final optHeaders = option['headers'];
    if (optHeaders is Map) {
      optHeaders.forEach((k, v) => headers[k.toString()] = v.toString());
    }
    // 静态 Cookie 头垫底、登录罐同名覆盖合并：以前静态头
    // 在场就整份不发登录 cookie，登录了也等于没登录
    final jarCookie = LegadoStateStore.cookieForUrl(
      source.key,
      url,
      jarEnabled: source.cookieJar,
    );
    if (jarCookie.isNotEmpty) {
      String? staticKey;
      for (final k in headers.keys) {
        if (k.toLowerCase() == 'cookie') staticKey = k;
      }
      final merged = LegadoStateStore.mergeCookieHeader(
        staticKey == null ? '' : headers[staticKey]!,
        jarCookie,
      );
      if (staticKey != null && staticKey != 'Cookie') {
        headers.remove(staticKey);
      }
      headers['Cookie'] = merged;
    }
    final method = (option['method']?.toString() ?? 'GET').toUpperCase();
    Object? body = option['body'];
    if (body is Map || body is List) body = JsonUtils.encode(body);
    if (method == 'POST' &&
        body is String &&
        !headers.keys.any((k) => k.toLowerCase() == 'content-type')) {
      headers['Content-Type'] = body.trimLeft().startsWith('{')
          ? 'application/json'
          : 'application/x-www-form-urlencoded';
    }
    final charsetName = option['charset']?.toString().toLowerCase() ?? '';

    // webView:true 的源（样本 188 个，含弯引号/单引号写法）：
    // 页面靠 JS 渲染/过验证，直连拉到的只是空壳，改走真
    // WebView 渲染，带已组装的头与选项 js/webJs。POST 带
    // body 的没法靠加载页面复现，仍走直连。渲染失败回落
    // 下边普通直连，不比以前差。
    if (isWebViewOption(option) && method == 'GET') {
      final webJs =
          (option['webJs'] ?? option['js'])?.toString().trim() ?? '';
      try {
        return await LegadoWebView.render(
          source,
          url,
          js: webJs.isEmpty ? null : webJs,
          headers: headers,
          timeout: Duration(
              milliseconds:
                  (deadline.difference(DateTime.now()).inMilliseconds * 0.7)
                      .round()),
          cancelToken: cancelToken,
        );
      } catch (e) {
        // 已取消不回落直连（退出后还发请求/弹页的根源）
        if (cancelToken?.isCancelled ?? false) rethrow;
        // 渲染失败回落直连：刷新渲染新收的 cookie，
        // 与渲染共用总预算（剩余时间）
        final fresh = LegadoStateStore.cookieForUrl(source.key, url,
            jarEnabled: source.cookieJar);
        if (fresh.isNotEmpty) {
          headers['Cookie'] = LegadoStateStore.mergeCookieHeader(
            headers['Cookie'] ?? '',
            fresh,
          );
        }
      }
    }

    final remaining = deadline.difference(DateTime.now());
    if (remaining <= Duration.zero) {
      throw TimeoutException('请求超时', timeout);
    }
    cancelToken?.throwIfCancelled();
    // 取消令牌真挂 dio：停止/超时/退出时底层连接立刻断，
    // 不再靠 .timeout 放弃等待让请求在后台继续跑满
    final dioCancel = CancelToken();
    if (cancelToken != null) {
      unawaited(cancelToken.onCancel.then((_) {
        if (!dioCancel.isCancelled) dioCancel.cancel('cancelled');
      }));
    }
    final resp = await _dio.request<List<int>>(
      url,
      data: method == 'GET' ? null : body,
      cancelToken: dioCancel,
      options: Options(
        method: method,
        headers: headers,
        responseType: ResponseType.bytes,
        sendTimeout: remaining,
        receiveTimeout: remaining,
      ),
    );
    cancelToken?.throwIfCancelled();
    // 401/403 不掩盖：以前错误页 HTML 当正文喂规则，搜到
    // 空/目录空只报规则失效，用户不知道是没登录/被拦
    final status = resp.statusCode ?? 0;
    if (status == 401 || status == 403) {
      throw LegadoException(
        'HTTP $status：站点拒绝访问，可能需要登录这个书源或过验证',
      );
    }
    if (status >= 400) {
      throw LegadoException('HTTP $status：站点返回错误');
    }

    final setCookie = resp.headers['set-cookie'];
    if (source.cookieJar && setCookie != null && setCookie.isNotEmpty) {
      LegadoStateStore.absorbSetCookie(
        source.key,
        resp.realUri.toString(),
        setCookie,
      );
    }

    final bytes = Uint8List.fromList(resp.data ?? const []);
    final text = _decode(bytes, charsetName, resp.headers.value('content-type'));
    final finalUrl = resp.realUri.toString();
    return (text, finalUrl.isEmpty ? url : finalUrl);
  }

  /// concurrentRate 节流（14 源）：「次数/毫秒」或单数字=间隔毫秒，
  /// 同源请求按间隔串行放行，防慢站限流把源打死。
  static Future<void> _throttle(
    LegadoSource source, {
    LegadoWebViewCancelToken? cancelToken,
  }) async {
    final raw = source.concurrentRate.trim();
    if (raw.isEmpty) return;
    final parts = raw.split('/');
    final count = parts.length > 1 ? int.tryParse(parts[0].trim()) ?? 1 : 1;
    final intervalMs = int.tryParse(parts.last.trim()) ?? 0;
    if (intervalMs <= 0 || count <= 0) return;
    final gap = Duration(milliseconds: (intervalMs / count).ceil());
    final key = source.key;
    final prev = _rateChain[key] ?? Future<void>.value();
    final mine = prev.then((_) async {
      final last = _rateLast[key];
      if (last != null) {
        final wait = gap - DateTime.now().difference(last);
        if (wait > Duration.zero) await Future<void>.delayed(wait);
      }
      _rateLast[key] = DateTime.now();
    });
    _rateChain[key] = mine.catchError((_) {});
    if (cancelToken == null) {
      await mine;
    } else {
      // 排队等节流时取消立即返回，不占调用方槽位干等；
      // 链上 mine 照常推进，后续请求节流口径不变
      await Future.any([mine, cancelToken.onCancel]);
      cancelToken.throwIfCancelled();
    }
  }

  /// 切分地址尾部 ,{选项}（选项可为 JSON5 宽松写法）。
  ///
  /// 样本里有弯引号写法（如 webView 选项值用中文弯引号包
  /// true）和单引号写法，单引号 JSON5 能解、弯引号解不了：
  /// 先原样解析，失败才把选项段的弯引号归一成直引号重试。
  /// 只在失败时归一，body 里合法的弯引号内容不被改动。
  static (String, Map<String, dynamic>) splitOption(String urlWithOption) {
    final s = urlWithOption.trim();
    // 选项是尾缀：从最后一个 ,{ 往前试，整段能解析成对象
    // 的才算（地址查询串里偶然的 ,{...} 不误切，选项头
    // 里嵌套的 ,{ 也不抢先）
    var idx = s.lastIndexOf(',{');
    while (idx > 0) {
      final optRaw = s.substring(idx + 1);
      var parsed = JsonUtils.parse(optRaw);
      if (parsed is! Map) {
        final normalized = _normalizeOptionQuotes(optRaw);
        if (normalized != optRaw) parsed = JsonUtils.parse(normalized);
      }
      if (parsed is Map) {
        return (s.substring(0, idx), Map<String, dynamic>.from(parsed));
      }
      idx = s.lastIndexOf(',{', idx - 1);
    }
    return (s, const {});
  }

  /// 选项段弯引号归一：中文弯双引号/弯单引号换成直引号。
  static String _normalizeOptionQuotes(String optRaw) => optRaw
      .replaceAll('“', '"')
      .replaceAll('”', '"')
      .replaceAll('‘', "'")
      .replaceAll('’', "'");

  /// 地址选项是否要求 WebView 渲染：webView 为 true、字符串
  /// true（大小写/弯引号/空格不计）或非零数字都算。
  static bool isWebViewOption(Map<String, dynamic> option) {
    final v = option['webView'];
    if (v == true) return true;
    if (v is num) return v != 0;
    if (v is String) {
      final s = _normalizeOptionQuotes(v)
          .replaceAll('"', '')
          .replaceAll("'", '')
          .trim()
          .toLowerCase();
      return s == 'true' || s == '1';
    }
    return false;
  }

  static Map<String, String> _sourceHeaders(LegadoSource source) {
    final raw = source.header.trim();
    if (raw.isEmpty) return const {};
    final parsed = JsonUtils.parse(raw);
    if (parsed is Map) {
      return {
        for (final e in parsed.entries) e.key.toString(): e.value.toString(),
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

  static String _decode(Uint8List bytes, String charsetName, String? ct) {
    if (bytes.isEmpty) return '';
    final cs = charsetName.isNotEmpty
        ? charsetName
        : (RegExp(r'charset=([\w-]+)').firstMatch(ct ?? '')?.group(1) ?? '')
            .toLowerCase();
    if (cs.contains('gbk') || cs.contains('gb2312') || cs.contains('gb18030')) {
      try {
        return gbk.decode(bytes);
      } catch (_) {}
    }
    try {
      return utf8.decode(bytes);
    } catch (_) {
      return decodeTxtBytes(bytes);
    }
  }

  /// 关键词编码：gbk 源按 GBK 字节百分号编码，其余 UTF-8。
  static String encodeKeyword(String keyword, String urlWithOption) {
    final (_, option) = splitOption(urlWithOption);
    final cs = option['charset']?.toString().toLowerCase() ?? '';
    if (cs.contains('gbk') || cs.contains('gb2312')) {
      final bytes = gbk.encode(keyword);
      return bytes
          .map((b) => '%${b.toRadixString(16).toUpperCase().padLeft(2, '0')}')
          .join();
    }
    return Uri.encodeComponent(keyword);
  }
}
