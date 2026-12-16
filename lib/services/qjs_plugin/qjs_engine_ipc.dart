import 'dart:async';
import 'dart:convert' show jsonEncode;
import 'dart:io' show File, Platform;

import 'package:flutter/foundation.dart' show ValueNotifier, debugPrint;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:ds_player/models/t4/t4.dart' show T4Site;
import 'package:ds_player/http/basic_auth_url.dart' show ConfigAuthStore;
import 'package:ds_player/services/site/local_source_limits.dart';
import 'package:ds_player/services/log/log_bus.dart';
import 'package:ds_player/services/log/log_level.dart';
import 'package:ds_player/services/qjs_plugin/engine_log_drain.dart';
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart';
import 'package:ds_player/services/qjs_plugin/qjs_runner_pool.dart'
    show QjsRunnerPool, QjsException, resolveQjsExtText;
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/storage_pref.dart';

/// 主进程侧的 `:qjs` 引擎进程会话（docs/plugin/QJS-PROCESS-ISOLATION-DESIGN.md
/// §3.1/§3.4）。
///
/// Phase A：bind + bootstrap + ping 往返 + 引擎进程死亡感知（DeathRecipient
/// 经 Kotlin 桥回传）。Phase B 起由 [QjsIpcSession] 承接六方法。
///
/// 平台分叉：Android 走 IPC 会话；桌面（Windows）无 Service 进程模型，继续用
/// 现有 QjsRunnerPool（平台后端分叉的唯一表达点，同 `KernelId.platformDefault()`
/// 哲学，非兼容层）。
abstract final class QjsEngineIpc {
  /// 通道（会话层 QjsIpcSession 与主机共用；同一 MethodChannel 名）
  static const channel = MethodChannel('com.dsplayer/qjs_engine');
  static const _channel = channel;

  /// 引擎进程 pid（null = 未绑定/未就绪）
  static final pid = ValueNotifier<int?>(null);

  /// 引擎进程死亡计数（崩溃恢复链路诊断 + crash loop 防护的数据源）
  static final deathCount = ValueNotifier<int>(0);

  // ---- crash loop 防护（设计 §3.4.4）：60s 内 ≥3 次崩溃 → 冷却 30s，
  // 避免「某源一跑就崩」时无限重启拉锯（每次重启都要付引擎引导成本）。
  static final _deathTimes = <DateTime>[];
  static DateTime? _cooldownUntil;
  static const _crashWindow = Duration(seconds: 60);
  static const _crashLimit = 3;
  static const _cooldownPeriod = Duration(seconds: 30);

  /// 冷却剩余时长（null = 未在冷却）
  static Duration? get cooldownRemaining {
    final until = _cooldownUntil;
    if (until == null) return null;
    final left = until.difference(DateTime.now());
    if (left.isNegative) {
      _cooldownUntil = null;
      return null;
    }
    return left;
  }

  static void _recordDeath() {
    final now = DateTime.now();
    _deathTimes.add(now);
    _deathTimes.removeWhere((t) => now.difference(t) > _crashWindow);
    if (_deathTimes.length >= _crashLimit) {
      _cooldownUntil = now.add(_cooldownPeriod);
      _deathTimes.clear();
      debugPrint('[qjs-ipc] crash loop（${_crashWindow.inSeconds}s 内 '
          '≥$_crashLimit 次）→ 冷却 ${_cooldownPeriod.inSeconds}s');
    }
  }

  /// 测试/诊断：清空崩溃计数与冷却
  static void resetCrashGuard() {
    _deathTimes.clear();
    _cooldownUntil = null;
  }

  static bool _handlersInstalled = false;
  static Completer<void>? _bootstrapping;

  /// 死亡回调（会话层注册：回收在途调用 + 重绑）
  static final _deathListeners = <void Function()>[];

  static void addDeathListener(void Function() cb) => _deathListeners.add(cb);
  static void removeDeathListener(void Function() cb) =>
      _deathListeners.remove(cb);

