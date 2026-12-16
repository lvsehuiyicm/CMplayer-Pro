import 'dart:async' show TimeoutException;
import 'dart:convert' show base64, utf8;

import 'package:crypto/crypto.dart' show md5;
import 'package:dio/dio.dart' show Dio, Options, ResponseType;
import 'package:ds_player/services/book/legado_js_prelude.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_rule.dart';
import 'package:ds_player/services/book/legado_state_store.dart';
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
/// org.jsoup Jsoup.parse/connect 子集、startBrowser/webView 最小版、
/// result/baseUrl/key/page/book/chapter/source。
/// 0.0.36 补强救高级 JS 源（如番茄）；真登录/验证码仍做不到，
/// startBrowser 只直连拉取不假装登录态。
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

    final buf = StringBuffer();
    // 加密组（0.0.36 补强）：CryptoJS 供 md5/HMac/digest/AES/DES/
    // Cipher 等垫片用，命中任一相关 API 即预置
    if (RegExp(
      r'CryptoJS|md5|HMac|digest|Cipher|SecretKey|createSymmetric|'
      r'aes|des|encrypt|decrypt|MessageDigest|Mac\.',
      caseSensitive: false,
    ).hasMatch('$js\n${source.jsLib}')) {
      _cryptoJs ??=
          await rootBundle.loadString('assets/qjs/catlib/crypto-js.js');
      buf.writeln(_cryptoJs);
    }
    if ('$js\n${source.jsLib}'.contains('ZipUtil') ||
        js.contains('unGzip') ||
        js.contains('gzip')) {
      _pakoJs ??=
          await rootBundle.loadString('assets/qjs/catlib/pako.min.js');
      buf.writeln(_pakoJs);
    }
    // vars 规范表 = 按源落盘表：调用方传了临时表先并入（临时值优先），
    // 之后 ctx.vars 换成规范表，@put/java.put 写同一份跨阶段共享
    final storeVars = LegadoStateStore.varsFor(source.key);
    if (!identical(ctx.vars, storeVars)) {
      ctx.vars.forEach((k, v) => storeVars[k] = v);
      ctx.vars = storeVars;
    }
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
      'sourceUrl': source.url,
      'sourceName': source.name,
      'sourceHeader': source.header,
      'sourceLoginUrl': source.loginUrl,
      ...ctx.jsVars,
    };
    buf
      ..writeln('globalThis.__legadoInject = ${JsonUtils.encode(inject)};')
      ..writeln(_prelude);
    // 源自带脚本库 jsLib（31 源）：每次求值前注入，规则 JS 里
    // 调的库函数才有定义；远程地址形态拉一次缓存（样本全是内嵌）
    final lib = await _jsLibCode(source);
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
    // 只删本次注入时在场、返回时消失的键，并发求值新写的键不冲）
    final vars = payload['vars'];
    if (vars is Map) {
      final returned = <String, String>{
        for (final e in vars.entries)
          e.key.toString(): e.value?.toString() ?? '',
      };
      returned.forEach((k, v) => storeVars[k] = v);
      for (final k in sentVarKeys) {
        if (!returned.containsKey(k)) storeVars.remove(k);
      }
    }
    final cookies = payload['cookies'];
    if (cookies is Map) {
      LegadoStateStore.applyCookiesFromJs(
        source.key,
        cookieSnapshot,
        Map<String, dynamic>.from(cookies),
      );
    }
    if (payload['ok'] != true) {
      throw LegadoException(payload['error']?.toString() ?? '书源脚本失败');
    }
    return payload['result'];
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
