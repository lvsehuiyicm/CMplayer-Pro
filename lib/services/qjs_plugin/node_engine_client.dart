import 'dart:async';
import 'dart:convert' show LineSplitter, base64Decode, jsonEncode, utf8;
import 'dart:io';
import 'dart:math' show Random;

import 'package:archive/archive.dart' show ZipDecoder;
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart' show debugPrint;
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

/// Node 已跑起来但源调用失败（源 JS 抛错/超时/会话未开）。
class NodeCallException implements Exception {
  const NodeCallException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 引擎选择记忆：`Map<siteKey, api 指纹>` 落 GStorage.site
/// （[SiteBoxKey.nodeEngineSites]）。api 变更指纹失配自动失效，
/// 同名源跨接口 api 不同不串。
abstract final class NodeEngineChoice {
  static String fingerprintOf(String api) =>
      crypto.sha1.convert(utf8.encode(api)).toString();

  /// 纯判定（契约测试覆盖）：记忆表里该源指纹与当前 api 一致才算记住。
  static bool matches(Map<dynamic, dynamic> table, String siteKey, String api) =>
      table[siteKey]?.toString() == fingerprintOf(api);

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
      matches(_table(), site.key, site.api);

  static void remember(T4Site site) {
    try {
      final table = Map<dynamic, dynamic>.from(_table());
      table[site.key] = fingerprintOf(site.api);
      GStorage.site.put(SiteBoxKey.nodeEngineSites, table);
    } catch (e) {
      debugPrint('[node] 引擎记忆写入失败: $e');
    }
  }

  static void forget(T4Site site) {
    try {
      final table = Map<dynamic, dynamic>.from(_table());
      if (table.remove(site.key) != null) {
        GStorage.site.put(SiteBoxKey.nodeEngineSites, table);
      }
    } catch (e) {
      debugPrint('[node] 引擎记忆清除失败: $e');
    }
  }
}

/// Node 源客户端：与 QjsRunnerPool/QjsIpcSession 六方法同构。
/// 会话在桥接进程内按 siteKey 常驻；本类只做 open 指纹缓存 +
/// 调用转发 + 超时杀进程（Node 同步 req 卡死无中断手段，与 QJS
/// 超时杀 worker 同语义，杀的是整个 :node 进程）。
class NodeSpiderClient {
  NodeSpiderClient(this.site);
  final T4Site site;

  /// 兜底失败冷却：聚合搜索/源检测会批量撞坏源，同一源 Node 刚
  /// 失败过 5 分钟内不再重试兜底（QuickJS 照常先跑），防每轮搜索
  /// 都付一次 Node open 成本。已记住走 Node 的源不吃冷却。
  static final _failedAt = <String, DateTime>{};
  static const _failCooldown = Duration(minutes: 5);

  static bool inFailCooldown(String siteKey) {
    final at = _failedAt[siteKey];
    return at != null && DateTime.now().difference(at) < _failCooldown;
  }

