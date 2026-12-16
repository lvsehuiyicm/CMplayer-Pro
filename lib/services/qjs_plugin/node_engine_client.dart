import 'dart:async';
import 'dart:convert' show LineSplitter, base64Decode, jsonEncode, utf8;
import 'dart:io';
import 'dart:math' show Random;

import 'package:archive/archive.dart' show ZipDecoder;
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart' show compute, debugPrint;
import 'package:flutter/services.dart' show MethodChannel, rootBundle;
import 'package:path_provider/path_provider.dart';
import 'package:tvbox_core/tvbox_core.dart'
    show kCatRuntimeGlobalsScript, kCatSelectorGlobalsScript;

import 'package:ds_player/http/basic_auth_url.dart' show ConfigAuthStore;
import 'package:ds_player/models/t4/t4.dart' show T4Site;
import 'package:ds_player/services/binary_plugin/binary_plugin_manager.dart'
    show BinaryPluginManager;
import 'package:ds_player/services/log/log_bus.dart';
import 'package:ds_player/services/log/log_level.dart';
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart';
import 'package:ds_player/services/qjs_plugin/qjs_runner_pool.dart'
    show QjsRunnerPool, resolveQjsExtText;
import 'package:ds_player/services/site/local_source_limits.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';

/// Node 兜底引擎（xu 2026-12-09 定，2026-12-16 实施）：js 源默认
/// QuickJS；QuickJS 抛异常/超时/引擎起不来时自动换 Node 重跑，空
/// 结果不算失败不触发；Node 跑通一次的源记住（[NodeEngineChoice]），
/// 下次直接走 Node。路由在 QjsSpiderClient，本文件是 Node 侧客户端。
///
/// 进程形态：Node 进程内只能启动一次（node::Start），故独立 `:node`
/// 子进程常驻（NodeEngineService），主进程 Dart 经 127.0.0.1 TCP
/// JSON-lines 与桥接脚本（assets/node/spider_bridge.mjs）通信，首条
/// hello 带随机 token 鉴权。Kotlin 侧只管 bind 拉起/停止进程与
/// stdout/stderr 落日志，协议全在 Dart 与桥接脚本之间。
///
/// libnode.so（79MB）不进 jniLibs：随包 assets/node/node24.zip
/// （deflate 约 27MB，含 libnode.so + libdshengine.so 两个文件）
/// 首次需要时解压到 appSupport/node24/ 再 dlopen（targetSdk 28
/// 保留数据目录 dlopen 能力，市场 so 同先例）；libc++_shared.so
/// 复用 jniLibs 现有那份（已核对 libnode/libdshengine 需要的
/// C++ 符号它全部提供，不覆盖、不双份）。不用 binary 插件机制：
/// assets/plugins/*.zip 无自动安装调用方，兜底必须是自动的。
/// 取舍：APK 增约 27MB（jniLibs 方案 useLegacyPackaging 压缩存储
/// 同样增约 27MB，体积等价）；assets 方案 run 包/仓库只增 27MB
/// 而非 79MB 原始 so，且没触发过 Node 的用户不付 79MB 解压磁盘。

