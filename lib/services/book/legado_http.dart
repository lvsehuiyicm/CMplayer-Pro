import 'dart:convert' show utf8;
import 'dart:typed_data' show Uint8List;

import 'package:charset/charset.dart' show gbk;
import 'package:dio/dio.dart';
import 'package:ds_player/services/book/legado_js.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_state_store.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/txt_codec.dart';

/// 书源网络层：地址后可带 ,{选项JSON}（method/body/headers/charset），
/// 源 header + putLoginHeader 登录头注入，cookie 走
/// [LegadoStateStore] 按源落盘的罐（与 JS cookie.* 同一罐：
/// enabledCookieJar 的源自动收/带，JS 显式 set 的恒带）。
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

  static const _ua =
      'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36';

  /// 抓取并解码为文本。返回 (文本, 最终地址)。
  static Future<(String, String)> fetch(
    LegadoSource source,
    String urlWithOption, {
    String? referer,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    await _throttle(source);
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
    if (!headers.keys.any((k) => k.toLowerCase() == 'cookie')) {
      final cookie = LegadoStateStore.cookieForUrl(
        source.key,
        url,
        jarEnabled: source.cookieJar,
      );
      if (cookie.isNotEmpty) headers['Cookie'] = cookie;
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

    final resp = await _dio
        .request<List<int>>(
          url,
          data: method == 'GET' ? null : body,
          options: Options(
            method: method,
            headers: headers,
            responseType: ResponseType.bytes,
            sendTimeout: timeout,
            receiveTimeout: timeout,
          ),
        )
        .timeout(timeout + const Duration(seconds: 5));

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
  static Future<void> _throttle(LegadoSource source) async {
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
    await mine;
  }

  /// 切分地址尾部 ,{选项}（选项可为 JSON5 宽松写法）。
  static (String, Map<String, dynamic>) splitOption(String urlWithOption) {
    final s = urlWithOption.trim();
    final idx = s.indexOf(',{');
    if (idx < 0) return (s, const {});
    final optRaw = s.substring(idx + 1);
    final parsed = JsonUtils.parse(optRaw);
    if (parsed is Map) {
      return (s.substring(0, idx), Map<String, dynamic>.from(parsed));
    }
    return (s, const {});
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
