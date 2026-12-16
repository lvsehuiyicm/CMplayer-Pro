import 'dart:async' show TimeoutException, unawaited;
import 'dart:convert' show base64, utf8;

import 'package:crypto/crypto.dart' show md5;
import 'package:dio/dio.dart' show Dio, Options, ResponseType;
import 'package:ds_player/services/book/legado_js_prelude.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_rule.dart';
import 'package:ds_player/services/book/legado_state_store.dart';
import 'package:ds_player/services/book/legado_webview.dart';
import 'package:ds_player/services/qjs_plugin/qjs_runner_pool.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:flutter/services.dart' show rootBundle;

/// 书源 JS 段宿主：跑在现有 QuickJS eval 通道上（与洛雪音源同款
/// 一次 eval 一次请求）。垫片提供 legado 的 java.* 子集：
/// ajax/get/post/connect/head/ajaxAll（StrResponse，字符串用法兼容）、
/// base64/hex、md5/HMac/digest、AES/DES 对称加密、put/get 变量、
/// getString/getElements（字面量规则由 Dart 侧预求值注入）、
/// t2s/s2t/toNumChapter/randomUUID/androidId/UA/cookie、cache/login
/// （变量/cache/登录头/cookie 经 LegadoStateStore 按源落盘，
/// 与 legado_http 的 cookie 罐/登录头注入打通）、
/// JavaImporter/Packages 常用类（Cipher/SecretKeySpec/Base64/UUID/
/// LinkedHashMap/TextUtils/Build/ZipUtil/OkHttp 最小版）、
/// org.jsoup Jsoup.parse/connect 子集、result/baseUrl/key/page/
/// book/chapter/source。
/// 0.0.47 真 WebView：java.webView/startBrowserAwait 不再直连
/// 假装——同步脚本调不了 Dart 异步，走两遍重跑：垫片按调用
/// 序号查注入的 webCache，未命中抛标记，宿主真开 WebView/
/// 可见浏览器拿到结果追加进 webCache 后整段脚本重跑（最多
/// 4 次 Web 请求），每轮刷新 vars/cookie 快照，渲染收的
/// cookie 下一轮 cookie.getCookie 就能拿到。重跑会重复执行
/// 脚本副作用（ajax/put 等），源脚本一般幂等。
/// java.startBrowser/openVideoPlayer 只记录，脚本跑完后依次
/// 打开可见浏览器页，不阻塞结果返回。
abstract final class LegadoJs {
  static const _marker = '__LEGADO_RESULT__';
  static const _softTimeout = Duration(seconds: 40);
  static String? _cryptoJs;
  static String? _pakoJs;
  static final _remoteJsLib = <String, String>{};

  /// 构造可挂到 [RuleContext.jsEval] 的求值函数。
  /// [content] 为当前页原文（java.getString 预求值用）。
  static Future<Object?> Function(String, Object?, RuleContext) evaluator({
    required LegadoSource source,
    required Object? content,
  }) {
    return (js, result, ctx) => _eval(
          source: source,
          content: content,
          js: js,
          result: result,
          ctx: ctx,
        );
  }

