import 'dart:async' show TimeoutException, unawaited;
import 'dart:convert' show base64, utf8;

import 'package:crypto/crypto.dart' show md5;
import 'package:dio/dio.dart' show CancelToken, Dio, Options, ResponseType;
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
/// 打开可见浏览器页，不阻塞结果返回；记录经
/// [evaluator] 的 onOpenRequests 回传调用方（正文层据此
/// 知道播放页已打开，不再二次打开/误报失败）。
/// [evaluator] 的 interactive=false 是批量抑制开关：校验/
/// 搜书/换源/补封面等批量入口传 false，startBrowser 不弹
/// 可见浏览器、startBrowserAwait 回落无头渲染，只有点
/// 详情/章节这类用户单点动作才弹；isCancelled 在推页前
/// 复查，调用方已退出/取消的排队打开直接丢弃。
abstract final class LegadoJs {
  static const _marker = '__LEGADO_RESULT__';

  /// 真 Web 请求（无头渲染/可见浏览器）单次求值上限：超过
  /// 的请求给空正文让脚本自己判空继续，不再整段抛错把
  /// 前面已拿到的结果一起打死（第 5 次请求旧行为）。
  static const _maxRealWebRequests = 4;

  /// 重跑轮次硬上限：防脚本死循环调 webView 无限重跑
  /// （含指纹一直对不上的非确定性脚本），到顶才抛错。
  static const _maxRounds = 64;

  /// 可见浏览器全局短时去重窗口：同一源同一地址窗口内
  /// 只真打开一次（多段规则/多页正文重复 startBrowser、
  /// 正文层与详情页各开一次都只弹一页）。
  static const _openDedupWindow = Duration(seconds: 10);
  static final _recentOpens = <String, DateTime>{};
  static String? _cryptoJs;
  static String? _pakoJs;
  static final _remoteJsLib = <String, String>{};

  /// 构造可挂到 [RuleContext.jsEval] 的求值函数。
  /// [content] 为当前页原文（java.getString 预求值用）。
  /// [interactive] false 时抑制可见浏览器（批量入口用）；
  /// [isCancelled] 推页前复查；[onOpenRequests] 回传脚本
  /// 记录的 startBrowser/openVideoPlayer 打开请求，每项
  /// {url, title, headers, opened}，opened=false 表示被
  /// 批量抑制/取消没真打开。headerEval 是 header 求值
  /// 自身的内部标记（防递归求 header、永不弹浏览器）。
  static Future<Object?> Function(String, Object?, RuleContext) evaluator({
    required LegadoSource source,
    required Object? content,
    bool interactive = true,
    bool Function()? isCancelled,
    LegadoWebViewCancelToken? cancelToken,
    void Function(List<Map<String, Object?>> opens)? onOpenRequests,
    bool headerEval = false,
    Duration timeout = const Duration(seconds: 60),
  }) {
    return (js, result, ctx) => _eval(
          source: source,
          content: content,
          js: js,
          result: result,
          ctx: ctx,
          interactive: interactive && !headerEval,
          isCancelled: isCancelled,
          cancelToken: cancelToken,
          onOpenRequests: onOpenRequests,
          headerEval: headerEval,
          timeout: timeout,
        );
  }

