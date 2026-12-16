import 'dart:async';
import 'dart:convert' show jsonEncode;
import 'dart:isolate' show RawReceivePort;

import 'package:flutter/foundation.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart' show SmartDialog;

import 'package:ds_player/http/basic_auth_url.dart' show ConfigAuthStore;
import 'package:ds_player/http/init.dart' show T4Request;
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/log/log_bus.dart';
import 'package:ds_player/services/log/log_level.dart';
import 'package:ds_player/services/site/local_source_limits.dart';
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart';
import 'package:ds_player/services/qjs_plugin/qjs_worker.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:tvbox_core/tvbox_core.dart';
import 'package:tvbox_native/tvbox_native.dart' show QuickjsEngine;

/// QJS ext 预取结果转文本（纯函数，契约测试覆盖；2.2.57）：
/// T4Request.get 对 .json 规则返回已解码 Map/List，对 .js
/// 规则返回 String。Map/List 编码回 JSON 文本（drpy2 init
/// 对文本 eval/parse 语义等价）；其余（null/数字等）返回空串
/// 表示拉取失败。
String qjsExtTextOf(Object? src) {
  if (src is String) return src;
  if (src is Map || src is List) return jsonEncode(src);
  return '';
}

/// 在线规则源 ext 宿主预取为内容（pool/ipc/node 三引擎共用，单一
/// 口径）：worker/引擎进程的同步 http 桥拉 drpyS 这类 node 子进程
/// 端点在本机 MIUI 上被内核拒绝（2026-09-21 真机实锤），且 drpy2
/// init 对拉取失败是静默空壳 → 整源空数据无报错。宿主 dio 拉取带
/// 重试，失败显式抛错，内容形态 drpy2 直接 eval 语义等价。
/// file:// ext 直读磁盘（2.2.60）：zip 源包落在 app 私有目录、
/// 网关 /file 前缀闸门 403 拒（VOX 全部 JS 源首页空白，trace_152），
/// T4Request.get 对 file:// 走读盘短路。非 URL 形态（规则文本/
/// JSON 文本/空串）原样返回。
Future<String> resolveQjsExtText(T4Site site) async {
  var ext = site.ext;
  if (ext.startsWith('file://')) {
    final text = qjsExtTextOf(await T4Request.get(ext));
    if (text.isEmpty) {
      throw QjsException('规则源拉取失败（源服务未就绪或地址失效）: $ext');
    }
    return text;
  }
  ext = LocalGatewayPort.gatewayUrlOf(ext);
  if (ext.startsWith('http://') || ext.startsWith('https://')) {
    final text = qjsExtTextOf(await T4Request.get(ext));
    if (text.isEmpty) {
      throw QjsException('规则源拉取失败（源服务未就绪或地址失效）: $ext');
    }
    return text;
  }
  return ext;
}

/// QJS 源 isolate 常驻池（docs/plugin/QJS-PLUGIN-DESIGN.md §5.3）。
///
/// 每源一个 worker isolate（JS 源同步 HTTP 必须独立于 UI isolate）；
/// 调用级 30s 超时——超时即忙标记 + 销毁重建该源 isolate（引擎无墙钟
/// interrupt，重建是 JS 死循环的唯一恢复手段）；空闲 LRU 逐出。
class QjsRunnerPool {
  QjsRunnerPool._();
  static final QjsRunnerPool instance = QjsRunnerPool._();

  // 60s：agent eval 专用常数（源调用超时已改走 LocalSourceLimits 档位表，
  // 2026-10-17 本地源限速；spawn 上限见 LocalSourceLimits.spawnLimit）。
  // 数值背书（模拟器 x86_64 转译 arm64 so 冷 spawn+init 实测 40s+，
  // 30s 会把首次 fetch 掐死在 UI 层；真机 3s 无感，DR2-OPT-DESIGN.md W9）
  static const callTimeout = Duration(seconds: 60);
  static const idleExpire = Duration(minutes: 10);
  /// 并存容量（2026-10-14 放开）：so 的 qjs_set_callbacks 已是 per-context
  /// 签名（qjs_ultra 2026-09-20 补丁，回调表挂各 worker 自己的 JSContext）
  /// ——跨 isolate SIGABRT 根源已根治，dr3 的 Drpy3Host 池「每源一引擎
  /// 多实例并存」线上既有形态即佐证。本池随之放开并存：聚合搜索/源检测
  /// 的 qjs 桶并发受益（此前 maxIdle=1 + 换源互斥杀全部 = 同时刻仅一个
  /// qjs 源活着，切源必付 ~3s 冷 spawn）。**容量 = 用户可配的 qjs 并发**
  ///（插件卡滑块 0-32 默认 8，与搜索/检测桶共用一个值防 LRU 边跑边逐出；
  /// 压测背书：8/16 档存活、32 触 unwind 重入边界）。
  static int get maxIdle => injectMaxIdle ?? Pref.qjsEngineConcurrency;