  static void install() {
    if (_handlersInstalled) return;
    _handlersInstalled = true;
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'engineDied':
          deathCount.value++;
          debugPrint('[qjs-ipc] engine process died (death #${deathCount.value})');
          _recordDeath();
          pid.value = null;
          for (final cb in List.of(_deathListeners)) {
            try {
              cb();
            } catch (e) {
              debugPrint('[qjs-ipc] death listener error: $e');
            }
          }
        case 'engineReady':
          debugPrint('[qjs-ipc] engine bound');
      }
      return null;
    });
  }

  /// 懒绑定 + 引擎引导（幂等；并发调用合流）。
  /// [configJson] 携带 cacheDir/libPath 等宿主解析好的路径（引擎进程不调
  /// path_provider）。返回是否就绪。
  ///
  /// Kotlin 侧 bindService 是异步的且 MethodChannel 处理器在主线程（不能阻塞
  /// 等待），故首次 ping 会返回 bind failed——此处轮询重试直到就绪。
  /// bootstrap 配置（宿主解析，引擎进程无 path_provider/Hive）：cacheRoot +
  /// pool 并存容量（:qjs 读不到 Pref）。qjs 会话与 dr3 两路共用。
  static Future<String> bootstrapConfigJson() async => jsonEncode({
        'cacheRoot': await QjsPluginManager.instance.cacheRootPath(),
        'maxIdle': Pref.qjsEngineConcurrency,
      });

  static Future<bool> ensureStarted({required String configJson}) async {
    if (pid.value != null) return true;
    final cd = cooldownRemaining;
    if (cd != null) {
      debugPrint('[qjs-ipc] crash cooldown 中（剩 ${cd.inSeconds}s），拒绝拉起');
      return false;
    }
    if (_bootstrapping != null) {
      await _bootstrapping!.future;
      return pid.value != null;
    }
    final c = Completer<void>();
    _bootstrapping = c;
    try {
      Map<String, dynamic>? pong;
      for (var i = 0; i < 80; i++) {
        try {
          final raw = await channel.invokeMethod<Object?>('ping');
          final m = JsonUtils.parseMap(raw?.toString() ?? '');
          // 必须等到 Dart 侧宣告 ready（Kotlin 的 dartReady 标志）——只 ping
          // 通不代表 qjsMain 已注册好通道，此时发 openSession 会拿到
          // "engine not ready"（2026-09-20 实锤，表现为主进程无谓降级）
          if (m?['success'] == true && m?['ready'] == true) {
            pong = m;
            break;
          }
        } catch (e) {
          debugPrint('[qjs-ipc] ping attempt $i error: $e');
        }
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
      if (pong == null) {
        debugPrint('[qjs-ipc] engine ready timeout（Dart 侧未宣告就绪）');
        return false;
      }
      final p = (pong['pid'] as num?)?.toInt();
      final boot = await channel.invokeMethod<Object?>('bootstrap', configJson);
      final b = JsonUtils.parseMap(boot?.toString() ?? '');
      if (b?['success'] != true) {
        debugPrint('[qjs-ipc] bootstrap failed: $boot');
        return false;
      }
      pid.value = p;
      debugPrint('[qjs-ipc] engine up pid=$p');
      return true;
    } catch (e) {
      debugPrint('[qjs-ipc] ensureStarted error: $e');
      return false;
    } finally {
      c.complete();
      _bootstrapping = null;
    }
  }

  /// 健康检查（诊断/自动化用）
  static Future<Map<String, dynamic>?> ping() async {
    try {
      final raw = await channel.invokeMethod<Object?>('ping');
      return JsonUtils.parseMap(raw?.toString() ?? '');
    } catch (e) {
      debugPrint('[qjs-ipc] ping error: $e');
      return null;
    }
  }

  /// 进程退出（空闲释放/超时强杀语义，设计 §3.3）
  static Future<void> shutdown() async {
    try {
      await channel.invokeMethod<Object?>('shutdown');
    } catch (_) {}
    pid.value = null;
  }

  /// 自杀以验证崩溃恢复链路（debugCrash，DebugAutomation 用）
  static Future<void> crashForTest() async {
    try {
      await channel.invokeMethod<Object?>('crashForTest');
    } catch (_) {}
  }
}