  static Future<Object?> _eval({
    required LegadoSource source,
    required Object? content,
    required String js,
    required Object? result,
    required RuleContext ctx,
    required bool interactive,
    required bool Function()? isCancelled,
    required LegadoWebViewCancelToken? cancelToken,
    required void Function(List<Map<String, Object?>> opens)?
        onOpenRequests,
    required bool headerEval,
    required Duration timeout,
  }) async {
    bool cancelled() =>
        (cancelToken?.isCancelled ?? false) ||
        (isCancelled?.call() ?? false);
    if (cancelled()) throw LegadoException('已取消');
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
    final lib = await _jsLibCode(source, cancelToken: cancelToken);
    // vars 规范表 = 按源落盘表：调用方传了临时表先并入（临时值优先），
    // 之后 ctx.vars 换成规范表，@put/java.put 写同一份跨阶段共享
    final storeVars = LegadoStateStore.varsFor(source.key);
    if (!identical(ctx.vars, storeVars)) {
      ctx.vars.forEach((k, v) => storeVars[k] = v);
      ctx.vars = storeVars;
    }

    // JS 形态源 header（签名头）：脚本里有网络出口时先求值
    // 成表注入，垫片 httpRaw 垫底合并；静态 header 垫片
    // 自己解析，不在这里重复。header 求值自身跳过防递归。
    Map<String, String>? evaluatedHeaders;
    if (!headerEval &&
        RegExp(
          r'ajax|connect|webView|startBrowser|openVideoPlayer|'
          r'importScript|Jsoup|OkHttp|\.get\(|\.post\(|\.head\(',
        ).hasMatch('$js\n$lib')) {
      try {
        evaluatedHeaders = await evalHeader(
          source,
          cancelToken: cancelToken,
          isCancelled: isCancelled,
        );
      } catch (_) {
        evaluatedHeaders = null;
      }
    }

    // 两遍重跑循环：脚本调 java.webView/startBrowserAwait 时
    // 垫片查 webCache（序号+指纹都对上才命中），未命中抛
    // 标记回来，宿主真开 WebView/浏览器执行后把结果按序号
    // 追加进 webCache 整段重跑。真请求最多 4 次，超出的
    // 给空正文降级不整段抛错；轮次硬上限防死循环重跑。
    final webCache = <Map<String, Object?>>[];
    var realWebRequests = 0;
    for (var round = 0; ; round++) {
      if (cancelled()) throw LegadoException('已取消');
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
        'sourceHeaders': ?evaluatedHeaders,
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
        if (cancelToken != null) {
          // 可取消路径走隔离 worker：取消/超时真中断+
          // 销毁该 worker，不再占共享单 worker 队列跑满
          // 60s 堵住后续源（审计严重项：JS 取消不真取消）
          res = await QjsRunnerPool.instance.evalScriptIsolated(
            buf.toString(),
            timeout: timeout,
            cancelSignal: cancelToken.onCancel,
          );
        } else {
          res = await QjsRunnerPool.instance.evalScript(buf.toString());
        }
      } on TimeoutException {
        throw LegadoException('书源脚本执行超时');
      } on QjsException catch (e) {
        if (cancelled()) throw LegadoException('已取消');
        throw LegadoException('书源脚本失败：${e.message}');
      }
      // 求值期间被取消：结果与副作用（vars/cookie 回写、
      // 打开浏览器）全部丢弃，不回写已退出调用方的状态
      if (cancelled()) throw LegadoException('已取消');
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
        if (round >= _maxRounds) {
          throw LegadoException('书源脚本 WebView 请求过多，已停止');
        }
        final req = Map<String, dynamic>.from(webRequest);
        final seq = (req['seq'] as num?)?.toInt() ?? webCache.length;
        final Map<String, Object?> entry;
        if (realWebRequests >= _maxRealWebRequests) {
          // 第 5 次起降级：空正文回填（指纹照记，重跑命中
          // 不再抛标记），脚本自己判空走别的路，前面已拿到
          // 的结果不陪葬
          entry = {
            'body': '',
            'url': req['url']?.toString() ?? '',
            'fp': req['fp']?.toString() ?? '',
          };
        } else {
          realWebRequests++;
          entry = await _runWebRequest(
            source,
            req,
            baseUrl: ctx.baseUrl,
            interactive: interactive,
            isCancelled: isCancelled,
            cancelToken: cancelToken,
          );
          entry['fp'] = req['fp']?.toString() ?? '';
        }
        if (seq < webCache.length) {
          // 指纹对不上/脚本分支变了：覆盖旧结果，以本次为准
          webCache[seq] = entry;
        } else {
          while (webCache.length < seq) {
            webCache.add(const {'body': '', 'url': '', 'fp': ''});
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
      // 批量抑制（interactive=false）或调用方已取消时不弹，
      // 但照样经 onOpenRequests 回传，调用方知道脚本想开
      // 播放页（校验判据/正文空不报失败靠它）。
      final opens = payload['openRequests'];
      if (opens is List && opens.isNotEmpty) {
        final willOpen = interactive && !cancelled();
        final normalized = <Map<String, Object?>>[
          for (final item in opens)
            if (item is Map &&
                (item['url']?.toString() ?? '').startsWith('http'))
              {
                'url': item['url'].toString(),
                'title': item['title']?.toString() ?? '',
                'headers': item['headers'],
                'opened': willOpen,
              },
        ];
        if (normalized.isNotEmpty) {
          onOpenRequests?.call(normalized);
          if (willOpen) {
            unawaited(_openRequestedBrowsers(
              source,
              normalized,
              isCancelled: isCancelled,
              cancelToken: cancelToken,
            ));
          }
        }
      }
      return payload['result'];
    }
  }

  /// 剥地址尾部 ,{选项} 后缀并按 baseUrl 补全相对地址
  /// （垫片已做一遍，这里兜脚本拼地址/旧缓存形态）。
  /// 返回 (裸地址, 选项表)。
  static (String, Map<String, dynamic>) _bareUrl(
    LegadoSource source,
    String raw,
    String baseUrl,
  ) {
    var url = raw.trim();
    var option = const <String, dynamic>{};
    final idx = url.indexOf(',{');
    if (idx >= 0) {
      final parsed = JsonUtils.parse(url.substring(idx + 1));
      if (parsed is Map) {
        option = Map<String, dynamic>.from(parsed);
        url = url.substring(0, idx);
      }
    }
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      final base = baseUrl.isNotEmpty ? baseUrl : source.url;
      url = LegadoRule.resolveUrl(
        base.endsWith('/') || base.contains('://') && base.split('/').length > 3
            ? base
            : '$base/',
        url,
      );
    }
    return (url, option);
  }