  /// 引擎进程注入的并存容量（:qjs 无 Hive/Pref——直读 Pref 抛
  /// LateInitializationError: Field 'setting'，2026-10-15 真机实锤）
  static int? injectMaxIdle;

  final _runners = <String, _Entry>{};

  /// 超时后被拒的源 key → 解禁时间戳（引擎忙冷却，对齐 py 2s 口径）。
  /// 2026-10-17 切源体验修（与 py 同款病灶）：冷却 5s→2s + 检查改「等待式」
  /// （原直接抛「引擎繁忙，请稍后重试」逼用户手等）。cooldown 按 site.key
  /// 隔离，切到别的源天然不命中；受影响的是同源重试——等待式让它 2s 内
  /// 自动继续，用户不必猜何时能再试。
  final _cooldown = <String, DateTime>{};

  static const _busyCooldown = Duration(seconds: 2);

  /// 等待该源冷却结束（≤ 冷却时长）并清标记；未冷却立即返回。
  Future<void> _waitWhileBusy(String key) async {
    final until = _cooldown[key];
    if (until == null) return;
    final wait = until.difference(DateTime.now());
    if (wait <= Duration.zero) {
      _cooldown.remove(key);
      return;
    }
    await Future<void>.delayed(wait);
    // 期间可能被新超时刷新——只在确实过期时清
    final now = _cooldown[key];
    if (now == null || !now.isAfter(DateTime.now())) _cooldown.remove(key);
  }

  // ============ :qjs 引擎进程的配置注入（进程隔离 Phase B）============
  //
  // 本类在宿主进程与 :qjs 引擎进程跑**同一份代码**：注入钩子为 null 时走
  // QjsPluginManager 实时解析（宿主进程 = 原行为零变化）；引擎进程由 IPC
  // 注入宿主解析好的值（引擎进程没有 MethodChannel 插件注册，resolveLibPath
  // 等不可用）。见 docs/plugin/QJS-PROCESS-ISOLATION-DESIGN.md §3.1。

  /// 引擎进程注入的 spawn 配置（null = 宿主进程实时解析）
  static QjsSpawnConfig Function(T4Site site)? injectSpawnConfig;

  /// 诊断日志外发钩子（2.2.35）：`:qjs` 引擎进程内 LogBus 无人读，`[http]`
  /// 行须经此钩子交回引擎宿主（随下次 `call` 响应捎带回主进程）。主进程不设
  /// 此钩子（null），行直接进主进程 LogBus（2.2.34 行为不变）。同
  /// `injectSpawnConfig` 的注入形态。
  static void Function(String line)? injectLogSink;

  /// [method] 决定超时档（LocalSourceLimits）：必传——默认值会把漏标的
  /// 新调用点静默当 action 档（60s），掩盖分类错误
  Future<T> _withRunner<T>(
    T4Site site,
    Future<T> Function(SpiderRunner r) fn, {
    required String method,
  }) async {
    // 引擎忙冷却：等待式（原直接抛「引擎繁忙」逼用户手等，2026-10-17 修）
    await _waitWhileBusy(site.key);
    final entry = await _ensure(site);
    try {
      // 同 worker 的调用必须串行：__w_* 包装器经全局 __rd/__rv 传值，
      // 并行调用（home 与 category 的并发窗口）会互相覆盖导致数据错乱/
      // 丢失（真机「频繁调用没数据」实锤）
      return await entry
          .enqueue(() => LocalSourceLimits.run(fn(entry.runner), method));
    } on TimeoutException {
      entry.markBusy(site.key, _cooldown);
      await _kill(site.key);
      throw QjsException(
          '源执行超时（${LocalSourceLimits.timeoutOf(method)?.inSeconds}s），已重置该源引擎');
    } catch (e) {
      debugPrint('[qjs] call failed site=${site.key}: $e');
      // 栈溢出等中毒错误：引擎状态不可靠，强杀重建（否则后续重入 SIGABRT）
      if (e.toString().contains(JsSpider.poisonMarker)) {
        await _kill(site.key);
        throw QjsException('源执行栈溢出，引擎已重置，请重试');
      }
      // worker 已死（native 崩溃等）→ 清入口下次重建；错误原样上抛
      if (entry.exited) await _kill(site.key);
      rethrow;
    }
  }