/// 主进程侧会话层（进程隔离 Phase B）：与 [QjsRunnerPool] **接口同构**，
/// 内部把调用转发到 `:qjs` 进程（pool 在那边跑，执行层零改动）。
///
/// 平台分叉（设计 §二 平台边界）：Android 走本类（IPC）；桌面继续用
/// QjsRunnerPool（无 Service 进程模型，冻结条款）。消费点（QjsSpiderClient /
/// local_gateway / agent tool_executor）通过 [QjsBackend] 工厂取实例，
/// 不直接引用具体后端。
class QjsIpcSession {
  QjsIpcSession._();
  static final QjsIpcSession instance = QjsIpcSession._();

  /// agent eval 专用常数：eval 非「源接口」，不随本地源限速档位
  /// （2026-10-17）；源调用超时见 LocalSourceLimits 档位表
  static const _callTimeout = Duration(seconds: 60);

  /// 已开会话（siteKey → 最后一次使用的扩展参数，重连时重建用）
  final _sessions = <String, _SessionInfo>{};

  /// 在建中的 open（并发合流）：首页会并行调 home + homeVideo，两次 open
  /// 若各自发 AIDL，第二个会撞上引擎进程仍在 spawn 中而误判失败
  ///（2026-09-20 实锤：首开会话慢 ~16s，第二次调用报错触发无谓降级）
  final _opening = <String, Future<void>>{};

  /// 引擎进程死亡 → 在途调用回收 + 会话标记待重建（设计 §3.4）
  static bool _deathHooked = false;

  void _ensureDeathHook() {
    if (_deathHooked) return;
    _deathHooked = true;
    QjsEngineIpc.addDeathListener(() {
      for (final info in _sessions.values) {
        info.alive = false;
        for (final c in info.pending) {
          if (!c.isCompleted) {
            c.completeError(QjsException('QJS 引擎进程崩溃，已自动重启，请重试'));
          }
        }
        info.pending.clear();
      }
    });
  }

  Future<void> ensureStarted() async {
    _ensureDeathHook();
    final cd = QjsEngineIpc.cooldownRemaining;
    if (cd != null) {
      throw QjsException(
          'QJS 引擎连续崩溃，已暂停 ${cd.inSeconds + 1}s（防崩溃循环）');
    }
    // 引擎进程的 cacheRoot：宿主解析（引擎进程不调 path_provider）
    final ok = await QjsEngineIpc.ensureStarted(
      configJson: await QjsEngineIpc.bootstrapConfigJson(),
    );
    if (!ok) throw QjsException('QJS 引擎进程启动失败');
  }

  /// 开会话（宿主解析 spawn 配置 → 注入引擎进程）
  Future<void> open(T4Site site) async {
    try {
      await ensureStarted();
    } on QjsException catch (e) {
      // 引擎进程拉不起来 = IPC 基础设施不可用（非源错误）→ 调用方回落进程内
      throw QjsIpcUnavailable('$e');
    }
    final info = _sessions.putIfAbsent(site.key, _SessionInfo.new);
    if (info.alive) return;
    // 并发合流：同一 siteKey 的多个 open 复用同一 Future（首开慢时尤其关键）
    final pending = _opening[site.key];
    if (pending != null) return pending;
    final fut = _openInner(site, info);
    _opening[site.key] = fut;
    try {
      await fut;
    } finally {
      _opening.remove(site.key);
    }
  }