  static Future<Object?> _eval({
    required LegadoSource source,
    required Object? content,
    required String js,
    required Object? result,
    required RuleContext ctx,
  }) async {
    // java.getString("规则") / java.getElements("规则") /
    // java.getElement("规则") 字面量预求值：同步 JS 里回调不了
    // Dart，先在 Dart 侧算好注入缓存表。三类结果分表存，
    // 同一规则既取字符串又取元素不互相冲掉。元素给 outerHtml，
    // 垫片包成带 select/text/attr/html/ownText 的元素对象。
    final ruleCache = <String, Object?>{};
    final elementsCache = <String, Object?>{};
    final stringListCache = <String, Object?>{};
    final ruleCall = RegExp(
      r'''java\.(getString|getElements|getElement|getStringList)\(\s*(?:"([^"]*)"|'([^']*)')''',
    );
    for (final m in ruleCall.allMatches(js)) {
      final rule = m.group(2) ?? m.group(3) ?? '';
      if (rule.isEmpty) continue;
      final kind = m.group(1)!;
      try {
        if (kind == 'getElements' || kind == 'getElement') {
          if (elementsCache.containsKey(rule)) continue;
          final els = await LegadoRule.getElements(content, rule, ctx);
          elementsCache[rule] = [
            for (final e in els) LegadoRule.elementToHtml(e),
          ];
        } else if (kind == 'getStringList') {
          if (stringListCache.containsKey(rule)) continue;
          stringListCache[rule] =
              await LegadoRule.getStringList(content, rule, ctx);
        } else {
          if (ruleCache.containsKey(rule)) continue;
          ruleCache[rule] =
              await LegadoRule.getString(content, rule, ctx);
        }
      } catch (_) {
        if (kind == 'getElements' || kind == 'getElement') {
          elementsCache[rule] = const [];
        } else if (kind == 'getStringList') {
          stringListCache[rule] = const [];
        } else {
          ruleCache[rule] = '';
        }
      }
    }

    final prefix = StringBuffer();
    // 加密组（0.0.36 补强）：CryptoJS 供 md5/HMac/digest/AES/DES/
    // Cipher 等垫片用，命中任一相关 API 即预置
    if (RegExp(
      r'CryptoJS|md5|HMac|digest|Cipher|SecretKey|createSymmetric|'
      r'aes|des|encrypt|decrypt|MessageDigest|Mac\.',
      caseSensitive: false,
    ).hasMatch('$js\n${source.jsLib}')) {
      _cryptoJs ??=
          await rootBundle.loadString('assets/qjs/catlib/crypto-js.js');
      prefix.writeln(_cryptoJs);
    }
    if ('$js\n${source.jsLib}'.contains('ZipUtil') ||
        js.contains('unGzip') ||
        js.contains('gzip')) {
      _pakoJs ??=
          await rootBundle.loadString('assets/qjs/catlib/pako.min.js');
      prefix.writeln(_pakoJs);
    }
    // 源自带脚本库 jsLib（31 源）：每次求值前注入，规则 JS 里
    // 调的库函数才有定义；远程地址形态拉一次缓存（样本全是内嵌）
    final lib = await _jsLibCode(source);
    // vars 规范表 = 按源落盘表：调用方传了临时表先并入（临时值优先），
    // 之后 ctx.vars 换成规范表，@put/java.put 写同一份跨阶段共享
    final storeVars = LegadoStateStore.varsFor(source.key);
    if (!identical(ctx.vars, storeVars)) {
      ctx.vars.forEach((k, v) => storeVars[k] = v);
      ctx.vars = storeVars;
    }

    // 两遍重跑循环：脚本调 java.webView/startBrowserAwait 时
    // 垫片查 webCache，未命中抛标记回来，宿主真开 WebView/
    // 浏览器执行后把结果按序号追加进 webCache 整段重跑。
    // 最多 4 次 Web 请求，防脚本死循环开浏览器。
    final webCache = <Map<String, Object?>>[];
    for (var round = 0; ; round++) {
      // 每轮刷新快照：上一轮渲染收的 cookie、脚本写的变量，
      // 这一轮注入时都要在场
      final sentVarKeys = storeVars.keys.toSet();
      final cookieSnapshot = LegadoStateStore.cookiesSnapshot(source.key);
      final inject = <String, Object?>{
        'result': result,
        'baseUrl': ctx.baseUrl,
        'vars': Map<String, String>.of(storeVars),
        'cookies': cookieSnapshot,
        'cookieJar': source.cookieJar,
        'ruleCache': ruleCache,
        'elementsCache': elementsCache,
        'stringListCache': stringListCache,
        'webCache': webCache,
        'sourceUrl': source.url,
        'sourceName': source.name,
        'sourceHeader': source.header,
        'sourceLoginUrl': source.loginUrl,
        ...ctx.jsVars,
      };
      final buf = StringBuffer(prefix.toString())
        ..writeln(
          'globalThis.__legadoInject = ${JsonUtils.encode(inject)};',
        )
        ..writeln(_prelude);
      if (lib.isNotEmpty) buf.writeln(lib);
      buf.writeln('globalThis.__legadoRun(${JsonUtils.encode(js)});');

      final Map? res;
      try {
        res = await QjsRunnerPool.instance
            .evalScript(buf.toString())
            .timeout(_softTimeout);
      } on TimeoutException {
        throw LegadoException('书源脚本执行超时');
      } on QjsException catch (e) {
        throw LegadoException('书源脚本失败：${e.message}');
      }
      final log = res?['log']?.toString() ?? '';
      Map<String, dynamic>? payload;
      for (final line in log.split('\n')) {
        final i = line.indexOf(_marker);
        if (i < 0) continue;
        payload = JsonUtils.parseMap(line.substring(i + _marker.length));
      }
      if (payload == null) {
        final err = res?['error']?.toString();
        throw LegadoException(
            err != null && err.isNotEmpty ? '书源脚本失败：$err' : '书源脚本无响应');
      }
      // java.put 的变量回写落盘表（含 cache.delete 的删除：
      // 只删本次注入时在场、返回时消失的键，并发求值新写的键
      // 不冲）。中间轮也要回写，重跑时变量不丢。
      final vars = payload['vars'];
      if (vars is Map) {
        final returned = <String, String>{
          for (final e in vars.entries)
            e.key.toString(): e.value?.toString() ?? '',
        };
        storeVars
          ..addAll(returned)
          ..removeWhere(
              (k, v) => sentVarKeys.contains(k) && !returned.containsKey(k));
      }
      final cookies = payload['cookies'];
      if (cookies is Map) {
        LegadoStateStore.applyCookiesFromJs(
          source.key,
          cookieSnapshot,
          Map<String, dynamic>.from(cookies),
        );
      }
      final webRequest = payload['webRequest'];
      if (webRequest is Map) {
        if (round >= 4) {
          throw LegadoException('书源脚本 WebView 请求过多，已停止');
        }
        final req = Map<String, dynamic>.from(webRequest);
        final entry = await _runWebRequest(source, req);
        final seq = (req['seq'] as num?)?.toInt() ?? webCache.length;
        if (seq < webCache.length) {
          // 脚本分支变了序号对不上：覆盖旧结果，以本次为准
          webCache[seq] = entry;
        } else {
          while (webCache.length < seq) {
            webCache.add(const {'body': '', 'url': ''});
          }
          webCache.add(entry);
        }
        continue;
      }
      if (payload['ok'] != true) {
        throw LegadoException(payload['error']?.toString() ?? '书源脚本失败');
      }
      // startBrowser/openVideoPlayer 记录的可见浏览器页：
      // 脚本正常跑完后依次打开，不阻塞结果返回（视频源靠
      // 它出播放页）。中间轮记录的不开，重跑那轮会重新记录。
      final opens = payload['openRequests'];
      if (opens is List && opens.isNotEmpty) {
        unawaited(_openRequestedBrowsers(source, opens));
      }
      return payload['result'];
    }
  }