  Future<_Entry> _ensure(T4Site site) async {
    final old = _runners[site.key];
    if (old != null) {
      old.touch();
      // 并发重入必须先等 spawn+init 落定（首页 home 并行 homeContent+
      // homeVideoContent）：直接放行会拿到 runner 未初始化的 entry 炸
      // LateInitializationError（真机实锤）。失败的 entry 清掉重建。
      try {
        await old.starting;
      } on Object {
        if (identical(_runners[site.key], old)) _runners.remove(site.key);
        rethrow;
      }
      if (old.started && !old.exited) {
        // 3.0.3：验证记账变了（换接口/换配置）→ 旧 worker 带着旧验证，
        // 无在途调用时杀掉重建；有在途先放行本次，下次 _ensure 再换
        if (old.authSnapshot != _currentAuthSnapshot(site)) {
          if (!old.hasInflight) {
            await _kill(site.key);
          } else {
            return old;
          }
        } else {
          return old;
        }
      }
      _runners.remove(site.key);
    }
    // per-context 回调表下多 worker 并存安全（见 maxIdle 注释）——不再
    // 「spawn 前杀全部」；kill 的死亡竞态防护（_killEntry 稳定窗口）保留，
    // 那是通用死亡安全与并存正交
    final entry = _Entry();
    _runners[site.key] = entry;
    entry.starting = _spawn(site, entry);
    // spawn+init 必须限时：引擎 FFI 卡死（真机实锤）时 isolate 永不返回，
    // 无超时会挂死整个源的调用链（home 永久转圈无报错）。上限走
    // LocalSourceLimits.spawnLimit（性能/常规档 60s；无限制档 null = 等
    // 自然完成）——冷建不随方法档缩（模拟器转译冷 spawn 40s+）
    final spawnLimit = LocalSourceLimits.spawnLimit;
    try {
      await (spawnLimit == null
          ? entry.starting
          : entry.starting.timeout(spawnLimit));
    } on TimeoutException {
      if (identical(_runners[site.key], entry)) _runners.remove(site.key);
      // runner 可能从未创建（spawn 卡在 ext 预取/配置解析段——并发压测
      // 网络拥塞实锤 2026-10-14：LateInitializationError 覆盖了真实超时
      // 文案）：未建 isolate 无可杀，直接抛超时
      if (entry._runnerSet) {
        entry.kill();
        unawaited(entry.runner.onExit
            .timeout(const Duration(milliseconds: 800))
            .catchError((Object _) => entry.runner.killImmediate()));
      }
      throw QjsException('源引擎初始化超时（${spawnLimit?.inSeconds}s）');
    } on Object catch (e) {
      if (identical(_runners[site.key], entry)) _runners.remove(site.key);
      // 固化 so 更新后的旧镜像提示（2026-09-21 实锤）：files 导入通道刷新
      // so 后 dlopen 仍缓存旧镜像，符号缺失静默 → 源恒空数据排查一小时；
      // 检测符号缺失特征即明确提示重启（新 so 冷启动自然生效）
      final msg = e.toString();
      if (msg.contains('lookup symbol') || msg.contains('symbol')) {
        SmartDialog.showToast('QJS 引擎组件已更新，重启 App 后生效');
      }
      rethrow;
    }
    _evictIdle();
    return entry;
  }

  /// spawn 时的引擎配置：宿主进程实时解析（原路径）；引擎进程用注入值。
  /// 7 个值即是执行栈对宿主环境的**全部**依赖（docs 设计 §3.1）。
  static Future<QjsSpawnConfig> resolveSpawnConfig(T4Site site) async {
    final injected = injectSpawnConfig?.call(site);
    if (injected != null) return injected;
    final libPath = await QjsPluginManager.instance.resolveLibPath();
    if (libPath == null) {
      throw QjsException('QJS 引擎不可用（内置 quickjs_bridge.so 缺失）');
    }
    return QjsSpawnConfig(
      libPath: libPath,
      cacheDir: await QjsPluginManager.instance.cacheDirFor(site.key),
      proxyBaseUrl: await QjsPluginManager.instance.proxyBaseFor(site.key),
      headers: await QjsPluginManager.instance.workerHeaders(),
      libVersion: await QjsPluginManager.instance.libVersionForCache(),
      api: await resolveApi(site),
      assetLibDirs: await QjsPluginManager.instance.assetLibDirs(),
      // 3.0.3：验证记账随 spawn 配置进引擎进程（见 authHost 字段注释）
      authHost: ConfigAuthStore.host,
      authHeader: ConfigAuthStore.header,
    );
  }

  /// 在线 dr2 源的本地适配版拦截（api 含 drpy2 → 内置 bundle）；引擎进程
  /// 下 ensureBundledDrpy2 需读 assets，故宿主解析并入 QjsSpawnConfig.api。
  /// file:// api（本地 file:// 配置源）先经网关 /file 代理转 http
  /// （FILE-PROXY §C6）——转换后才命中 drpy2 拦截（自备引擎文件的源与
  /// 在线同款用内置适配包，避开原版 drpy2 的 strict eval 裸赋值坑）；
  /// cat 类 js 走 worker 既有 http 下载+缓存链，相对依赖 Uri.resolve 同构。
  static Future<String> resolveApi(T4Site site) async {
    final api = LocalGatewayPort.gatewayUrlOf(site.api);
    if (api.contains('://bundled/') ||
        (api.startsWith('http') && api.contains('drpy2'))) {
      return QjsPluginManager.instance.ensureBundledDrpy2();
    }
    return api;
  }