  Future<void> _openInner(T4Site site, _SessionInfo info) async {
    final cfg = await QjsRunnerPool.resolveSpawnConfig(site);
    final ext = await resolveQjsExtText(site);
    final openMsg = QjsEngineIpc.channel.invokeMethod<Object?>('openSession', {
      'siteKey': site.key,
      'api': cfg.api,
      'ext': ext,
      // ⚠️ AIDL 参数是 String：这里必须显式 jsonEncode（传 Map 会在 Kotlin
      // 侧 `as? String` 取成 null，配置静默丢失 → 引擎 dlopen 空路径，
      // 2026-09-20 实锤）
      'config': jsonEncode(cfg.toJson()),
      // 档位随会话创建注入（引擎侧 spawn/init 即同档；call/proxy 再刷）
      'limit': Pref.localSourceLimit,
    });
    // 会话创建（含引擎内 spawn+init）必须限时：此前无超时，引擎拉起挂住
    // 即整条源调用链永久转圈（同 qjs 池 starting 的历史实锤）；上限走
    // spawnLimit（性能/常规 60s、无限制 null）——冷建不随方法档缩
    final spawnLimit = LocalSourceLimits.spawnLimit;
    final raw = await (spawnLimit == null
        ? openMsg
        : openMsg.timeout(spawnLimit, onTimeout: () {
            throw QjsException(
                '源引擎初始化超时（${spawnLimit.inSeconds}s）');
          }));
    final m = JsonUtils.parseMap(raw?.toString() ?? '');
    if (m?['success'] != true) {
      final err = m?['error']?.toString() ?? '无详情';
      // 只有引擎环境问题（dlopen/ABI/通道未就绪）才判 IPC 不可用并回落；
      // 源自身 JS 错误（SyntaxError/ReferenceError 等）只判该源失败——
      // 此前一律回落：检测期一个坏源（cat.js 缺 Crypto 导出）即让本次运行
      // 全部 qjs 源回到主进程执行，随即 unwind SIGABRT 打死壳子（2026-10-15
      // 真机实锤，隔离整体失效）
      if (_isInfraError(err)) {
        throw QjsIpcUnavailable('引擎会话创建失败：$err');
      }
      throw QjsException('源初始化失败：$err');
    }
    info
      ..alive = true
      ..api = cfg.api
      ..ext = ext
      ..proxyBase = cfg.proxyBaseUrl
      ..authSnapshot = '${cfg.authHost}\n${cfg.authHeader}';
  }

  /// 引擎环境级错误特征（与源 JS 错误区分）：Kotlin 通道/绑定、dlopen 与
  /// 符号查找、引擎进程响应超时
  static bool _isInfraError(String e) {
    const marks = [
      'engine not ready', 'bind failed', 'main thread unreachable',
      'engine response timeout', 'notImplemented', 'no result',
      'dlopen', 'lookup symbol', 'Failed to load dynamic library',
      'e_machine',
    ];
    return marks.any(e.contains);
  }

  /// 代理基址漂移检查（2026-10-15 真机实锤央视频cat 直链 `proxy?...` 无网关
  /// 前缀）：spawn 配置在 open 时一次性解析注入 :qjs，而启动期会话常早于
  /// 网关起来（端口 null → proxyBaseUrl 空串），getProxy 拼出相对地址且
  /// 之后 runner 重建也沿用旧注入值。进程内路径每次 spawn 现取所以不受影响。
  /// 基址与当前网关不一致即关会话重建（下次 open 重新解析配置）。
  Future<void> _reopenIfProxyStale(T4Site site) async {
    final info = _sessions[site.key];
    if (info == null || !info.alive) return;
    final now = LocalGatewayPort.proxyBase(site.key) ?? '';
    // 3.0.3：验证记账漂移同款处理——换接口后旧会话带着旧验证，
    // cat 类 js 源下载主模块会被 WebDAV 401 打回（trace_14 实锤）
    final authNow = '${ConfigAuthStore.host}\n${ConfigAuthStore.header}';
    if (info.proxyBase == now && info.authSnapshot == authNow) return;
    debugPrint('[qjs-ipc] ${site.key} 代理基址/验证变更，重建会话');
    info.alive = false;
    // 必须等关会话完成再 open：Kotlin 侧 callPool 并发执行，不等则
    // closeSession 可能晚于新 openSession 到达，把新会话配置删掉
    try {
      await QjsEngineIpc.channel
          .invokeMethod<Object?>('closeSession', {'siteKey': site.key});
    } catch (_) {}
  }

