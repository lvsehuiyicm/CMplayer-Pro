import 'dart:async' show Completer, TimeoutException, unawaited;

import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/services/music/lx_prelude.dart';
import 'package:ds_player/services/qjs_plugin/qjs_runner_pool.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:flutter/services.dart' show rootBundle;

/// LX 音源执行失败（源报错/初始化失败/超时/无结果）。
class LxException implements Exception {
  const LxException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 一次音源执行的产物：inited 声明 + handler 返回值（原样 JSON 值）。
class LxHostOutcome {
  const LxHostOutcome({
    required this.declared,
    required this.result,
    this.updateAlert,
  });

  final List<LxDeclaredSource> declared;
  final Object? result;
  final Map<String, dynamic>? updateAlert;
}

/// LX 音源宿主：把用户导入的音源 js 跑在现有 QuickJS eval 通道上。
///
/// 执行模型：[QjsRunnerPool.evalScriptIsolated] 独占 worker
/// 每次现场建/毁引擎，eval worker 已装 JsHostApi（同步 `_http`、
/// console、local、pako/JSON5 预置）。本宿主拼一段完整脚本：
/// [crypto-js（源用到 utils 时）] + lx 垫片（lx_prelude.dart）
/// + 源脚本原文 + 驱动尾巴，一次 eval 完成「初始化 + 一次请求」。
/// 不常驻引擎：源顶层状态不跨请求保留（LX 桌面/移动端是常驻的，
/// 依赖跨请求内存缓存的源会每次重新初始化——聚合类源本就每次
/// 拉 init.conf，样本实测形态可接受；换来零状态污染与崩溃隔离）。
///
/// 异步结果带出：evaluate 只返回同步完成值，但引擎在返回前排空
/// 微任务（_drainJobs），而 lx.request 底层是同步 _http，源侧
/// Promise 链全是微任务——驱动尾巴把结果 JSON 写进
/// `console.log('__LX_RESULT__...')`，eval worker 的 console 收集
/// 随响应 log 字段回来，本类解析标记行。源顶层未捕获的 Promise
/// 拒绝会让排空抛错、标记行可能缺失，此时以 eval error 上报。
///
/// 执行隔离（0.0.51 审计严重项）：走 pool 的隔离 eval——
/// 每次独占 worker isolate 真并行，超时/取消中断并销毁该
/// worker。旧单 worker 串行队列下竞速多源全挤一条队，
/// 25s 废弃任务仍逐个跑满，后续切歌/搜歌/歌词排队数分钟。
/// 并发上限 [_maxConcurrent] 防多路竞速同时起一堆 isolate；
/// 排队等待可被取消信号直接放弃，不占位。
abstract final class LxHost {
  static const _marker = '__LX_RESULT__';
  static String? _cryptoJs;

  static const _maxConcurrent = 4;
  static int _running = 0;
  static final _waiters = <Completer<bool>>[];

  /// 占一个执行位；[cancelSignal] 先到返回 false（放弃排队）。
  /// 释放时把位直接转交队首等待者（_running 不变）。
  static Future<bool> _acquire(Future<void>? cancelSignal) {
    if (_running < _maxConcurrent) {
      _running++;
      return Future.value(true);
    }
    final waiter = Completer<bool>();
    _waiters.add(waiter);
    if (cancelSignal != null) {
      unawaited(cancelSignal.then((_) {
        if (_waiters.remove(waiter) && !waiter.isCompleted) {
          waiter.complete(false);
        }
      }));
    }
    return waiter.future;
  }

  static void _release() {
    while (_waiters.isNotEmpty) {
      final next = _waiters.removeAt(0);
      if (!next.isCompleted) {
        next.complete(true);
        return;
      }
    }
    if (_running > 0) _running--;
  }

  /// 只初始化探活：跑源脚本等 inited，返回声明的平台能力。
  /// 导入时校验 + 刷新平台列表用。
  static Future<LxHostOutcome> probe({
    required String script,
    required Map<String, Object?> scriptInfo,
  }) =>
      _run(
        script: script,
        scriptInfo: scriptInfo,
        request: null,
        timeout: const Duration(seconds: 20),
      );

  /// 初始化 + 调用 handler 一次。
  /// [action] musicUrl/lyric/pic；[quality] 仅 musicUrl 用
  /// （info.type），lyric/pic 的 info 只有 musicInfo（LX 协议）。
  /// [timeout] 单次执行上限（竞速侧按候选数给）；[cancelSignal]
  /// 完成即放弃排队/中断在途 worker（竞速已出赢家时）。
  static Future<LxHostOutcome> request({
    required String script,
    required Map<String, Object?> scriptInfo,
    required String source,
    required String action,
    required Map<String, Object?> musicInfo,
    String? quality,
    Map<String, Object?> extraInfo = const {},
    Duration timeout = const Duration(seconds: 15),
    Future<void>? cancelSignal,
  }) =>
      _run(
        script: script,
        scriptInfo: scriptInfo,
        timeout: timeout,
        cancelSignal: cancelSignal,
        request: {
          'source': source,
          'action': action,
          'info': {
            'type': ?quality,
            'musicInfo': musicInfo,
            ...extraInfo,
          },
        },
      );