  /// 当前生效的验证快照（3.0.3）：引擎进程取注入 cfg，主进程取 store。
  /// 与 entry spawn 时的快照比对，变了就重建 worker（验证只在 spawn 时
  /// 进 worker，运行中的 worker 换不了）。
  String _currentAuthSnapshot(T4Site site) {
    final injected = injectSpawnConfig?.call(site);
    if (injected != null) {
      return '${injected.authHost}\n${injected.authHeader}';
    }
    return '${ConfigAuthStore.host}\n${ConfigAuthStore.header}';
  }

  Future<void> _spawn(T4Site site, _Entry entry) async {
    final cfg = await resolveSpawnConfig(site);
    entry.authSnapshot = '${cfg.authHost}\n${cfg.authHeader}';
    final ext = await resolveQjsExtText(site);
    final workerCfg = QjsWorkerConfig(
      libPath: cfg.libPath,
      cacheDir: cfg.cacheDir,
      proxyBaseUrl: cfg.proxyBaseUrl,
      // wasm 解密源（央视频 TS 分段）内存开销大，64MB 默认不够
      //（fjs 侧同源经验 512MB）。256 真机起步实测过，但 PC 端 wasm 解密
      // 峰值更高（emscripten wasm memory 只增不缩、逐片 grow 累积）——
      // 央视频d3 首片即 OOM 实锤（Drpy3Exception(wasm): out of memory，
      // 2026-10-10），统一提 512 对齐 fjs 经验
      memoryLimitMb: 512,
      headers: cfg.headers,
      // 3.0.3：优先 spawn 配置携带的验证（引擎进程 store 恒空）；
      // 主进程内 cfg 已由 resolveSpawnConfig 填好，空时回落本进程 store
      authHost: cfg.authHost.isNotEmpty ? cfg.authHost : ConfigAuthStore.host,
      authHeader:
          cfg.authHeader.isNotEmpty ? cfg.authHeader : ConfigAuthStore.header,
      libVersion: cfg.libVersion,
      assetLibDirs: await _assetLibDirs(cfg),
    );
    final runner = await SpiderRunner.spawn(qjsWorkerMain);
    entry
      ..runner = runner
      .._runnerSet = true
      .._libPath = cfg.libPath;
    unawaited(runner.onExit.then(entry._onExit));
    // 中断句柄回报端口（worker 引擎创建即上报，init 期间也可中断）
    final hp = RawReceivePort();
    hp.handler = (Object? h) {
      if (h is int) entry._interruptHandle = h;
      hp.close();
    };
    unawaited(runner.onExit.then((_) => hp.close()));
    // 诊断日志回报端口（2.2.34）：worker 把 `[http]` 行发回主进程，
    // 写进悬浮日志（LogBus，INFO 级，tag qjs）——worker isolate 的
    // print 到不了主进程 LogBus，悬浮日志导出看不到。只收 String 行，
    // 其它消息忽略；日志管道绝不能反向炸调用点。
    final logPort = RawReceivePort()
      ..handler = (Object? m) {
        if (m is String && m.isNotEmpty) {
          try {
            LogBus.instance.log(LogLevel.info, 'qjs', m);
          } catch (_) {}
          // 2.2.35：引擎进程内 LogBus 无人读——经注入钩子交引擎宿主捎带回
          // 主进程；主进程不设钩子（null），行为与 2.2.34 一致。日志通道
          // 绝不能反向炸调用点。
          try {
            injectLogSink?.call(m);
          } catch (_) {}
        }
      };
    unawaited(runner.onExit.then((_) => logPort.close()));
    await runner.init(
      key: site.key,
      api: cfg.api,
      ext: ext,
      config: {
        ...workerCfg.toJson(),
        QjsWorkerConfig.interruptPortKey: hp.sendPort,
        QjsWorkerConfig.logPortKey: logPort.sendPort,
      },
    );
    entry._ready = true;
  }

  Future<void> _kill(String key) async {
    final entry = _runners.remove(key);
    if (entry == null) return;
    await _killEntry(entry);
  }