  /// 执行一轮 Web 请求（垫片抛回的标记）：webView 走无头
  /// 渲染，browser 走可见浏览器页。返回缓存条目 body/url，
  /// 下一轮脚本按序号命中直接拿。
  static Future<Map<String, Object?>> _runWebRequest(
    LegadoSource source,
    Map<String, dynamic> req,
  ) async {
    final kind = req['kind']?.toString() ?? 'webView';
    final url = req['url']?.toString() ?? '';
    if (kind == 'browser') {
      String? body;
      try {
        body = await LegadoWebView.openBrowser(
          source,
          url,
          title: req['title']?.toString() ?? '',
        );
      } catch (_) {
        body = null;
      }
      if (body == null) {
        // 用户直接返回/没有导航上下文：回落无头渲染拿正文，
        // cookie 照样收进罐，脚本不至于整段失败
        try {
          final (text, finalUrl) =
              await LegadoWebView.render(source, url);
          return {'body': text, 'url': finalUrl};
        } catch (_) {
          return {'body': '', 'url': url};
        }
      }
      if (req['refetch'] == true) {
        // startBrowserAwait 第三个参数：过完验证再真加载一遍
        // 拿最新正文（浏览器页停留的可能还是验证中间页）
        try {
          final (text, finalUrl) =
              await LegadoWebView.render(source, url);
          if (text.isNotEmpty) return {'body': text, 'url': finalUrl};
        } catch (_) {
          // 重拉失败就用浏览器页的正文
        }
      }
      return {'body': body, 'url': url};
    }
    final html = req['html']?.toString();
    final script = req['js']?.toString();
    try {
      final (text, finalUrl) = await LegadoWebView.render(
        source,
        url,
        html: html == null || html.isEmpty ? null : html,
        js: script == null || script.isEmpty ? null : script,
      );
      return {'body': text, 'url': finalUrl};
    } catch (_) {
      // java.webView 脚本常自己判空（拿不到 cookie 就走别的
      // 路），渲染失败给空串而不是整段脚本失败
      return {'body': '', 'url': url};
    }
  }