  static Future<LxHostOutcome> _run({
    required String script,
    required Map<String, Object?> scriptInfo,
    required Map<String, Object?>? request,
    required Duration timeout,
    Future<void>? cancelSignal,
  }) async {
    final buf = StringBuffer();
    // utils.crypto.md5/aesEncrypt 借 catlib crypto-js（execjs 桥同款
    // 预置方式）；只在源文本提到 utils/CryptoJS 时才拼，省求值成本
    if (script.contains('utils') || script.contains('CryptoJS')) {
      _cryptoJs ??=
          await rootBundle.loadString('assets/qjs/catlib/crypto-js.js');
      buf.writeln(_cryptoJs);
    }
    buf
      // jsonEncode 产物即合法 JS 字面量，源信息永不裸拼接
      ..writeln('globalThis.__lxScriptInfo = ${JsonUtils.encode(scriptInfo)};')
      ..writeln(lxPreludeJs)
      ..writeln(script)
      ..writeln(_driverJs(request));

    if (!await _acquire(cancelSignal)) {
      throw const LxException('音源执行已取消');
    }
    final Map? res;
    try {
      res = await QjsRunnerPool.instance.evalScriptIsolated(
        buf.toString(),
        timeout: timeout,
        cancelSignal: cancelSignal,
      );
    } on TimeoutException {
      throw LxException('音源执行超时（${timeout.inSeconds}s）');
    } on QjsException catch (e) {
      throw LxException(e.message);
    } finally {
      _release();
    }
    final log = res?['log']?.toString() ?? '';
    final payload = _extractPayload(log);
    if (payload == null) {
      final err = res?['error']?.toString();
      throw LxException(
          err != null && err.isNotEmpty ? '音源执行失败：$err' : '音源无响应');
    }
    final declared = _parseDeclared(payload['inited']);
    final update = payload['update'];
    if (payload['ok'] != true) {
      throw LxException(payload['error']?.toString() ?? '音源请求失败');
    }
    return LxHostOutcome(
      declared: declared,
      result: payload['result'],
      updateAlert: update is Map ? Map<String, dynamic>.from(update) : null,
    );
  }

  /// 驱动尾巴：等 inited（异步初始化的源先拉配置再 send；handler
  /// 已注册但 inited 未到时不等死——微任务轮询有上限，handler
  /// 在场即放行）→ 调 handler → 结果写标记行。
  static String _driverJs(Map<String, Object?>? request) {
    final reqJson = JsonUtils.encode(request);
    return '''
;(function () {
  var __req = $reqJson;
  var __done = false;
  function __out(obj) {
    if (__done) return;
    __done = true;
    try { console.log('$_marker' + JSON.stringify(obj)); } catch (e) {}
  }
  function __waitInited(ticks) {
    if (globalThis.__lx.inited || ticks <= 0) return Promise.resolve();
    if (__req && globalThis.__lx.handler && ticks < 4900) {
      return Promise.resolve();
    }
    return Promise.resolve().then(function () {
      return __waitInited(ticks - 1);
    });
  }
  Promise.resolve()
    .then(function () { return __waitInited(5000); })
    .then(function () {
      if (!__req) return null;
      var handler = globalThis.__lx.handler;
      if (typeof handler !== 'function') {
        throw new Error('音源未注册 request 处理器');
      }
      return handler(__req);
    })
    .then(function (result) {
      __out({
        ok: true,
        inited: globalThis.__lx.inited || null,
        update: globalThis.__lx.updateAlert || null,
        result: result === undefined ? null : result,
      });
    })
    .catch(function (e) {
      __out({
        ok: false,
        inited: globalThis.__lx.inited || null,
        update: globalThis.__lx.updateAlert || null,
        error: String((e && e.message) || e || '未知错误'),
      });
    });
})();
''';
  }

  static Map<String, dynamic>? _extractPayload(String log) {
    Map<String, dynamic>? found;
    for (final line in log.split('\n')) {
      final i = line.indexOf(_marker);
      if (i < 0) continue;
      final parsed = JsonUtils.parseMap(line.substring(i + _marker.length));
      if (parsed != null) found = parsed;
    }
    return found;
  }

  /// inited.sources → 声明列表。qualitys 两种形态：字符串数组
  /// （官方模板）或 {type,label} 对象数组（新版源）。
  static List<LxDeclaredSource> _parseDeclared(Object? inited) {
    if (inited is! Map) return const [];
    final sources = inited['sources'];
    if (sources is! Map) return const [];
    final out = <LxDeclaredSource>[];
    sources.forEach((k, v) {
      if (v is! Map) return;
      final qualitys = <String>[];
      final rawQ = v['qualitys'];
      if (rawQ is List) {
        for (final q in rawQ) {
          if (q is Map) {
            final t = q['type']?.toString() ?? '';
            if (t.isNotEmpty) qualitys.add(t);
          } else if (q != null) {
            qualitys.add(q.toString());
          }
        }
      }
      final actions = <String>[];
      final rawA = v['actions'];
      if (rawA is List) {
        actions.addAll(rawA.map((e) => e.toString()));
      }
      out.add(LxDeclaredSource(
        key: k.toString(),
        name: v['name']?.toString() ?? LxPlatform.nameOf(k.toString()),
        actions: actions,
        qualitys: qualitys,
      ));
    });
    return out;
  }
}