  /// 杀一个 worker（含在途感知与强杀后稳定窗口）。
  ///
  /// **为什么不能强杀完就立刻 spawn 新 worker**（2026-09-20 模拟器实锤）：
  /// quickjs 桥的 trampoline（hostCall/moduleLoad/normalize）是进程级全局
  /// 注册——新 isolate 创建时会覆盖旧注册。若旧 isolate 被 [killImmediate]
  /// 强杀时仍有 native 线程在跑（典型：央视频 wasm 解密 TS 分段，秒级到
  /// 数十秒的同步 native 任务，destroy 消息排不进它的消息队列），该线程
  /// 回调时命中「已被新 isolate 覆盖」的注册 → Dart VM 判定
  /// "Cannot invoke native callback from a different isolate" → SIGABRT 闪退。
  /// 现场日志：切源瞬间 qjsWorkerMain isolate 在 qjs_eval 中 abort。
  ///
  /// 三重防护：
  /// 1. 在途调用时给更长的优雅窗口（native 长任务有机会自然结束）；
  /// 2. 超时才强杀；
  /// 3. 强杀后留稳定窗口再放行 spawn（让残留 native 线程收尾）。
  static Future<void> _killEntry(_Entry entry) async {
    // 根修 :qjs SIGABRT（2026-10-15 tombstone 实锤）：worker 卡在 FFI 里
    //（init 模块求值 / 在途调用）时 destroy 排不进消息队列 → 800ms 后
    // killImmediate → VM 把 kill 当 unwind 注入，JS 下一次回调 Dart 即
    // 「Cannot invoke native callback while unwind error propagates」abort。
    // 崩溃栈即 JsSpider.init 中被强杀（init 不计 inflight，LRU 逐出命中）。
    // 先置中断旗让 JS 自己抛 interrupted 退回 Dart，destroy 随即被处理，
    // 正常退出——强杀只剩「中断都救不回」的极端兜底。
    // 必须在 destroy 之前：destroy 后引擎释放，再中断即 use-after-free。
    if (entry._runnerSet) entry.interrupt();
    // init 未完成（不计 inflight）同样视为在跑 native，给足退出宽限
    final hadInflight = entry.hasInflight || !entry.started;
    // 有在途调用时**先等在途完成**再 destroy —— 这是本止血的核心：
    // native 任务（dr2 的 req/解密、wasm 分段）一旦在跑，destroy 消息排不进
    // 它的消息队列，强杀必然留下「指向已死 isolate 的 NativeCallable」，
    // 新 worker 复用同一 so 的全局 callback 注册后，旧 native 线程回调
    // → SIGABRT Cannot invoke native callback from a different isolate
    //（2026-09-20 两次实锤：切源 / 切到百忙无果）。
    // 等它自然结束是唯一不泄漏路径；等不到才退化为强杀。
    if (hadInflight) {
      try {
        await entry.drain(timeout: const Duration(seconds: 20));
      } on Object {
        debugPrint('[qjs] 在途调用 20s 未结束 → 退化为强杀（可能残留 trampoline）');
      }
    }
    // spawn 未完成（runner 从未创建）的 entry：无 isolate 可杀。裸访问
    // late runner 会炸 LateInitializationError，且 catch 块内的裸访问
    // 二次抛出不可收（2026-10-15 真机并发压测实锤：dr2 源 spawn 慢窗口
    // 内被 kill → FLUTTER-FATAL Field 'runner'，与 worker FFI unwind
    // abort 同窗口出现）。提前收口。
    if (!entry._runnerSet) return;
    entry.kill(); // destroy 消息（在途已清空或超时后才发）
    final grace = hadInflight
        ? const Duration(seconds: 5)
        : const Duration(milliseconds: 800);
    try {
      await entry.runner.onExit.timeout(grace);
    } on Object {
      debugPrint('[qjs] worker 未在 ${grace.inMilliseconds}ms 内退出'
          '（${hadInflight ? '有' : '无'}在途调用）→ 强杀 + 稳定窗口');
      entry.runner.killImmediate();
      // 强杀后必须留出 native 侧收尾窗口，否则新 worker 的 trampoline
      // 注册与旧 native 线程回调相交 → SIGABRT
      await Future<void>.delayed(const Duration(milliseconds: 600));
    }
  }

  /// catLib 资产库目录（cat 源 `assets://` 导入用）：优先注入值（:qjs 引擎
  /// 进程读不到 path_provider，宿主已在 [QjsSpawnConfig.assetLibDirs] 解析
  /// 注入；漏注入时此前会在引擎进程直接抛 MissingPluginException → 全部
  /// qjs 源 spawn 失败）；宿主进程（注入为空）实时解析，解析失败退空表
  ///（cat 源资产库缺失有专门日志提示，不再连带整个 spawn 炸掉）。
  static Future<List<String>> _assetLibDirs(QjsSpawnConfig cfg) async {
    if (cfg.assetLibDirs.isNotEmpty) return cfg.assetLibDirs;
    try {
      return await QjsPluginManager.instance.assetLibDirs();
    } catch (_) {
      return const [];
    }
  }

  Future<void> _evictIdle() async {
    final now = DateTime.now();
    final idle = _runners.entries
        .where((e) => now.difference(e.value.lastUsed) > idleExpire)
        .map((e) => e.key)
        .toList();
    for (final k in idle) {
      await _kill(k);
    }
    // 超上限再逐最久未用
    while (_runners.length > maxIdle) {
      final oldest = _runners.entries
          .reduce((a, b) => a.value.lastUsed.isBefore(b.value.lastUsed) ? a : b);
      await _kill(oldest.key);
    }
  }

  // ============ 对外：SpiderRunner 同构方法 ============

  /// 预热：确保该源 worker 已 spawn + init（_ensure 内用完整 workerCfg 初始化）。
  ///
  /// ⚠️ 不得再调 runner.init（2026-10-15 真机实锤）：旧实现在 _ensure 之后
  /// 二次 init 且不带 config，worker 以 `QjsWorkerConfig.fromJson({})` 重建
  /// spider → proxyBaseUrl 空串，getProxy 产出无网关前缀的 `proxy?...`
  ///（央视频cat 直链不可播），且白付一次源 init 耗时。
  Future<void> init(T4Site site) =>
      _withRunner(site, (_) async {}, method: 'init');

