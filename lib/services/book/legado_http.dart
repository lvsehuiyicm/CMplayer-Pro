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

  /// 响应体上限：异常大响应（误下文件/无限流）不进内存
  static const _maxResponseBytes = 32 * 1024 * 1024;

  /// 抓取并解码为文本。返回 (文本, 最终地址)。
  /// 重定向手动逐跳跟：每跳按新地址重组头（登录头/静态
  /// Cookie/Authorization 只发源站同域，cookie 罐按域
  /// 取），Set-Cookie 每跳都收（含 401/403，登录/验证
  /// 常在这类响应里种 cookie，以前抛错前没收就丢了）；
  /// 响应流式限长，超上限断连抛错不吃满内存。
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
    // header 是 JS/带模板时先求值（签名头源），受取消与
    // 总预算约束；取消必须真停，不能回落静态头继续发
    Map<String, String> sourceHeaders;
    try {
      final remain = deadline.difference(DateTime.now());
      sourceHeaders = await LegadoJs.evalHeader(
            source,
            cancelToken: cancelToken,
            timeout: remain <= Duration.zero
                ? const Duration(milliseconds: 1)
                : remain < const Duration(seconds: 15)
                    ? remain
                    : const Duration(seconds: 15),
          ) ??
          _sourceHeaders(source);
    } catch (_) {
      if (cancelToken?.isCancelled ?? false) rethrow;
      sourceHeaders = _sourceHeaders(source);
    }
    final optHeaders = <String, String>{
      if (option['headers'] is Map)
        for (final e in (option['headers'] as Map).entries)
          e.key.toString(): e.value.toString(),
    };
    var method = (option['method']?.toString() ?? 'GET').toUpperCase();
    Object? body = option['body'];
    if (body is Map || body is List) body = JsonUtils.encode(body);
    final charsetName = option['charset']?.toString().toLowerCase() ?? '';

    // 按目标地址组头：源 header 垫底、登录头次之（只发
    // 同域）、选项显式头优先；跨域时剥掉源 header 里的
    // Cookie/Authorization（选项显式写的除外，源作者对
    // 该地址的明确声明）；cookie 罐按域取、静态垫底合并
    Map<String, String> headersFor(String target) {
      final related =
          LegadoStateStore.hostRelatedToSource(source.url, target);
      final headers = <String, String>{
        'User-Agent': _ua,
        'Accept':
            'text/html,application/xhtml+xml,application/json,*/*;q=0.8',
        if (referer != null && referer.isNotEmpty) 'Referer': referer,
        for (final e in sourceHeaders.entries)
          if (related ||
              !const {'cookie', 'authorization'}
                  .contains(e.key.toLowerCase()))
            e.key: e.value,
        ...LegadoStateStore.loginHeadersForUrl(
          source.key,
          source.url,
          target,
        ),
        ...optHeaders,
      };
      final jarCookie = LegadoStateStore.cookieForUrl(
        source.key,
        target,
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
      if (method == 'POST' &&
          body is String &&
          !headers.keys.any((k) => k.toLowerCase() == 'content-type')) {
        headers['Content-Type'] = body.trimLeft().startsWith('{')
            ? 'application/json'
            : 'application/x-www-form-urlencoded';
      }
      return headers;
    }

    // webView:true 的源（样本 188 个，含弯引号/单引号写法）：
    // 页面靠 JS 渲染/过验证，直连拉到的只是空壳，改走真
    // WebView 渲染，带已组装的头与选项 js/webJs。POST 带
    // body 的没法靠加载页面复现，仍走直连。渲染失败回落
    // 下边普通直连（直连逐跳重组头，渲染新收的 cookie
    // 自动在罐里），不比以前差。
    if (isWebViewOption(option) && method == 'GET') {
      final webJs =
          (option['webJs'] ?? option['js'])?.toString().trim() ?? '';
      try {
        return await LegadoWebView.render(
          source,
          url,
          js: webJs.isEmpty ? null : webJs,
          headers: headersFor(url),
          timeout: Duration(
              milliseconds:
                  (deadline.difference(DateTime.now()).inMilliseconds * 0.7)
                      .round()),
          cancelToken: cancelToken,
        );
      } catch (e) {
        if (cancelToken?.isCancelled ?? false) rethrow;
        // 渲染失败回落直连
      }
    }

    var current = url;
    for (var hop = 0; hop <= 6; hop++) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        throw TimeoutException('请求超时', timeout);
      }
      cancelToken?.throwIfCancelled();
      final dioCancel = CancelToken();
      if (cancelToken != null) {
        unawaited(cancelToken.onCancel.then((_) {
          if (!dioCancel.isCancelled) dioCancel.cancel('cancelled');
        }));
      }
      final resp = await _dio.request<ResponseBody>(
        current,
        data: method == 'GET' || method == 'HEAD' ? null : body,
        cancelToken: dioCancel,
        options: Options(
          method: method,
          headers: headersFor(current),
          responseType: ResponseType.stream,
          followRedirects: false,
          sendTimeout: remaining,
          receiveTimeout: remaining,
        ),
      );
      final status = resp.statusCode ?? 0;
      // Set-Cookie 先收再判状态：401/403/重定向里种的
      // 登录/验证 cookie 不能丢（审计中等项）
      final setCookie = resp.headers['set-cookie'];
      if (source.cookieJar &&
          setCookie != null &&
          setCookie.isNotEmpty) {
        LegadoStateStore.absorbSetCookie(
          source.key,
          current,
          setCookie,
        );
      }
      final location = resp.headers.value('location') ?? '';
      if (status >= 300 &&
          status < 400 &&
          location.isNotEmpty &&
          hop < 6) {
        // 丢弃重定向响应体，下一跳按新地址重组头
        if (!dioCancel.isCancelled) dioCancel.cancel('discard');
        current = Uri.parse(current).resolve(location).toString();
        if (status == 303 ||
            ((status == 301 || status == 302) && method == 'POST')) {
          method = 'GET';
          body = null;
        }
        continue;
      }
      if (status == 401 || status == 403) {
        if (!dioCancel.isCancelled) dioCancel.cancel('discard');
        throw LegadoException(
          'HTTP $status：站点拒绝访问，可能需要登录这个书源或过验证',
        );
      }
      if (status >= 400) {
        if (!dioCancel.isCancelled) dioCancel.cancel('discard');
        throw LegadoException('HTTP $status：站点返回错误');
      }
      // 流式读体限长：超上限断连抛错
      final chunks = <int>[];
      final stream = resp.data?.stream;
      if (stream != null) {
        await for (final chunk in stream) {
          chunks.addAll(chunk);
          if (chunks.length > _maxResponseBytes) {
            if (!dioCancel.isCancelled) {
              dioCancel.cancel('too large');
            }
            throw LegadoException('响应过大（超过 32MB），已停止');
          }
          if (DateTime.now().isAfter(deadline)) {
            if (!dioCancel.isCancelled) dioCancel.cancel('timeout');
            throw TimeoutException('请求超时', timeout);
          }
        }
      }
      cancelToken?.throwIfCancelled();
      final bytes = Uint8List.fromList(chunks);
      final text =
          _decode(bytes, charsetName, resp.headers.value('content-type'));
      return (text, current);
    }
    throw LegadoException('重定向次数过多：$url');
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