  static Map<String, String> _headerMap(Object? raw) => {
        if (raw is Map)
          for (final e in raw.entries)
            e.key.toString(): e.value?.toString() ?? '',
      };

  /// Web 请求请求头：源 header（JS 形态求值、静态解析）
  /// 垫底、登录头次之、地址选项/脚本显式头优先、cookie
  /// 罐兜底，与 legado_http fetch 同口径。以前 webView/
  /// 浏览器回落渲染裸奔无头，防盗链/登录态源直接被挡。
  static Future<Map<String, String>> _requestHeaders(
    LegadoSource source,
    String url,
    Map<String, String> extra, {
    LegadoWebViewCancelToken? cancelToken,
  }) async {
    Map<String, String> sourceHeaders;
    try {
      sourceHeaders =
          await evalHeader(source, cancelToken: cancelToken) ??
              _staticHeaders(source);
    } catch (_) {
      if (cancelToken?.isCancelled ?? false) rethrow;
      sourceHeaders = _staticHeaders(source);
    }
    final related =
        LegadoStateStore.hostRelatedToSource(source.url, url);
    final headers = <String, String>{
      for (final e in sourceHeaders.entries)
        if (related ||
            !const {'cookie', 'authorization'}
                .contains(e.key.toLowerCase()))
          e.key: e.value,
      ...LegadoStateStore.loginHeadersForUrl(
        source.key,
        source.url,
        url,
      ),
      ...extra,
    };
    final cookie = LegadoStateStore.cookieForUrl(
      source.key,
      url,
      jarEnabled: source.cookieJar,
    );
    if (cookie.isNotEmpty) {
      String? staticKey;
      for (final k in headers.keys) {
        if (k.toLowerCase() == 'cookie') staticKey = k;
      }
      final merged = LegadoStateStore.mergeCookieHeader(
        staticKey == null ? '' : headers[staticKey]!,
        cookie,
      );
      if (staticKey != null && staticKey != 'Cookie') {
        headers.remove(staticKey);
      }
      headers['Cookie'] = merged;
    }
    return headers;
  }