  Future<String> homeContent(T4Site site, bool filter) =>
      _withRunner(site, (r) => r.homeContent(filter), method: 'home');

  Future<String> homeVideoContent(T4Site site) =>
      _withRunner(site, (r) => r.homeVideoContent(), method: 'homeVod');

  Future<String> categoryContent(T4Site site, String tid, String pg,
          bool filter, Map<String, String> extend) =>
      _withRunner(site, (r) => r.categoryContent(tid, pg, filter, extend),
          method: 'category');

  Future<String> detailContent(T4Site site, List<String> ids) =>
      _withRunner(site, (r) => r.detailContent(ids), method: 'detail');

  Future<String> searchContent(T4Site site, String key, bool quick,
          [String? pg]) =>
      _withRunner(site, (r) => r.searchContent(key, quick, pg),
          method: 'search');

  Future<String> playerContent(T4Site site, String flag, String id) =>
      _withRunner(site, (r) => r.playerContent(flag, id, const []),
          method: 'play');

  Future<List?> proxyLocal(T4Site site, Map<String, String> params) =>
      _withRunner(site, (r) => r.proxyLocal(params), method: 'proxy');

  /// 源内动作（vod_tag=action 条目）：engine 的 Spider.action。
  /// 走 action 档位（性能 60s）。此前 T4Client 没有 qjs 分支，qjs 源的
  /// action 落到 HTTP GET 对本地/模块源必失败。
  Future<String?> action(T4Site site, String action) =>
      _withRunner(site, (r) => r.action(action), method: 'action');

  /// 源卸载（换配置/删源）：杀 isolate + 逐出冷却。
  void unload(String key) {
    _cooldown.remove(key);
    unawaited(_kill(key));
  }

  /// Agent eval worker 与源 worker 的互斥杀（2026-10-14 放开为 no-op）：
  /// per-context 回调表下并存安全（见 maxIdle 注释），eval 进行中不再打断
  /// 源调用、源活跃时 agent eval 也不再全池陪葬。保留签名供调用点零改动
  /// （回滚时恢复实现即可）。
  Future<void> killAllForEval() async {}

  // ============ Agent 临时脚本求值（docs/agent/AGENT-DESIGN.md §六） ============
  //
  // 独立轻量 worker（qjsEvalWorkerMain，不加载源模块）；与源 worker 同受
  // 「trampoline 全局单注册」约束：eval spawn 前杀源，源 spawn 前杀 eval，
  // 互斥拉锯可接受（Agent 工具执行频率远低于源调用）。

  SpiderRunner? _evalRunner;
  bool _evalExited = false;
  bool _evalSpawning = false;
  QjsWorkerConfig? _evalCfg;

  /// 求值一次：返回 `{result, log}` / `{error, stack?, log}`；
  /// 引擎不可用抛 [QjsException]。引擎由 worker 每次 eval 现场
  /// 建/毁（全局作用域不跨 eval 残留），config 随消息透传。
  Future<Map?> evalScript(String code) async {
    await _ensureEvalRunner();
    try {
      return await _evalRunner!
          .evalScript(code, config: _evalCfg!.toJson())
          .timeout(callTimeout);
    } on TimeoutException {
      // 引擎无墙钟 interrupt：超时即强杀重建（对齐源调用语义）
      await _killEvalRunner();
      throw QjsException('脚本执行超时（${callTimeout.inSeconds}s）');
    }
  }

  /// eval worker 配置解析（常驻 eval 与隔离 eval 共用单一口径）
  Future<QjsWorkerConfig> _resolveEvalCfg() async {
    // 引擎进程走注入配置（QjsPluginManager 那边无插件注册）
    final injected = injectSpawnConfig?.call(
        T4Site(key: '__agent__', name: '__agent__', api: ''));
    final String libPath;
    final String cacheDir;
    final String libVersion;
    if (injected != null && injected.libPath.isNotEmpty) {
      libPath = injected.libPath;
      cacheDir = injected.cacheDir;
      libVersion = injected.libVersion;
    } else {
      final resolved = await QjsPluginManager.instance.resolveLibPath();
      if (resolved == null) {
        throw QjsException('QJS 引擎不可用（内置 quickjs_bridge.so 缺失）');
      }
      libPath = resolved;
      cacheDir = await QjsPluginManager.instance.cacheDirFor('__agent__');
      libVersion = await QjsPluginManager.instance.libVersionForCache();
    }
    return QjsWorkerConfig(
      libPath: libPath,
      cacheDir: cacheDir,
      proxyBaseUrl: '',
      libVersion: libVersion,
    );
  }