  Future<void> open() async {
    if (!NodeEngineChoice.isRemembered(site) && inFailCooldown(site.key)) {
      throw const NodeUnavailable('Node 兜底冷却中（该源刚失败过）');
    }
    try {
      await _openInner();
    } on NodeUnavailable {
      rethrow;
    } catch (e) {
      _failedAt[site.key] = DateTime.now();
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
    _NodeEngineProcess.markOpened(site.key, fingerprint);
  }

  /// open 指纹：api/ext/网关端口/验证记账任一变化都重开会话
  /// （与 :qjs 会话的代理基址漂移重建同口径）。
  String _openFingerprint() =>
      '${site.api}\n${site.ext}\n${LocalGatewayPort.value}\n'
      '${ConfigAuthStore.host}\n${ConfigAuthStore.header}';

  Future<String> _call(String method, List<Object?> args) async {
    await open();
    try {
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
      return result['result']?.toString() ?? '';
    } on NodeUnavailable {
      rethrow;
    } catch (e) {
      _failedAt[site.key] = DateTime.now();
      rethrow;
    }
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

  Future<String?> action(String action) async {
    final r = await _call('action', [action]);
    return r.isEmpty ? null : r;
  }

  /// 代理（与 QJS 同四元组 [status, contentType, body, headers]；
  /// 桥接侧已做 proxy1/proxy2 双协议归一，body base64 传输）。
  Future<List?> proxyLocal(Map<String, String> params) async {
    await open();
    try {
      final result = await _NodeEngineProcess.request(
        {'cmd': 'proxy', 'siteKey': site.key, 'params': params},
        method: 'proxy',
      );
      _drainLogs(result);
      final r = result['result'];
      if (r is! Map) return null;
      final bodyB64 = r['bodyBase64']?.toString() ?? '';
      return [
        (r['status'] as num?)?.toInt() ?? 200,
        r['contentType']?.toString() ?? 'application/octet-stream',
        bodyB64.isEmpty ? null : base64Decode(bodyB64),
        r['headers'] is Map ? r['headers'] : null,
      ];
    } on NodeUnavailable {
      rethrow;
    } catch (e) {
      _failedAt[site.key] = DateTime.now();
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
/// 进程死亡（socket 断开）回收全部在途请求并清会话指纹，下次
/// 请求自动重拉。连续拉起失败进冷却，防崩溃循环反复付冷启动。
abstract final class _NodeEngineProcess {
  static const _channel = MethodChannel('com.dsplayer/node_engine');
  static const _zipAsset = 'assets/node/node24.zip';
  static const _bridgeAsset = 'assets/node/spider_bridge.mjs';
  static const _hooksAsset = 'assets/node/spider_hooks.mjs';

  static Socket? _socket;
  // ignore: cancel_subscriptions —— 静态进程管理无 dispose，_teardown 里取消
  static StreamSubscription<String>? _sub;
  static Future<void>? _starting;
  static int _nextId = 0;
  static final _pending = <int, Completer<Map<String, dynamic>>>{};
  static final _opened = <String, String>{};
  static final _deathTimes = <DateTime>[];
  static DateTime? _cooldownUntil;
  static String? _extractedFingerprint;

  static String? openedFingerprint(String siteKey) => _opened[siteKey];

  static void markOpened(String siteKey, String fingerprint) =>
      _opened[siteKey] = fingerprint;

  /// 应用退出清算：通知桥接自退并解绑服务（桌面/未启动为 no-op）。
  static Future<void> shutdown() async {
    final socket = _socket;
    if (socket != null) {
      try {
        socket.write('${jsonEncode({'id': 0, 'cmd': 'shutdown'})}\n');
        await socket.flush().timeout(const Duration(seconds: 1));
      } catch (_) {}
    }
    _teardown(const NodeUnavailable('Node 引擎已停止'));
    try {
      await _channel.invokeMethod<Object?>('stop');
    } catch (_) {}
  }

  static Future<Map<String, dynamic>> request(
    Map<String, Object?> msg, {
    required String method,
    Duration? limitOverride,
  }) async {
    await _ensureStarted();
    final socket = _socket;
    if (socket == null) throw const NodeUnavailable('Node 进程未就绪');
    final id = ++_nextId;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    try {
      socket.write('${jsonEncode({...msg, 'id': id})}\n');
    } catch (e) {
      _pending.remove(id);
      throw NodeUnavailable('Node 通道写入失败: $e');
    }
    try {
      return await LocalSourceLimits.run(
        completer.future,
        method,
        limitOverride: limitOverride,
        onTimeout: () {
          // 同步 req 卡死时桥接事件循环被占，后续请求全排队——
          // 杀进程是唯一恢复手段（与 QJS 超时杀 worker 同语义）
          debugPrint('[node] $method 超时，杀 :node 进程重建');
          unawaited(shutdown());
          throw NodeCallException(
              '源执行超时（${(limitOverride ?? LocalSourceLimits.timeoutOf(method))?.inSeconds}s），已重置 Node 引擎');
        },
      );
    } finally {
      _pending.remove(id);
    }
  }

  static Future<void> _ensureStarted() async {
    if (!Platform.isAndroid) {
      throw const NodeUnavailable('Node 兜底仅 Android（arm64 libnode）');
    }
    if (_socket != null) return;
    final cd = _cooldownUntil;
    if (cd != null && DateTime.now().isBefore(cd)) {
      throw NodeUnavailable(
          'Node 引擎连续启动失败，冷却中（剩 ${cd.difference(DateTime.now()).inSeconds + 1}s）');
    }
    final starting = _starting;
    if (starting != null) {
      await starting;
      if (_socket != null) return;
      throw const NodeUnavailable('Node 进程启动失败');
    }
    final fut = _startInner();
    _starting = fut;
    try {
      await fut;
    } finally {
      _starting = null;
    }
  }

  static Future<void> _startInner() async {
    try {
      final extracted = await _ensureExtracted();
      final errorFile = File('${extracted.dir}/node-error.txt');
      if (errorFile.existsSync()) errorFile.deleteSync();
      final port = await _pickPort();
      final token = _randomToken();
      final reply = await _channel.invokeMethod<Object?>('ensure', {
        'libDir': extracted.dir,
        'scriptPath': extracted.scriptPath,
        'port': port,
        'token': token,
        'workDir': extracted.dir,
      });
      final m = JsonUtils.parseMap(reply?.toString() ?? '');
      if (m?['success'] != true) {
        throw NodeUnavailable(
            'Node 服务拉起失败: ${m?['error'] ?? reply ?? '无响应'}');
      }
      await _connectWithRetry(port, token, errorFile);
      debugPrint('[node] engine up port=$port');
    } catch (e) {
      _recordStartFailure();
      if (e is NodeUnavailable) rethrow;
      throw NodeUnavailable('Node 进程启动失败: $e');
    }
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
  /// 服务端写了 node-error.txt（so 加载失败等）立即失败不等满超时。
  /// socket 是单订阅流：hello 与后续请求共用同一个 reader，
  /// 靠 pending 表按 id 配对（id 0 专留 hello），不能先听 hello
  /// 再换 reader 重听。
  static Future<void> _connectWithRetry(
      int port, String token, File errorFile) async {
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    Object? lastError;
    while (DateTime.now().isBefore(deadline)) {
      if (errorFile.existsSync()) {
        final reason = errorFile.readAsStringSync().trim();
        if (reason.isNotEmpty) throw NodeUnavailable('Node 启动失败: $reason');
      }
      try {
        final socket = await Socket.connect(InternetAddress.loopbackIPv4, port,
            timeout: const Duration(seconds: 2));
        _socket = socket;
        _attachReader(socket);
        final completer = Completer<Map<String, dynamic>>();
        _pending[0] = completer;
        socket.write(
            '${jsonEncode({'id': 0, 'cmd': 'hello', 'token': token})}\n');
        await completer.future.timeout(const Duration(seconds: 3));
        return;
      } catch (e) {
        lastError = e;
        _teardown(const NodeUnavailable('Node 连接重试中'));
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
      onError: (Object e) => _onSocketDead('socket error: $e'),
      onDone: () => _onSocketDead('socket closed'),
    );
  }

  static void _onSocketDead(String reason) {
    if (_socket == null) return;
    debugPrint('[node] engine died: $reason');
    _teardown(NodeUnavailable('Node 进程已退出（$reason），请重试'));
  }

  static void _teardown(NodeUnavailable error) {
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
  /// 桥接脚本落 appSupport/node24/。marker = zip 长度 + 首尾
  /// 采样 md5，随包更新自动重解压（与 drpy2/catlib 同款指纹思路，
  /// 采样避免每次全量 hash 27MB）。
  static Future<({String dir, String scriptPath})> _ensureExtracted() async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/node24');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final marker = File('${dir.path}/.node24-marker');
    final libNode = File('${dir.path}/libnode.so');
    final libEngine = File('${dir.path}/libdshengine.so');
    // 本进程已校验过指纹且文件齐全：免每次进程重拉都读 27MB asset
    final cached = _extractedFingerprint;
    final alreadyExtracted = cached != null &&
        marker.existsSync() &&
        marker.readAsStringSync().trim() == cached &&
        libNode.existsSync() &&
        libEngine.existsSync();
    if (!alreadyExtracted) {
      final zipData = await rootBundle.load(_zipAsset);
      final zipBytes = zipData.buffer
          .asUint8List(zipData.offsetInBytes, zipData.lengthInBytes);
      final fingerprint = _zipFingerprint(zipBytes);
      if (!marker.existsSync() ||
          marker.readAsStringSync().trim() != fingerprint ||
          !libNode.existsSync() ||
          !libEngine.existsSync()) {
        final archive = ZipDecoder().decodeBytes(zipBytes);
        var wrote = 0;
        for (final entry in archive) {
          if (!entry.isFile) continue;
          final name = entry.name.split('/').last;
          if (name != 'libnode.so' && name != 'libdshengine.so') continue;
          final bytes = entry.content as List<int>;
          await File('${dir.path}/$name').writeAsBytes(bytes, flush: true);
          await BinaryPluginManager.ensureExecutable('${dir.path}/$name');
          wrote++;
        }
        if (wrote != 2) {
          throw NodeUnavailable('node24.zip 内容不完整（解出 $wrote/2 个 so）');
        }
        marker.writeAsStringSync(fingerprint, flush: true);
        debugPrint('[node] libnode 解压完成 ${dir.path}');
      }
      _extractedFingerprint = fingerprint;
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

/// 应用退出清算入口（AppShutdown 调用；未启动/桌面为 no-op）。
Future<void> shutdownNodeEngine() => _NodeEngineProcess.shutdown();