  /// 依次打开脚本记录的可见浏览器页（startBrowser 去重已在
  /// 垫片做，这里再按地址兜一层）。
  static Future<void> _openRequestedBrowsers(
    LegadoSource source,
    List<dynamic> opens,
  ) async {
    final seen = <String>{};
    for (final item in opens) {
      if (item is! Map) continue;
      final url = item['url']?.toString() ?? '';
      if (!url.startsWith('http') || !seen.add(url)) continue;
      try {
        await LegadoWebView.openBrowser(
          source,
          url,
          title: item['title']?.toString() ?? '',
        );
      } catch (_) {
        // 打开失败不影响脚本结果，下一个照开
      }
    }
  }

  static Future<String> _jsLibCode(LegadoSource source) async {
    final raw = source.jsLib.trim();
    if (raw.isEmpty) return '';
    if (!raw.startsWith('http://') && !raw.startsWith('https://')) {
      return raw;
    }
    final cached = _remoteJsLib[raw];
    if (cached != null) return cached;
    try {
      final resp = await Dio().get<String>(
        raw,
        options: Options(
          responseType: ResponseType.plain,
          receiveTimeout: const Duration(seconds: 15),
        ),
      );
      final code = resp.data ?? '';
      _remoteJsLib[raw] = code;
      return code;
    } catch (_) {
      return '';
    }
  }

  /// header 是 JS / 带 {{ }} 时求值成请求头表（80 源签名头）。
  /// 普通 JSON/行式 header 返回 null，由网络层原样解析。
  static Future<Map<String, String>?> evalHeader(
    LegadoSource source,
  ) async {
    final raw = source.header.trim();
    final lower = raw.toLowerCase();
    final isJs = lower.startsWith('@js:') || raw.contains('<js>');
    if (!isJs && !raw.contains('{{')) return null;
    final ctx = RuleContext(
      baseUrl: source.url,
      vars: LegadoStateStore.varsFor(source.key),
    )..jsEval = evaluator(source: source, content: '');
    final text = (await LegadoRule.getString('', raw, ctx)).trim();
    if (text.isEmpty) return const {};
    final parsed = JsonUtils.parse(text);
    if (parsed is Map) {
      return {
        for (final e in parsed.entries)
          e.key.toString(): e.value?.toString() ?? '',
      };
    }
    final out = <String, String>{};
    for (final line in text.split(RegExp(r'[\n;]'))) {
      final i = line.indexOf(':');
      if (i > 0) {
        out[line.substring(0, i).trim()] = line.substring(i + 1).trim();
      }
    }
    return out;
  }

  /// Dart 侧 md5（java.md5Encode 的 JS 实现走 CryptoJS 时用不到，
  /// 保留给上层拼 URL 签名等场景）。
  static String md5Hex(String s) => md5.convert(utf8.encode(s)).toString();

  static String base64Encode(String s) => base64.encode(utf8.encode(s));

  static const _prelude = LegadoJsPrelude.text;
}