  Future<T> call<T>(
    T4Site site,
    String method,
    List<Object?> args,
    T Function(String) parse,
  ) async {
    await _reopenIfProxyStale(site);
    await open(site);
    final info = _sessions[site.key]!;
    try {
      final raw = await LocalSourceLimits.run(
        QjsEngineIpc.channel.invokeMethod<Object?>('call', {
          'siteKey': site.key,
          'method': method,
          'args': jsonEncode(args),
          // open 时已预取的内容形态 ext（:qjs 侧无 dio，不能收 http 形态）
          'ext': info.ext,
          // 本地源限速档位随每次调用注入（:qjs 无 Hive/Pref，引擎进程内
          // 池的内层超时须与宿主实时同档，2026-10-17）
          'limit': Pref.localSourceLimit,
        }),
        method,
      );
      // 大响应解析降载（PERF B1-2）：>256KB 进 isolate，主 isolate 免长任务
      final decoded = await JsonUtils.parseLarge(raw?.toString() ?? '');
      final m = decoded is Map ? Map<String, dynamic>.from(decoded) : null;
      // 诊断日志捎带（2.2.35）：引擎进程的 `[http]` 行随 call 响应回来——
      // 成功失败都先写进主进程悬浮日志（LogBus，INFO 级，tag qjs），再走
      // 原有成功/失败分支。
      for (final line in extractQjsLogs(m)) {
        try {
          LogBus.instance.log(LogLevel.info, 'qjs', line);
        } catch (_) {}
      }
      if (m?['success'] != true) {
        throw QjsException(m?['error']?.toString() ?? '调用失败');
      }
      return parse(m!['result']?.toString() ?? '');
    } on TimeoutException {
      // 只重置超时的这一个源（2026-10-15 真机实锤）：此前杀整个 :qjs 进程，
      // 同时在跑的其他源全部陪葬判失败（检测期一个慢源连坐一批）。引擎
      // 进程内 pool 对该源走「中断 → destroy → 兜底杀」安全链（见
      // QjsRunnerPool._killEntry），下次调用 open 重建会话
      _resetSession(site.key, info);
      throw QjsException(
          '源执行超时（${LocalSourceLimits.timeoutOf(method)?.inSeconds}s），已重置该源引擎');
    }
  }

  /// 单源会话重置：标记待重建 + 引擎进程侧关会话（杀该源 worker）。
  void _resetSession(String key, _SessionInfo info) {
    info.alive = false;
    unawaited(QjsEngineIpc.channel
        .invokeMethod<Object?>('closeSession', {'siteKey': key})
        .catchError((Object _) => null));
  }

  /// 六方法（与 pool 同构）
  Future<String> homeContent(T4Site s, bool filter) =>
      call(s, 'home', [filter], (r) => r);

  Future<String> homeVideoContent(T4Site s) =>
      call(s, 'homeVideo', const [], (r) => r);

  Future<String> categoryContent(T4Site s, String tid, String pg,
          bool filter, Map<String, String> extend) =>
      call(s, 'category', [tid, pg, filter, extend], (r) => r);

  Future<String> detailContent(T4Site s, List<String> ids) =>
      call(s, 'detail', [ids], (r) => r);

  Future<String> searchContent(T4Site s, String key, bool quick,
          [String? pg]) =>
      call(s, 'search', [key, quick, pg], (r) => r);

  Future<String> playerContent(T4Site s, String flag, String id) =>
      call(s, 'play', [flag, id], (r) => r);

  /// 源内动作（action 档位；可空结果）
  Future<String?> action(T4Site s, String action) =>
      call(s, 'action', [action], (r) => r);

  /// 大载荷代理（Phase C）：引擎进程落槽文件 → 主进程读回字节
  Future<List?> proxyLocal(T4Site s, Map<String, String> params) async {
    await _reopenIfProxyStale(s);
    await open(s);
    final raw = await LocalSourceLimits.run(
      QjsEngineIpc.channel.invokeMethod<Object?>('proxy', {
        'siteKey': s.key,
        // 同 openSession：AIDL 是 String 通道，Map 必须序列化
        'request': jsonEncode(params),
        // 档位注入同 call（引擎进程内池超时同档）
        'limit': Pref.localSourceLimit,
      }),
      'proxy',
    );
    final m = JsonUtils.parseMap(raw?.toString() ?? '');
    if (m?['success'] != true) {
      throw QjsException(m?['error']?.toString() ?? 'proxy 失败');
    }
    final path = m!['path']?.toString() ?? '';
    List<int> bytes = const [];
    try {
      bytes = await File(path).readAsBytes();
      await File(path).delete(); // 读完即删（槽文件不累积）
    } catch (e) {
      debugPrint('[qjs-ipc] proxy slot read failed: $e');
    }
    final headers = m['headers'];
    return [
      m['status'],
      m['contentType'],
      bytes.isEmpty ? null : bytes,
      headers is Map ? headers : null,
    ];
  }