  /// 隔离 eval（音乐音源竞速专用，0.0.51）：每次调用独占一个
  /// eval worker isolate，可真并行；超时/取消即中断+销毁该
  /// worker，废弃任务不再堵后续解析。旧 [evalScript] 单 worker
  /// 串行队列下，竞速多源全挤一条队、25s 废弃任务仍逐个跑满，
  /// 切歌/搜歌/歌词排队数分钟（审计严重项）。per-context 回调
  /// 表下多 worker 并存安全（见 maxIdle 注释）；并发上限由
  /// 调用方（LxHost 信号量）控制，本方法不排队。
  Future<Map?> evalScriptIsolated(
    String code, {
    Duration timeout = callTimeout,
    Future<void>? cancelSignal,
  }) async {
    final cfg = await _resolveEvalCfg();
    final runner = await SpiderRunner.spawn(qjsEvalWorkerMain);
    var interruptHandle = 0;
    final hp = RawReceivePort();
    hp.handler = (Object? h) {
      if (h is int) interruptHandle = h;
      hp.close();
    };
    final completer = Completer<Map?>();
    void finish(Map? value) {
      if (!completer.isCompleted) completer.complete(value);
    }

    void finishError(Object e) {
      if (!completer.isCompleted) completer.completeError(e);
    }

    unawaited(runner
        .evalScript(code, config: {
          ...cfg.toJson(),
          QjsWorkerConfig.interruptPortKey: hp.sendPort,
        })
        .then(finish, onError: finishError));
    var aborted = false;
    final timer = Timer(timeout, () {
      aborted = true;
      finishError(QjsException('脚本执行超时（${timeout.inSeconds}s）'));
    });
    if (cancelSignal != null) {
      unawaited(cancelSignal.then((_) {
        aborted = true;
        finishError(QjsException('脚本执行已取消'));
      }));
    }
    try {
      return await completer.future;
    } finally {
      timer.cancel();
      hp.close();
      // 超时/取消时可能卡在 JS/同步 http 里——先中断让 JS
      // 抛 interrupted 退回消息循环，再 destroy，宽限不到
      // 才强杀（同 _killEntry 口径，不阻塞调用方等收尾）。
      // 正常完成不中断（引擎延迟释放见 qjsEvalWorkerMain）
      if (aborted && interruptHandle != 0) {
        QuickjsEngine.requestInterruptAt(interruptHandle,
            libPath: cfg.libPath);
      }
      runner.destroy();
      unawaited(runner.onExit
          .timeout(const Duration(milliseconds: 800))
          .catchError((Object _) => runner.killImmediate()));
    }
  }

  Future<void> _ensureEvalRunner() async {
    if (_evalRunner != null && !_evalExited) return;
    if (_evalSpawning) {
      // 等正在进行的 spawn 落定后重查（并发 eval 窗口）
      for (var i = 0; i < 100 && _evalSpawning; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      if (_evalRunner != null && !_evalExited) return;
    }
    _evalSpawning = true;
    try {
      await killAllForEval();
      await _killEvalRunner();
      _evalCfg = await _resolveEvalCfg();
      final runner = await SpiderRunner.spawn(qjsEvalWorkerMain);
      _evalRunner = runner;
      _evalExited = false;
      unawaited(runner.onExit.whenComplete(() {
        _evalExited = true;
        if (identical(_evalRunner, runner)) _evalRunner = null;
      }));
    } finally {
      _evalSpawning = false;
    }
  }

  Future<void> _killEvalRunner() async {
    final r = _evalRunner;
    _evalRunner = null;
    if (r == null) return;
    r.destroy();
    try {
      await r.onExit.timeout(const Duration(milliseconds: 800));
    } on Object {
      r.killImmediate();
      // 同 _killEntry：强杀执行过 native 的 isolate 后留稳定窗口，
      // 否则与随后 spawn 的 worker 的 trampoline 注册相交 → SIGABRT
      await Future<void>.delayed(const Duration(milliseconds: 600));
    }
  }

  /// 停止在途 evalScript（编程调试「停止」用）：杀 eval worker。在途
  /// evalScript 的 await 由其 callTimeout（60s）兜底抛 QjsException 返回，
  /// UI 侧不必等它——立即恢复即可。
  Future<void> stopEval() => _killEvalRunner();
}

class QjsException implements Exception {
  QjsException(this.message);
  final String message;
  @override
  String toString() => message;
}

class _Entry {
  late Future<void> starting;
  late SpiderRunner runner;
  /// runner 已赋值（late 字段无初始化探测 API，用显式标志——spawn 超时
  /// 分支的 kill 守卫依赖它区分「isolate 已建/从未建」）
  bool _runnerSet = false;

  /// worker 引擎的 JSRuntime 地址（0 = 未上报/so 不支持中断）
  int _interruptHandle = 0;
  String _libPath = '';

  /// spawn 时的验证快照（3.0.3，host\nheader）：_ensure 比对当前值，
  /// 变了重建 worker（验证只在 spawn 时进 worker 配置）
  String authSnapshot = '';