  static Map<String, String> _staticHeaders(LegadoSource source) {
    final raw = source.header.trim();
    if (raw.isEmpty) return const {};
    final parsed = JsonUtils.parse(raw);
    if (parsed is Map) {
      return {
        for (final e in parsed.entries)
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

  /// 显式 Cookie 头种进罐：可见浏览器页加载只认 cookie
  /// 罐，脚本地址选项里带的 Cookie 不种就丢了。
  static void _seedCookieHeader(
    LegadoSource source,
    String url,
    Map<String, String> headers,
  ) {
    for (final e in headers.entries) {
      if (e.key.toLowerCase() == 'cookie' && e.value.isNotEmpty) {
        LegadoStateStore.setCookie(source.key, url, e.value);
      }
    }
  }

  /// 打开可见浏览器页（全局短时去重）：同源同地址窗口内
  /// 已打开过返回 false 不再弹，调用方据此跳过二次打开；
  /// [isCancelled] 推页前复查，取消了不弹。详情页自己开
  /// 播放页也走这里，与脚本 startBrowser 共用去重表。
  static Future<bool> openBrowserOnce(
    LegadoSource source,
    String rawUrl, {
    String title = '',
    Map<String, String> headers = const {},
    bool Function()? isCancelled,
    LegadoWebViewCancelToken? cancelToken,
    String baseUrl = '',
  }) async {
    final (url, option) = _bareUrl(source, rawUrl, baseUrl);
    if (!url.startsWith('http')) return false;
    if ((cancelToken?.isCancelled ?? false) ||
        (isCancelled?.call() ?? false)) {
      return false;
    }
    final key = '${source.key}|$url';
    final now = DateTime.now();
    _recentOpens.removeWhere(
        (_, t) => now.difference(t) > _openDedupWindow);
    if (_recentOpens.containsKey(key)) return false;
    _recentOpens[key] = now;
    _seedCookieHeader(source, url, {
      ..._headerMap(option['headers']),
      ...headers,
    });
    try {
      await LegadoWebView.openBrowser(
        source,
        url,
        title: title,
        cancelToken: cancelToken,
      );
      return true;
    } catch (_) {
      _recentOpens.remove(key);
      return false;
    }
  }

  /// 执行一轮 Web 请求（垫片抛回的标记）：webView 走无头
  /// 渲染，browser 走可见浏览器页。返回缓存条目 body/url，
  /// 下一轮脚本按序号+指纹命中直接拿。批量抑制/已取消时
  /// browser 不弹页，直接回落无头渲染（带头/带 webJs）。
  static Future<Map<String, Object?>> _runWebRequest(
    LegadoSource source,
    Map<String, dynamic> req, {
    required String baseUrl,
    required bool interactive,
    required bool Function()? isCancelled,
    required LegadoWebViewCancelToken? cancelToken,
  }) async {
    bool cancelled() =>
        (cancelToken?.isCancelled ?? false) ||
        (isCancelled?.call() ?? false);
    final kind = req['kind']?.toString() ?? 'webView';
    final (url, option) =
        _bareUrl(source, req['url']?.toString() ?? '', baseUrl);
    final extraHeaders = <String, String>{
      ..._headerMap(option['headers']),
      ..._headerMap(req['headers']),
    };
    final script = req['js']?.toString() ??
        (option['webJs'] ?? option['js'])?.toString();
    Future<Map<String, Object?>> renderFallback() async {
      if (cancelled()) return {'body': '', 'url': url};
      try {
        final (text, finalUrl) = await LegadoWebView.render(
          source,
          url,
          js: script == null || script.isEmpty ? null : script,
          headers: await _requestHeaders(source, url, extraHeaders,
              cancelToken: cancelToken),
          cancelToken: cancelToken,
        );
        return {'body': text, 'url': finalUrl};
      } catch (_) {
        return {'body': '', 'url': url};
      }
    }

    if (kind == 'browser') {
      if (!interactive || cancelled()) {
        // 批量校验/搜书/换源/补封面逐个弹浏览器会把用户
        // 拦死，抑制后无头渲染拿正文，cookie 照样收进罐
        return renderFallback();
      }
      _seedCookieHeader(source, url, extraHeaders);
      // 记进全局去重表：随后脚本/详情页再 startBrowser
      // 同一地址不重复弹
      _recentOpens['${source.key}|$url'] = DateTime.now();
      String? body;
      try {
        body = await LegadoWebView.openBrowser(
          source,
          url,
          title: req['title']?.toString() ?? '',
          cancelToken: cancelToken,
        );
      } catch (_) {
        body = null;
      }
      if (body == null) {
        // 用户直接返回/没有导航上下文：回落无头渲染拿正文，
        // 脚本不至于整段失败
        return renderFallback();
      }
      if (req['refetch'] == true) {
        // startBrowserAwait 第三个参数：过完验证再真加载一遍
        // 拿最新正文（浏览器页停留的可能还是验证中间页）
        final refetched = await renderFallback();
        if ((refetched['body']?.toString() ?? '').isNotEmpty) {
          return refetched;
        }
      }
      return {'body': body, 'url': url};
    }
    final html = req['html']?.toString();
    try {
      final (text, finalUrl) = await LegadoWebView.render(
        source,
        url,
        html: html == null || html.isEmpty ? null : html,
        js: script == null || script.isEmpty ? null : script,
        headers: await _requestHeaders(source, url, extraHeaders,
              cancelToken: cancelToken),
        cancelToken: cancelToken,
      );
      return {'body': text, 'url': finalUrl};
    } catch (_) {
      // java.webView 脚本常自己判空（拿不到 cookie 就走别的
      // 路），渲染失败给空串而不是整段脚本失败
      return {'body': '', 'url': url};
    }
  }

  /// 依次打开脚本记录的可见浏览器页：单次求值内垫片已
  /// 去重，这里走全局短时去重再兜一层，推每一页前复查
  /// 取消（排队期间用户已退出就不再弹）。
  static Future<void> _openRequestedBrowsers(
    LegadoSource source,
    List<Map<String, Object?>> opens, {
    required bool Function()? isCancelled,
    required LegadoWebViewCancelToken? cancelToken,
  }) async {
    for (final item in opens) {
      if ((cancelToken?.isCancelled ?? false) ||
          (isCancelled?.call() ?? false)) {
        return;
      }
      await openBrowserOnce(
        source,
        item['url']?.toString() ?? '',
        title: item['title']?.toString() ?? '',
        headers: _headerMap(item['headers']),
        isCancelled: isCancelled,
        cancelToken: cancelToken,
      );
    }
  }

  static Future<String> _jsLibCode(
    LegadoSource source, {
    LegadoWebViewCancelToken? cancelToken,
  }) async {
    final raw = source.jsLib.trim();
    if (raw.isEmpty) return '';
    if (!raw.startsWith('http://') && !raw.startsWith('https://')) {
      return raw;
    }
    final cached = _remoteJsLib[raw];
    if (cached != null) return cached;
    try {
      final dioCancel = CancelToken();
      if (cancelToken != null) {
        unawaited(cancelToken.onCancel.then((_) {
          if (!dioCancel.isCancelled) dioCancel.cancel('cancelled');
        }));
      }
      final resp = await Dio().get<String>(
        raw,
        cancelToken: dioCancel,
        options: Options(
          responseType: ResponseType.plain,
          receiveTimeout: const Duration(seconds: 15),
        ),
      );
      final code = resp.data ?? '';
      // 远程 jsLib 大小上限：异常大响应不进内存/不缓存
      if (code.length > 2 * 1024 * 1024) return '';
      _remoteJsLib[raw] = code;
      return code;
    } catch (_) {
      return '';
    }
  }

  /// header 是 JS / 带 {{ }} 时求值成请求头表（80 源签名头）。
  /// 普通 JSON/行式 header 返回 null，由网络层原样解析。
  static Future<Map<String, String>?> evalHeader(
    LegadoSource source, {
    LegadoWebViewCancelToken? cancelToken,
    bool Function()? isCancelled,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final raw = source.header.trim();
    final lower = raw.toLowerCase();
    final isJs = lower.startsWith('@js:') || raw.contains('<js>');
    if (!isJs && !raw.contains('{{')) return null;
    final ctx = RuleContext(
      baseUrl: source.url,
      vars: LegadoStateStore.varsFor(source.key),
    )..jsEval = evaluator(
        source: source,
        content: '',
        // header 求值是网络层内部动作，永不弹可见浏览器，
        // 批量 fetch 也不会被 header 脚本逐个拦
        interactive: false,
        headerEval: true,
        cancelToken: cancelToken,
        isCancelled: isCancelled,
        timeout: timeout,
      );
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