/// Node 引擎不可用（非 Android / so 解压失败 / 进程拉不起来 /
/// 冷却中）。与源自身报错区分：兜底路径上它不掩盖 QuickJS 原错误。
class NodeUnavailable implements Exception {
  const NodeUnavailable(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Node 进程在请求派出后死亡（socket 断/被杀）：请求是否执行过
/// 不可知，与派出前就不可用（[NodeUnavailable] 本体）区分——
/// 有副作用的 action/proxy 只有后者才允许换引擎重跑。
class NodeProcessDied extends NodeUnavailable {
  const NodeProcessDied(super.message);
}

/// 源未实现该方法（桥接明确回报 missing）：不是跑通、不是空结果，
/// 不记引擎记忆、不进失败冷却。
class NodeMissingMethod extends NodeCallException {
  const NodeMissingMethod(super.message);
}

/// Node 已跑起来但源调用失败（源 JS 抛错/超时/会话未开）。
class NodeCallException implements Exception {
  const NodeCallException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 引擎选择记忆：落 GStorage.site（[SiteBoxKey.nodeEngineSites]）。
/// 键 = `siteKey\n指纹`、值 = 指纹，指纹含 api + ext（审计修复：
/// 旧版键只有 siteKey、指纹只有 api——同名源跨接口互相覆盖记忆
/// 来回横跳，ext 变了仍按旧记忆直走 Node）。旧版 `siteKey -> api
/// 指纹` 条目仅在 ext 为空时认（ext 非空无法确认旧记忆对应哪份
/// ext，不认、重新证明），记住新条目时顺手删旧条目。
abstract final class NodeEngineChoice {
  static String fingerprintOf(String api, [String ext = '']) =>
      crypto.sha1.convert(utf8.encode('$api\u0000$ext')).toString();

  /// 源身份（记忆/冷却/会话共用）：key + api/ext 指纹，
  /// 同名源跨接口、ext 变更都算不同身份，互不串扰。
  static String identityOf(T4Site site) =>
      '${site.key}\n${fingerprintOf(site.api, site.ext)}';

  /// 纯判定（契约测试覆盖）：复合键命中，或 ext 为空时旧版
  /// `siteKey -> api 指纹` 条目命中。
  static bool matches(
      Map<dynamic, dynamic> table, String siteKey, String api,
      [String ext = '']) {
    final fp = fingerprintOf(api, ext);
    if (table['$siteKey\n$fp']?.toString() == fp) return true;
    if (ext.isEmpty &&
        table[siteKey]?.toString() ==
            crypto.sha1.convert(utf8.encode(api)).toString()) {
      return true;
    }
    return false;
  }

  static Map<dynamic, dynamic> _table() {
    try {
      final raw = GStorage.site.get(SiteBoxKey.nodeEngineSites);
      return raw is Map ? raw : const {};
    } catch (_) {
      // Hive 未初始化（测试/引擎进程）按未记住处理，不炸调用链
      return const {};
    }
  }

  static bool isRemembered(T4Site site) =>
      matches(_table(), site.key, site.api, site.ext);

  static void remember(T4Site site) {
    try {
      final table = Map<dynamic, dynamic>.from(_table());
      table.remove(site.key); // 旧版单键条目迁移后删除
      table[identityOf(site)] = fingerprintOf(site.api, site.ext);
      // 封顶防无限增长（源改 api/ext 留下的旧条目）：超限删最旧
      while (table.length > 256) {
        table.remove(table.keys.first);
      }
      GStorage.site.put(SiteBoxKey.nodeEngineSites, table);
    } catch (e) {
      debugPrint('[node] 引擎记忆写入失败: $e');
    }
  }

  static void forget(T4Site site) {
    try {
      final table = Map<dynamic, dynamic>.from(_table());
      final removed = table.remove(identityOf(site)) != null ||
          table.remove(site.key) != null;
      if (removed) {
        GStorage.site.put(SiteBoxKey.nodeEngineSites, table);
      }
    } catch (e) {
      debugPrint('[node] 引擎记忆清除失败: $e');
    }
  }
}

/// Node 源客户端：与 QjsRunnerPool/QjsIpcSession 六方法同构。
/// 会话在桥接进程内按 siteKey 常驻；本类只做 open 指纹缓存 +
/// 调用转发。请求在 _NodeEngineProcess 内全局串行排队（同步 req
/// 本就占满桥接事件循环），超时只从真正派出时计、杀进程不连坐
/// 排队中的请求（审计严重项）。
class NodeSpiderClient {
  NodeSpiderClient(this.site);
  final T4Site site;

  String get _identity => NodeEngineChoice.identityOf(site);

  /// 兜底失败冷却：聚合搜索/源检测会批量撞坏源，同一源 Node 刚
  /// 失败过 5 分钟内不再重试兜底（QuickJS 照常先跑），防每轮搜索
  /// 都付一次 Node open 成本。按身份（key+api/ext 指纹）记，
  /// 同名源跨接口不串冷却。已记住走 Node 的源不吃普通冷却，
  /// 但超时/进程死亡有短封锁（见 _blockedUntil）。
  static final _failedAt = <String, DateTime>{};
  static const _failCooldown = Duration(minutes: 5);

  /// 超时（源同步死循环/卡死）后的短封锁：记住走 Node 的源若
  /// 每次都重开重卡，串行队列会被它一源堵死连坐其它源；封锁期
  /// 内直接报不可用，路由回 QuickJS，过期再试。
  static final _blockedUntil = <String, DateTime>{};
  static const _timeoutBlock = Duration(seconds: 60);

  static bool inFailCooldown(String identity) {
    final at = _failedAt[identity];
    return at != null && DateTime.now().difference(at) < _failCooldown;
  }

  static bool _inTimeoutBlock(String identity) {
    final until = _blockedUntil[identity];
    return until != null && DateTime.now().isBefore(until);
  }

  static void _noteFailure(String identity, Object error) {
    if (error is NodeMissingMethod) return;
    _failedAt[identity] = DateTime.now();
    if (_failedAt.length > 512) {
      _failedAt.removeWhere(
          (_, at) => DateTime.now().difference(at) >= _failCooldown);
    }
    // 超时错误文案由 _NodeEngineProcess 统一生成（含「源执行超时」）；
    // 进程死亡同理短封锁，防死亡-重拉-再死亡的紧循环堵队列。
    if (error is NodeProcessDied ||
        (error is NodeCallException && error.message.contains('源执行超时'))) {
      _blockedUntil[identity] = DateTime.now().add(_timeoutBlock);
    }
  }

  /// 同身份并发 open 去重：聚合搜索同源多调用同时 open 只发一次。
  static final _opening = <String, Future<void>>{};

  Future<void> open() {
    if (_inTimeoutBlock(_identity)) {
      return Future.error(
          const NodeUnavailable('Node 该源刚超时/进程死亡，短封锁中'));
    }
    if (!NodeEngineChoice.isRemembered(site) && inFailCooldown(_identity)) {
      return Future.error(
          const NodeUnavailable('Node 兜底冷却中（该源刚失败过）'));
    }
    final existing = _opening[_identity];
    if (existing != null) return existing;
    final fut = _openGuarded();
    _opening[_identity] = fut;
    return fut.whenComplete(() {
      if (identical(_opening[_identity], fut)) _opening.remove(_identity);
    });
  }

  Future<void> _openGuarded() async {
    try {
      await _openInner();
    } on NodeProcessDied catch (e) {
      // open 途中进程死亡（空闲自退/被杀）：重开一次，不把
      // 「进程死亡无重试」留给调用方（审计中等项）。超时重置
      // 的死亡不重试（源 init 刚卡死，再开再卡堵队列）。
      if (e.message.contains('已停止')) {
        _noteFailure(_identity, e);
        rethrow;
      }
      _NodeEngineProcess.forgetOpened(site.key);
      await _openInner();
    } on NodeUnavailable {
      rethrow;
    } catch (e) {
      _noteFailure(_identity, e);
      rethrow;
    }
  }

  Future<void> _openInner() async {
    final fingerprint = _openFingerprint();
    if (_NodeEngineProcess.openedFingerprint(site.key) == fingerprint) {
      return;
    }
    final api = await QjsRunnerPool.resolveApi(site);
    final ext = await resolveQjsExtText(site);
    final manager = QjsPluginManager.instance;
    final cacheDir = await manager.cacheDirFor(site.key);
    final support = Directory(cacheDir).parent.parent.path;
    final config = <String, Object?>{
      'cacheDir': cacheDir,
      'proxyBaseUrl': await manager.proxyBaseFor(site.key),
      'assetLibDirs': await manager.assetLibDirs(),
      'headers': await manager.workerHeaders(),
      'authHost': ConfigAuthStore.host,
      'authHeader': ConfigAuthStore.header,
      'moduleCacheDir': '$support/js_cache/_node_modules',
      'json5Path': '$support/qjs_bundled/drpy2/json5.umd.js',
      'catSelectorScript': kCatSelectorGlobalsScript,
      'catRuntimeScript': kCatRuntimeGlobalsScript,
    };
    final generation = _NodeEngineProcess.generation;
    final result = await _NodeEngineProcess.request(
      {
        'cmd': 'open',
        'siteKey': site.key,
        'api': api,
        'ext': ext,
        'config': config,
      },
      method: 'init',
      limitOverride: LocalSourceLimits.spawnLimit,
    );
    _drainLogs(result);
    // 请求途中进程被重置过：这份会话已随旧进程消失，不记指纹，
    // 下次调用重新 open（旧版无条件记，拿着死会话指纹跳过 open）。
    if (_NodeEngineProcess.generation == generation) {
      _NodeEngineProcess.markOpened(site.key, fingerprint);
    }
  }

  /// open 指纹：api/ext/网关端口/验证记账任一变化都重开会话
  /// （与 :qjs 会话的代理基址漂移重建同口径）。
  String _openFingerprint() =>
      '${site.api}\n${site.ext}\n${LocalGatewayPort.value}\n'
      '${ConfigAuthStore.host}\n${ConfigAuthStore.header}';

  Future<String> _call(String method, List<Object?> args) async {
    try {
      return await _callOnce(method, args);
    } catch (e) {
      // 进程死亡/会话丢失（桥接 LRU 逐出、空闲自退后指纹残留）：
      // 读方法重开会话重试一次。action 不走这里（见 action()）。
      if (_isSessionLost(e)) {
        _NodeEngineProcess.forgetOpened(site.key);
        try {
          return await _callOnce(method, args);
        } catch (e2) {
          _noteFailure(_identity, e2);
          rethrow;
        }
      }
      _noteFailure(_identity, e);
      rethrow;
    }
  }

  bool _isSessionLost(Object e) {
    // 超时重置的 teardown 也是 NodeProcessDied（'已停止'）：
    // 源刚卡死被杀，立即重试只会再卡一轮堵队列，不重试，
    // 靠 _blockedUntil 短封锁后由路由回 QuickJS。
    if (e is NodeProcessDied && e.message.contains('已停止')) return false;
    return e is NodeProcessDied ||
        (e is NodeCallException && e.message.contains('源会话未打开'));
  }

  Future<String> _callOnce(String method, List<Object?> args) async {
    await open();
    final result = await _NodeEngineProcess.request(
      {
        'cmd': 'call',
        'siteKey': site.key,
        'method': method,
        'args': args,
      },
      method: method,
    );
    _drainLogs(result);
    if (result['missing'] == true) {
      throw NodeMissingMethod('源未实现 $method 方法');
    }
    return result['result']?.toString() ?? '';
  }

  Future<String> homeContent(bool filter) => _call('home', [filter]);

  Future<String> homeVideoContent() => _call('homeVod', const []);

  Future<String> categoryContent(
          String tid, String pg, bool filter, Map<String, String> extend) =>
      _call('category', [tid, pg, filter, extend]);

  Future<String> detailContent(List<String> ids) => _call('detail', [ids]);

  Future<String> searchContent(String key, bool quick, [String? pg]) =>
      _call('search', [key, quick, pg ?? '1']);

  Future<String> playerContent(String flag, String id) =>
      _call('play', [flag, id]);

  /// action 可能有副作用（登录/点击/提交）：进程死亡或超时后
  /// 是否执行过不可知，绝不自动重试（审计中等项）。
  Future<String?> action(String action) async {
    try {
      final r = await _callOnce('action', [action]);
      return r.isEmpty ? null : r;
    } catch (e) {
      _noteFailure(_identity, e);
      rethrow;
    }
  }

  /// 代理（与 QJS 同四元组 [status, contentType, body, headers]；
  /// 桥接侧已做 proxy1/proxy2 双协议归一，body base64 传输）。
  /// 同 action：不自动重试，防一次性 token 被重复消费。
  Future<List?> proxyLocal(Map<String, String> params) async {
    try {
      await open();
      final result = await _NodeEngineProcess.request(
        {'cmd': 'proxy', 'siteKey': site.key, 'params': params},
        method: 'proxy',
      );
      _drainLogs(result);
      if (result['missing'] == true) {
        throw const NodeMissingMethod('源未实现 proxy 方法');
      }
      final r = result['result'];
      if (r is! Map) return null;
      final bodyB64 = r['bodyBase64']?.toString() ?? '';
      return [
        (r['status'] as num?)?.toInt() ?? 200,
        r['contentType']?.toString() ?? 'application/octet-stream',
        bodyB64.isEmpty ? null : base64Decode(bodyB64),
        r['headers'] is Map ? r['headers'] : null,
      ];
    } catch (e) {
      _noteFailure(_identity, e);
      rethrow;
    }
  }

  void _drainLogs(Map<String, dynamic> result) {
    final logs = result['logs'];
    if (logs is! List) return;
    for (final line in logs) {
      try {
        LogBus.instance.log(LogLevel.info, 'node', '[${site.key}] $line');
      } catch (_) {}
    }
  }
}

/// :node 进程管理（单例状态）：解压 so/脚本 → MethodChannel bind
/// 拉起 → socket hello 轮询就绪 → JSON-lines 请求/响应配对。
///
/// 并发模型（审计修复）：全部请求经一条串行队列派出——桥接侧
/// 同步 req 本就占满事件循环，并发派出只会让排队时间计入各
/// 请求超时、一个超时杀进程连坐全部在途。串行后超时只从派出
/// 时计，杀进程时队列里未派出的请求不受影响、随后自动重拉
/// 进程继续。队列有上限，派出后有硬上限（无限制档也不无限挂）。
///
/// 代次（generation）：每次 shutdown/重置递增。排队/启动中的
/// 旧代次工作在派出前自检作废，不会在 shutdown 后把进程重新
/// 拉成孤儿；socket 回调按实例身份校验，旧 socket 的迟到
/// onDone 不误杀新连接。
abstract final class _NodeEngineProcess {
  static const _channel = MethodChannel('com.dsplayer/node_engine');
  static const _zipAsset = 'assets/node/node24.zip';
  static const _bridgeAsset = 'assets/node/spider_bridge.mjs';
  static const _hooksAsset = 'assets/node/spider_hooks.mjs';

  /// 排队上限：网关 proxy 洪泛时快速失败，不无限积压挂死。
  static const _maxQueued = 128;

  /// 派出后硬上限：无限制档（limit=null）也封顶，同步死循环
  /// 的源不能把串行队列永久堵死。
  static const _hardCap = Duration(minutes: 5);

  static Socket? _socket;
  // ignore: cancel_subscriptions —— 静态进程管理无 dispose，_teardown 里取消
  static StreamSubscription<String>? _sub;
  static Future<void>? _starting;
  static int _nextId = 0;
  static final _pending = <int, Completer<Map<String, dynamic>>>{};
  static final _opened = <String, String>{};
  static final _deathTimes = <DateTime>[];
  static DateTime? _cooldownUntil;
  static String? _extractedMarker;

  static int _generation = 0;
  static bool _permanentShutdown = false;
  static Future<void> _queueTail = Future<void>.value();
  static int _queued = 0;

  static int get generation => _generation;

  static String? openedFingerprint(String siteKey) => _opened[siteKey];

  static void markOpened(String siteKey, String fingerprint) =>
      _opened[siteKey] = fingerprint;

  static void forgetOpened(String siteKey) => _opened.remove(siteKey);

  /// 应用退出清算：通知桥接自退并解绑服务（桌面/未启动为 no-op）。
  /// [permanent] = 应用真退出：之后请求一律拒绝，不再把进程
  /// 拉回来成孤儿；超时重置走非 permanent，队列里后续请求
  /// 按新代次自动重拉。
  static Future<void> shutdown({bool permanent = false}) async {
    _generation++;
    if (permanent) _permanentShutdown = true;
    final socket = _socket;
    if (socket != null) {
      try {
        socket.write('${jsonEncode({'id': 0, 'cmd': 'shutdown'})}\n');
        await socket.flush().timeout(const Duration(seconds: 1));
      } catch (_) {}
    }
    _teardown(const NodeProcessDied('Node 引擎已停止'));
    try {
      await _channel.invokeMethod<Object?>('stop')
          .timeout(const Duration(seconds: 3));
    } catch (_) {}
  }

  static Future<Map<String, dynamic>> request(
    Map<String, Object?> msg, {
    required String method,
    Duration? limitOverride,
  }) {
    if (_permanentShutdown) {
      return Future.error(const NodeUnavailable('Node 引擎已随应用退出停止'));
    }
    if (_queued >= _maxQueued) {
      return Future.error(const NodeUnavailable('Node 请求队列已满，请稍后重试'));
    }
    final enqueuedAt = DateTime.now();
    _queued++;
    final run = _queueTail.then((_) => _requestInner(msg,
        method: method,
        limitOverride: limitOverride,
        enqueuedAt: enqueuedAt));
    // 队列尾吞掉错误，单个请求失败不毒化后续排队
    _queueTail = () async {
      try {
        await run;
      } catch (_) {}
    }();
    return run.whenComplete(() => _queued--);
  }

  static Future<Map<String, dynamic>> _requestInner(
    Map<String, Object?> msg, {
    required String method,
    required Duration? limitOverride,
    required DateTime enqueuedAt,
  }) async {
    // 排队太久的请求结果已无意义（搜索早已换词/页面已走），
    // 直接作废不派出，防队列尾部无限拖长
    if (DateTime.now().difference(enqueuedAt) >
        const Duration(minutes: 10)) {
      throw const NodeUnavailable('Node 请求排队超时，已作废');
    }
    // 排队期间发生超时重置（代次变化）不作废本请求：它还没
    // 派出，按新代次重拉进程继续——作废等于超时连坐排队者。
    // 只有应用退出（permanent）才作废排队请求。
    if (_permanentShutdown) {
      throw const NodeUnavailable('Node 引擎已随应用退出停止');
    }
    final dispatchGen = _generation;
    await _ensureStarted(dispatchGen);
    if (_permanentShutdown) {
      throw const NodeUnavailable('Node 引擎已随应用退出停止');
    }
    final socket = _socket;
    if (socket == null) throw const NodeUnavailable('Node 进程未就绪');
    final id = ++_nextId;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    try {
      socket.write('${jsonEncode({...msg, 'id': id})}\n');
      // 写不出去（半开连接）不能无限等响应：flush 限时，
      // 超时按进程死亡处理并回收连接。
      await socket.flush().timeout(const Duration(seconds: 5));
    } catch (e) {
      _pending.remove(id);
      _teardown(NodeProcessDied('Node 通道写入失败: $e'), only: socket);
      throw NodeProcessDied('Node 通道写入失败: $e');
    }
    final limit = limitOverride ??
        LocalSourceLimits.timeoutOf(method) ??
        _hardCap;
    try {
      return await completer.future.timeout(limit, onTimeout: () {
        // 同步 req 卡死时桥接事件循环被占，杀进程是唯一恢复
        // 手段（与 QJS 超时杀 worker 同语义）。串行队列保证
        // 此刻没有其它已派出的请求被连坐；身份校验防误杀
        // 已重建的新连接。
        debugPrint('[node] $method 超时，杀 :node 进程重建');
        if (identical(_socket, socket) && dispatchGen == _generation) {
          unawaited(shutdown());
        }
        throw NodeCallException(
            '源执行超时（${limit.inSeconds}s），已重置 Node 引擎');
      });
    } finally {
      _pending.remove(id);
    }
  }

  static Future<void> _ensureStarted(int gen) async {
    if (!Platform.isAndroid) {
      throw const NodeUnavailable('Node 兜底仅 Android（arm64 libnode）');
    }
    while (true) {
      if (_socket != null) return;
      if (gen != _generation || _permanentShutdown) {
        throw const NodeUnavailable('Node 引擎已重置，启动作废');
      }
      final cd = _cooldownUntil;
      if (cd != null && DateTime.now().isBefore(cd)) {
        final remain = cd.difference(DateTime.now()).inSeconds + 1;
        throw NodeUnavailable('Node 引擎连续启动失败，冷却中（剩 ${remain}s）');
      }
      final starting = _starting;
      if (starting != null) {
        try {
          await starting;
        } catch (_) {
          // 启动失败由发起方上报；等待方回到循环头重新判定
          // （可能进冷却、可能已被 shutdown 作废、可能重试）。
          if (_socket == null && gen == _generation && !_permanentShutdown) {
            // 避免与发起方同时抢着重拉造成双启动：让出发起方
            // 的错误语义，等待方直接报启动失败，下个请求再试。
            throw const NodeUnavailable('Node 进程启动失败');
          }
        }
        continue;
      }
      final fut = _startInner(gen);
      _starting = fut;
      try {
        await fut;
      } finally {
        if (identical(_starting, fut)) _starting = null;
      }
      return;
    }
  }

  static Future<void> _startInner(int gen, {bool retriedBadSo = false}) async {
    try {
      final extracted = await _ensureExtracted();
      _checkGeneration(gen);
      final port = await _pickPort();
      final token = _randomToken();
      // 错误文件按端口命名：旧进程迟到的失败写入不会被新一轮
      // 启动误读（旧版共用 node-error.txt 有此竞态）。
      final errorFile = File('${extracted.dir}/node-error-$port.txt');
      if (errorFile.existsSync()) errorFile.deleteSync();
      final reply = await _channel.invokeMethod<Object?>('ensure', {
        'libDir': extracted.dir,
        'scriptPath': extracted.scriptPath,
        'port': port,
        'token': token,
        'workDir': extracted.dir,
      }).timeout(const Duration(seconds: 10));
      _checkGeneration(gen);
      final m = JsonUtils.parseMap(reply?.toString() ?? '');
      if (m?['success'] != true) {
        throw NodeUnavailable(
            'Node 服务拉起失败: ${m?['error'] ?? reply ?? '无响应'}');
      }
      await _connectWithRetry(port, token, errorFile, gen);
      debugPrint('[node] engine up port=$port');
    } catch (e) {
      // shutdown 期间的启动作废：确保刚 bind 的进程被解绑，
      // 不留孤儿；作废不算启动失败、不进冷却计数。
      if (gen != _generation || _permanentShutdown) {
        _teardown(const NodeProcessDied('Node 启动已作废'));
        try {
          await _channel.invokeMethod<Object?>('stop')
              .timeout(const Duration(seconds: 3));
        } catch (_) {}
        throw const NodeUnavailable('Node 引擎已重置，启动作废');
      }
      // 坏 so 自愈：加载失败（截断/损坏/ABI）时清解压标记与
      // so 文件、重新解压再拉一次（旧版 marker 对上就永远
      // 拿坏 so 重试）。只重试一次，仍失败按启动失败冷却。
      if (!retriedBadSo && _looksLikeBadSo(e)) {
        debugPrint('[node] so 加载失败，清理解压后重试一次: $e');
        await _invalidateExtraction();
        return _startInner(gen, retriedBadSo: true);
      }
      _recordStartFailure();
      if (e is NodeUnavailable) rethrow;
      throw NodeUnavailable('Node 进程启动失败: $e');
    }
  }

  static void _checkGeneration(int gen) {
    if (gen != _generation || _permanentShutdown) {
      throw const NodeUnavailable('Node 引擎已重置，启动作废');
    }
  }

  static bool _looksLikeBadSo(Object e) {
    final t = '$e';
    return t.contains('UnsatisfiedLink') ||
        t.contains('dlopen') ||
        t.contains('libnode') ||
        t.contains('libdshengine') ||
        t.contains('stale node process');
  }

  static Future<void> _invalidateExtraction() async {
    _extractedMarker = null;
    try {
      final support = await getApplicationSupportDirectory();
      final dir = Directory('${support.path}/node24');
      for (final name in ['.node24-marker', 'libnode.so', 'libdshengine.so']) {
        final f = File('${dir.path}/$name');
        if (f.existsSync()) f.deleteSync();
      }
    } catch (_) {}
    // 先解绑坏进程，下一轮 ensure 才能拉新进程
    try {
      await _channel.invokeMethod<Object?>('stop')
          .timeout(const Duration(seconds: 3));
    } catch (_) {}
  }

  static void _recordStartFailure() {
    final now = DateTime.now();
    _deathTimes
      ..add(now)
      ..removeWhere((t) => now.difference(t) > const Duration(seconds: 60));
    if (_deathTimes.length >= 3) {
      _cooldownUntil = now.add(const Duration(seconds: 30));
      _deathTimes.clear();
      debugPrint('[node] 启动失败循环 → 冷却 30s');
    }
  }

  static Future<int> _pickPort() async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = server.port;
    await server.close();
    return port;
  }

  static String _randomToken() {
    final rnd = Random.secure();
    return List.generate(16, (_) => rnd.nextInt(256))
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
  }

  /// 轮询连接 + hello：bind 拉起是异步的，libnode 冷加载需数秒。
  /// 服务端写了错误文件（so 加载失败等）立即失败不等满超时。
  /// socket 是单订阅流：hello 与后续请求共用同一个 reader，
  /// 靠 pending 表按 id 配对（id 0 专留 hello），不能先听 hello
  /// 再换 reader 重听。
  static Future<void> _connectWithRetry(
      int port, String token, File errorFile, int gen) async {
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    Object? lastError;
    while (DateTime.now().isBefore(deadline)) {
      _checkGeneration(gen);
      if (errorFile.existsSync()) {
        final reason = errorFile.readAsStringSync().trim();
        if (reason.isNotEmpty) throw NodeUnavailable('Node 启动失败: $reason');
      }
      Socket? socket;
      try {
        socket = await Socket.connect(InternetAddress.loopbackIPv4, port,
            timeout: const Duration(seconds: 2));
        _checkGeneration(gen);
        _socket = socket;
        _attachReader(socket);
        final completer = Completer<Map<String, dynamic>>();
        _pending[0] = completer;
        socket.write(
            '${jsonEncode({'id': 0, 'cmd': 'hello', 'token': token})}\n');
        await socket.flush().timeout(const Duration(seconds: 3));
        await completer.future.timeout(const Duration(seconds: 3));
        return;
      } catch (e) {
        lastError = e;
        _pending.remove(0);
        if (socket != null) {
          _teardown(const NodeProcessDied('Node 连接重试中'), only: socket);
        }
        if (gen != _generation || _permanentShutdown) rethrow;
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    throw NodeUnavailable('Node 进程就绪超时: $lastError');
  }

  static void _attachReader(Socket socket) {
    _sub = socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
      (line) {
        if (!identical(_socket, socket)) return;
        if (line.trim().isEmpty) return;
        final m = JsonUtils.parseMap(line);
        final id = (m?['id'] as num?)?.toInt();
        if (m == null || id == null) return;
        final completer = _pending.remove(id);
        if (completer == null || completer.isCompleted) return;
        if (m['ok'] == true) {
          final result = m['result'];
          completer.complete(
              result is Map ? Map<String, dynamic>.from(result) : {});
        } else {
          completer.completeError(
              NodeCallException(m['error']?.toString() ?? 'Node 调用失败'));
        }
      },
      onError: (Object e) => _onSocketDead(socket, 'socket error: $e'),
      onDone: () => _onSocketDead(socket, 'socket closed'),
    );
  }

  static void _onSocketDead(Socket socket, String reason) {
    // 旧 socket 迟到的 onDone/onError 不得误杀已重建的新连接
    if (!identical(_socket, socket)) return;
    debugPrint('[node] engine died: $reason');
    _teardown(NodeProcessDied('Node 进程已退出（$reason），请重试'),
        only: socket);
  }

  static void _teardown(NodeUnavailable error, {Socket? only}) {
    if (only != null && !identical(_socket, only)) return;
    final sub = _sub;
    _sub = null;
    if (sub != null) unawaited(sub.cancel());
    _socket?.destroy();
    _socket = null;
    _opened.clear();
    for (final completer in _pending.values) {
      if (!completer.isCompleted) completer.completeError(error);
    }
    _pending.clear();
  }

  /// 首次使用解压：node24.zip（libnode.so + libdshengine.so）与
  /// 桥接脚本落 appSupport/node24/。marker = zip 指纹 + 两 so
  /// 长度，校验时连长度与 ELF 头一起查（截断/损坏的 so 不再
  /// 被 marker 放行）；解压在后台 isolate 跑，不冻 UI 主线程
  /// （旧版 ZipDecoder 同步解 79MB 在主线程）。so 先写临时名
  /// 再 rename，解压途中被杀不留半截 so 冒充完整。
  static Future<({String dir, String scriptPath})> _ensureExtracted() async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/node24');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final marker = File('${dir.path}/.node24-marker');
    final libNode = File('${dir.path}/libnode.so');
    final libEngine = File('${dir.path}/libdshengine.so');

    bool filesIntact(String markerText) {
      final parts = markerText.split(':');
      // marker 形：<zipLen>:<md5>:<libnodeLen>:<libengineLen>
      if (parts.length != 4) return false;
      final nodeLen = int.tryParse(parts[2]);
      final engineLen = int.tryParse(parts[3]);
      if (nodeLen == null || engineLen == null) return false;
      return _fileLooksLikeElf(libNode, nodeLen) &&
          _fileLooksLikeElf(libEngine, engineLen);
    }

    final cached = _extractedMarker;
    var intact = cached != null &&
        marker.existsSync() &&
        marker.readAsStringSync().trim() == cached &&
        filesIntact(cached);
    if (!intact) {
      final zipData = await rootBundle.load(_zipAsset);
      final zipBytes = zipData.buffer
          .asUint8List(zipData.offsetInBytes, zipData.lengthInBytes);
      final fingerprint = _zipFingerprint(zipBytes);
      final existing =
          marker.existsSync() ? marker.readAsStringSync().trim() : '';
      if (existing.startsWith('$fingerprint:') && filesIntact(existing)) {
        _extractedMarker = existing;
        intact = true;
      } else {
        final sizes = await compute(
            _extractNodeZip, (zipBytes: zipBytes, dirPath: dir.path));
        await BinaryPluginManager.ensureExecutable(libNode.path);
        await BinaryPluginManager.ensureExecutable(libEngine.path);
        final markerText = '$fingerprint:${sizes.$1}:${sizes.$2}';
        await marker.writeAsString(markerText, flush: true);
        _extractedMarker = markerText;
        debugPrint('[node] libnode 解压完成 ${dir.path}');
      }
    }
    for (final asset in [_bridgeAsset, _hooksAsset]) {
      final name = asset.split('/').last;
      final text = await rootBundle.loadString(asset);
      final file = File('${dir.path}/$name');
      if (!file.existsSync() || file.readAsStringSync() != text) {
        await file.writeAsString(text, flush: true);
      }
    }
    return (dir: dir.path, scriptPath: '${dir.path}/spider_bridge.mjs');
  }

  static bool _fileLooksLikeElf(File f, int expectedLen) {
    try {
      if (!f.existsSync() || f.lengthSync() != expectedLen) return false;
      final raf = f.openSync();
      try {
        final head = raf.readSync(4);
        return head.length == 4 &&
            head[0] == 0x7f &&
            head[1] == 0x45 && // E
            head[2] == 0x4c && // L
            head[3] == 0x46; // F
      } finally {
        raf.closeSync();
      }
    } catch (_) {
      return false;
    }
  }

  static String _zipFingerprint(List<int> bytes) {
    const sample = 1024 * 1024;
    final head = bytes.sublist(0, bytes.length < sample ? bytes.length : sample);
    final tail = bytes.length <= sample
        ? const <int>[]
        : bytes.sublist(bytes.length - sample);
    final digest = crypto.md5.convert([...head, ...tail]).toString();
    return '${bytes.length}:$digest';
  }
}

/// 后台 isolate 解压 node24.zip：返回 (libnode 长度, libdshengine
/// 长度)。写临时文件 + rename 原子落位；内容不完整抛错。
(int, int) _extractNodeZip(({List<int> zipBytes, String dirPath}) args) {
  final archive = ZipDecoder().decodeBytes(args.zipBytes);
  final sizes = <String, int>{};
  for (final entry in archive) {
    if (!entry.isFile) continue;
    final name = entry.name.split('/').last;
    if (name != 'libnode.so' && name != 'libdshengine.so') continue;
    final bytes = entry.content as List<int>;
    if (bytes.length < 4 ||
        bytes[0] != 0x7f ||
        bytes[1] != 0x45 ||
        bytes[2] != 0x4c ||
        bytes[3] != 0x46) {
      throw NodeUnavailable('node24.zip 内 $name 不是有效 ELF');
    }
    final tmp = File('${args.dirPath}/$name.tmp');
    tmp.writeAsBytesSync(bytes, flush: true);
    tmp.renameSync('${args.dirPath}/$name');
    sizes[name] = bytes.length;
  }
  if (sizes.length != 2) {
    throw NodeUnavailable('node24.zip 内容不完整（解出 ${sizes.length}/2 个 so）');
  }
  return (sizes['libnode.so']!, sizes['libdshengine.so']!);
}

/// 应用退出清算入口（AppShutdown 调用；未启动/桌面为 no-op）。
Future<void> shutdownNodeEngine() =>
    _NodeEngineProcess.shutdown(permanent: true);