  /// 中断 worker 正在执行的 JS（跨 isolate 原子置旗）：JS 在下个检查点抛
  /// interrupted，FFI 栈正常退回 Dart，之后 destroy 消息才能被处理。
  /// 必须在 worker 未退出时调用（退出后 runtime 已释放）。
  void interrupt() {
    // destroy 已发出后引擎随时可能被释放——不再触碰 runtime 指针
    if (_exited || _destroySent || _interruptHandle == 0) return;
    QuickjsEngine.requestInterruptAt(_interruptHandle, libPath: _libPath);
  }

  DateTime lastUsed = DateTime.now();
  bool _ready = false;
  bool _exited = false;
  Future<void> _queue = Future.value();

  /// 在途调用数（排队 + 执行中）。用于「杀 worker 时判断是否可能正在跑
  /// native 任务」——强杀执行中的 isolate 会残留 so 侧 trampoline
  ///（见 [_killEntry] 注释）。
  int _inflight = 0;

  bool get hasInflight => _inflight > 0;

  /// 等在途调用全部结束（或超时抛 TimeoutException）。
  /// 用于杀 worker 前给 native 长任务自然结束的机会——强杀会泄漏
  /// NativeCallable（Dart 侧 dispose 无机会执行），进而 SIGABRT。
  Future<void> drain({required Duration timeout}) async {
    final deadline = DateTime.now().add(timeout);
    while (_inflight > 0) {
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException('inflight $_inflight 未在 $timeout 内结束');
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  /// 调用排队：保证同一 worker 上的调用严格串行（__rd/__rv 全局传值
  /// 模型不支持并发，并行调用互相覆盖数据）
  Future<T> enqueue<T>(Future<T> Function() task) {
    _inflight++;
    final run = _queue.then((_) => task());
    _queue = run.then((_) {}, onError: (_) {});
    return run.whenComplete(() => _inflight--);
  }

  bool get started => _ready;
  bool get exited => _exited;

  void _onExit(void _) {
    _exited = true;
    _ready = false;
  }

  void touch() => lastUsed = DateTime.now();

  void markBusy(String key, Map<String, DateTime> cooldown) =>
      cooldown[key] = DateTime.now().add(QjsRunnerPool._busyCooldown);

  bool _destroySent = false;

  void kill() {
    _ready = false;
    // 先中断再 destroy（所有 kill 路径统一：卡在 FFI 的 worker 也能退回
    // 消息循环处理 destroy，避免后续 killImmediate 打出 unwind SIGABRT）
    interrupt();
    _destroySent = true;
    try {
      runner.destroy();
    } catch (_) {}
  }
}

/// 引擎 spawn 配置（进程隔离 Phase B）：执行栈对宿主环境的全部依赖。
/// 宿主进程实时解析（QjsPluginManager）→ JSON → :qjs 进程注入 → 原样 spawn。
/// 字段与 [QjsWorkerConfig] 的区别：多一个 [api]（drpy2 bundle 解析结果，
/// 引擎进程读不到 assets）与 [assetLibDirs]（catLib 目录，引擎进程读不到
/// path_provider——漏注入时资产库解析必失败，cat 源全灭）。
class QjsSpawnConfig {
  const QjsSpawnConfig({
    required this.libPath,
    required this.cacheDir,
    required this.proxyBaseUrl,
    required this.api,
    this.assetLibDirs = const [],
    this.headers = const {},
    this.libVersion = '',
    this.authHost = '',
    this.authHeader = '',
  });

  final String libPath;
  final String cacheDir;
  final String proxyBaseUrl;
  final String api;
  final List<String> assetLibDirs;
  final Map<String, String> headers;
  final String libVersion;

  /// 配置 Basic 验证记账（3.0.3）：引擎进程的 ConfigAuthStore 恒空
  ///（rememberFromUrl 只在主进程调用），cat 类 js 源在引擎进程下载
  /// 主模块时无验证头被 WebDAV 401 打回（trace_14 实锤）。主进程
  /// resolveSpawnConfig 时填入、随 IPC 注入，_spawn 传 worker。
  final String authHost;
  final String authHeader;

  Map<String, dynamic> toJson() => {
        'libPath': libPath,
        'cacheDir': cacheDir,
        'proxyBaseUrl': proxyBaseUrl,
        'api': api,
        'assetLibDirs': assetLibDirs,
        'headers': headers,
        'libVersion': libVersion,
        'authHost': authHost,
        'authHeader': authHeader,
      };

  static QjsSpawnConfig fromJson(Map<dynamic, dynamic> j) => QjsSpawnConfig(
        libPath: j['libPath']?.toString() ?? '',
        cacheDir: j['cacheDir']?.toString() ?? '',
        proxyBaseUrl: j['proxyBaseUrl']?.toString() ?? '',
        api: j['api']?.toString() ?? '',
        assetLibDirs: (j['assetLibDirs'] as List?)
                ?.map((e) => e.toString())
                .toList(growable: false) ??
            const [],
        headers: (j['headers'] as Map?)?.cast<String, String>() ?? const {},
        libVersion: j['libVersion']?.toString() ?? '',
        authHost: j['authHost']?.toString() ?? '',
        authHeader: j['authHeader']?.toString() ?? '',
      );
}