  /// agent eval：并入同一引擎进程（Phase C 简化路径——复用 pool 的 eval；
  /// 引擎进程内 pool 的 eval worker 与源 worker 互斥逻辑原样生效）
  Future<Map?> evalScript(String code) async {
    await ensureStarted();
    final raw = await QjsEngineIpc.channel.invokeMethod<Object?>('eval', {'code': code})
        .timeout(_callTimeout);
    final m = JsonUtils.parseMap(raw?.toString() ?? '');
    if (m?['success'] != true) {
      throw QjsException(m?['error']?.toString() ?? 'eval 失败');
    }
    return JsonUtils.parseMap(m!['result']?.toString() ?? '');
  }

  void unload(String key) {
    final info = _sessions.remove(key);
    if (info == null) return;
    unawaited(QjsEngineIpc.channel.invokeMethod<Object?>('closeSession', {'siteKey': key}));
  }

  Future<void> killAllForEval() async {
    for (final k in _sessions.keys.toList()) {
      unload(k);
    }
  }
}

class _SessionInfo {
  bool alive = false;
  String api = '';
  String ext = '';

  /// open 时注入 :qjs 的代理基址（漂移检测用，见 _reopenIfProxyStale）
  String proxyBase = '';

  /// open 时注入 :qjs 的验证快照（3.0.3，漂移检测用）
  String authSnapshot = '';
  final pending = <Completer<void>>[];
}

/// IPC 基础设施不可用（引擎进程拉不起来 / 会话创建失败 / ABI 不匹配）——
/// 与「源自身报错」区分：前者应回落进程内执行保证源可用，后者照常上抛。
class QjsIpcUnavailable implements Exception {
  QjsIpcUnavailable(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 后端工厂（设计 §二 平台边界的唯一表达点，同 `KernelId.platformDefault()`
/// 哲学）：Android = IPC 会话（进程隔离）；桌面 = 进程内 pool（冻结条款）。
///
/// **回落语义**：IPC 基础设施不可用时（模拟器 ABI 不匹配、引擎起不来等）
/// 一次性标记 [ipcUnavailable]，后续全部走进程内 pool —— 隔离是「尽力而为」，
/// 源可用性是硬要求（2026-09-20 用户实测「模拟器上 dr2 源怎么都跑不通」）。
/// 进程级标记不持久化：下次启动重试 IPC。**引擎进程崩溃不走此路径**（那是
/// 隔离要处理的场景，由 crash loop 防护 + 自动重绑处理，不降级）。
abstract final class QjsBackend {
  /// IPC 隔离的**灰度开关**（Pref，默认 false）。
  ///
  /// 2026-09-20 实锤：Phase B 在雷电（arm64 转译）上开启后，引擎进程首次
  /// spawn 期间（~16s）宿主侧出现 UI 冻结并最终重启——**默认关闭**，等真机
  /// 验证稳定后再默认启用。开启方式：设置页/DebugAutomation（qjsipc on），
  /// 或后续版本收敛。
  ///
  /// 关闭时行为 = 改造前（进程内 pool），零风险。
  static bool get ipcEnabled => Pref.qjsIpcEnabled;

  /// 桌面无 Service 进程模型（冻结条款）恒 false；Android 且灰度开关开才走 IPC
  static bool get useIpc => Platform.isAndroid && ipcEnabled;

  /// IPC 已判定不可用（进程级，本次运行不再尝试）
  static bool ipcUnavailable = false;

  /// 判定 IPC 不可用并记日志（幂等）
  static void markIpcUnavailable(String reason) {
    if (ipcUnavailable) return;
    ipcUnavailable = true;
    debugPrint('[qjs] IPC 不可用，本次运行回落进程内执行：$reason');
  }

  static QjsIpcSession? get ipc => useIpc ? QjsIpcSession.instance : null;
}
