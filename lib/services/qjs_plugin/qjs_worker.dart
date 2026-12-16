import 'dart:convert';
import 'dart:io' show Directory, File, FileMode, sleep;
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:ds_player/services/qjs_plugin/remote_module_cache.dart';
import 'package:tvbox_core/tvbox_core.dart';
import 'package:tvbox_native/tvbox_native.dart';

/// QJS 源执行 worker isolate（docs/plugin/QJS-PLUGIN-DESIGN.md §5.3/§5.4）。
///
/// 职责：在本 isolate 内创建 QuickJS 引擎 + JsSpider，执行 JS 爬虫源。
/// JS 源的 `req()` 是同步 HTTP（会把当前 isolate 阻塞住），因此必须独立
/// 于 UI isolate 运行；UI 侧经 QjsRunnerPool（SendPort 协议）异步调用。
///
/// spawn 消息 = [SendPort, QjsWorkerConfig json]——闭包无法跨 isolate
/// 携带运行时状态（so 路径等运行时才确定），全部走 spawn 配置注入。

/// worker 配置（UI isolate 组装、json 传输）。
class QjsWorkerConfig {
  final String libPath; // libquickjs_bridge.so 绝对路径
  final String cacheDir; // 该源缓存目录（模块缓存/依赖下载落盘）
  final String proxyBaseUrl; // 本地网关代理基址（含 siteKey 路径，见网关 §4.1）
  final int memoryLimitMb;
  final Map<String, String> headers; // 源请求附加头（UA 等）

  /// 配置认证记账（host→Basic 头）：配置地址带账号密码时，配置里
  /// 补全出的干净源地址同 host 请求自动补头（微光 ConfigAuth 同机制）。
  final String authHost;
  final String authHeader;

  /// `assets://` 库目录候选（catLib 源码包落点，resolveAssetModule 文档）。
  final List<String> assetLibDirs;

  /// so 版本指纹（bytecode 缓存键成分，docs/plugin/DR2-OPT-DESIGN.md W7）。
  final String libVersion;

  /// init 消息 config 里携带的中断句柄回报端口键（SendPort，不进 JSON）
  static const interruptPortKey = '__interruptPort';

  /// init 消息 config 里携带的日志回报端口键（SendPort，不进 JSON）
  /// ——worker 把 `[http]` 诊断行发回主进程写进悬浮日志（2.2.34）。
  static const logPortKey = '__logPort';

  const QjsWorkerConfig({
    required this.libPath,
    required this.cacheDir,
    required this.proxyBaseUrl,
    this.memoryLimitMb = 64,
    this.headers = const {},
    this.authHost = '',
    this.authHeader = '',
    this.assetLibDirs = const [],
    this.libVersion = '',
  });

  Map<String, dynamic> toJson() => {
        'libPath': libPath,
        'cacheDir': cacheDir,
        'proxyBaseUrl': proxyBaseUrl,
        'memoryLimitMb': memoryLimitMb,
        'headers': headers,
        'authHost': authHost,
        'authHeader': authHeader,
        'assetLibDirs': assetLibDirs,
        'libVersion': libVersion,
      };

  static QjsWorkerConfig fromJson(Map<dynamic, dynamic> j) => QjsWorkerConfig(
        // toString 兜底：跨 isolate/进程的 map 值可能是 null 或非 String
        //（原 `as String` 在参数缺失时抛 Null 转换异常且无上下文，2026-09-20 实锤）
        libPath: j['libPath']?.toString() ?? '',
        cacheDir: j['cacheDir']?.toString() ?? '',
        proxyBaseUrl: j['proxyBaseUrl']?.toString() ?? '',
        memoryLimitMb: (j['memoryLimitMb'] as num?)?.toInt() ?? 64,
        headers: (j['headers'] as Map?)?.map((k, v) => MapEntry('$k', '$v')) ??
            const {},
        assetLibDirs: (j['assetLibDirs'] as List?)
                ?.map((e) => e.toString())
                .toList(growable: false) ??
            const [],
        libVersion: j['libVersion']?.toString() ?? '',
        authHost: j['authHost']?.toString() ?? '',
        authHeader: j['authHeader']?.toString() ?? '',
      );
}

QjsWorkerConfig? _cfg;

/// 主进程的日志回报端口（_factory 从 config 取；JsHostApi 的 `[http]`
/// 诊断行经此发回主进程写进悬浮日志）。
SendPort? _logPort;

/// Isolate 顶层入口（SpiderRunner.spawn(entryPoint, payload: [port, json])）。
@pragma('vm:entry-point')
void qjsWorkerMain(SendPort sendPort) => runSpiderWorker(sendPort, _factory);

Spider _factory(
    String key, String api, String ext, Map<String, Object?> config) {
  _cfg = QjsWorkerConfig.fromJson(config);
  final lp = config[QjsWorkerConfig.logPortKey];
  if (lp is SendPort) _logPort = lp;
  final cfg = _cfg!;
  final engine = _createEngine(cfg, config);
  return _buildSpider(key, api, cfg, engine);
}

/// 引擎创建后立即上报中断句柄（宿主池的 handlePort）：init 期间（模块
/// 求值、同步 http）宿主也能中断，不必等 init 回包。
QuickjsEngine _createEngine(QjsWorkerConfig cfg, Map<String, Object?> config) {
  final engine = QuickjsEngine.createWith(
    JsEngineConfig(
      memoryLimit: cfg.memoryLimitMb * 1024 * 1024,
      // 栈许可 512MB（2026-09-14 定位实锤）：quickjs 的栈检查基线
      // stack_top 在引擎创建线程记录，而 Dart isolate 会迁移 OS 线程——
      // 跨线程栈地址差随机超过许可线 → 假 stack overflow（调用瞬间爆、
      // 函数体一行未执行；64MB 时偶发、1MB 时必发，9-11 默认 1MB 偶好
      // 属线程未迁移的运气）。512MB 下地址差几乎恒小于许可线不再误触；
      // 真实深递归的防线是 isolate 的 OS 线程栈（~8MB，drpy2 深递归实测
      // 深度在内）+ poisonMarker 强杀链路兜底
      stackSize: 512 * 1024 * 1024,
    ),
    libPath: cfg.libPath,
  );
  final port = config[QjsWorkerConfig.interruptPortKey];
  if (port is SendPort) port.send(engine.interruptHandle);
  return engine;
}

Spider _buildSpider(
    String key, String api, QjsWorkerConfig cfg, QuickjsEngine engine) {
  final http = DartSyncHttpClient(
      authHost: cfg.authHost, authHeader: cfg.authHeader);
  final source = _CacheModuleSource(cfg, http);
  final host = JsHostApi(
    engine: engine,
    siteKey: key,
    http: http,
    storage: _FileKeyValueStore(cfg.cacheDir),
    proxyBaseUrl: cfg.proxyBaseUrl,
    logger: (m) {
      debugLog('[qjs:$key] $m');
      // 诊断（2.2.34）：`[http]` 行发回主进程写进悬浮日志——worker
      // isolate 的 print 到不了主进程 LogBus，悬浮日志导出看不到。
      // 只转 `[http]` 行（状态码诊断），`[file]` 等不转，防噪音。
      if (m.startsWith('[http]')) _logPort?.send('[qjs:$key] $m');
    },
  );
  _installPresetGlobals(
      engine, [File(api).parent.path, _bundledJson5Dir(cfg.cacheDir)]);
  final spider = JsSpider(
    siteKey: key,
    api: api,
    engine: engine,
    modules: source,
    host: host,
    logger: (m) => debugLog('[qjs:$key] $m'),
    assetLibDirs: cfg.assetLibDirs,
  )..initialize();
  return spider;
}

/// 预置全局：pako（→ so zlib 的 C 实现）与 JSON5（官方 UMD 的 global 分支）。
///
/// 在 JsHostApi.install 之后（依赖 http.js shim 的 global 别名）、源模块
/// 求值之前调用——模块顶层即可引用。
/// [json5Dirs] 候选目录按序探测 json5.umd.js：本地 dr2 源命中 api 同目录
/// （ensureBundledDrpy2 解压位）；http 型源（cat/qjs-online，api 是 URL）
/// 由 [_bundledJson5Dir] 回退到 bundle 目录——此前恒缺失只打噪音日志。
/// module/bundle 两条求值通路的 pako/json5 import 均由 TvBoxModuleLoader
/// 的 preset 桩接到这些全局（docs/plugin/DR2-OPT-DESIGN.md W4）。
void _installPresetGlobals(QuickjsEngine engine, List<String> json5Dirs) {
  try {
    engine.evaluate('''
globalThis.pako = {
    gzip: function(d, o) { return zlib.gzip(d, o); },
    ungzip: function(d, o) { return zlib.gunzip(d, o); },
    deflate: function(d, o) { return zlib.zlib(d, o); },
    inflate: function(d) { return zlib.unzip(d); },
    deflateRaw: function(d, o) { return zlib.deflate(d, o); },
    inflateRaw: function(d) { return zlib.inflate(d); },
    unzip: function(d) { return zlib.unzip(d); },
    crc32: function(d, p) { return zlib.crc32(d, p); },
    adler32: function(d, p) { return zlib.adler32(d, p); }
};
''', fileName: 'pako_preset.js');
    for (final dir in json5Dirs) {
      if (dir.isEmpty) continue;
      final umd = File('$dir/json5.umd.js');
      if (umd.existsSync()) {
        engine.evaluate(umd.readAsStringSync(), fileName: 'json5.umd.js');
        return;
      }
    }
    debugLog('[qjs] json5.umd.js 缺失（候选: ${json5Dirs.where((d) => d.isNotEmpty).join(', ')}），JSON5 全局未注入');
  } catch (e) {
    debugLog('[qjs] preset globals 注入失败: $e');
  }
}

/// drpy2 bundle（含 json5.umd.js）解压目录：按 cacheDirFor 布局契约
///（`<appSupport>/js_cache/<key>`）反推 appSupport 下的 qjs_bundled/drpy2。
/// http 型源没有本地 api 目录，JSON5 只能从这里拿。
String _bundledJson5Dir(String cacheDir) {
  try {
    return '${Directory(cacheDir).parent.parent.path}/qjs_bundled/drpy2';
  } catch (_) {
    return '';
  }
}

// print 走 isolate 共享 stdout → logcat I/flutter（stderr 在 Android 不可见）。
// 荣耀等 ROM persist.log.tag=E 会吞掉三方 app 的 I 级日志（真机实锤），
// worker 诊断日志同步落盘到源缓存目录兜底（cacheDir 在 _factory 注入后可用）。
void debugLog(String m) {
  // ignore: avoid_print
  print('[qw] $m');
  try {
    final dir = _cfg?.cacheDir;
    if (dir != null) {
      File('$dir/worker.log').writeAsStringSync(
        '${DateTime.now().toIso8601String()} $m\n',
        mode: FileMode.append,
      );
    }
  } catch (_) {}
}

/// Agent 临时脚本求值 worker（docs/agent/AGENT-DESIGN.md §六，QjsEvalService 专用）。
///
/// 与 [qjsWorkerMain] 的区别：不加载源模块（runSpiderWorker 的 init 强制
/// evaluate 主模块，空 api 必炸），只建引擎 + 裸 eval；协议为独立轻量集：
/// eval（消息自带 config，现场建引擎 + 求值 + console 收集）/ destroy。
///
/// **每次 eval 用全新引擎**：常驻引擎会把模型代码的顶层 const/let 残留进
/// 全局词法环境，第二次 eval 同名声明即 SyntaxError: redeclaration
/// （真机实锤：mimo 连续两轮都写 `const r = req(...)`，第二轮必炸）。
/// 引擎创建毫秒级，工具调用频率低，重建成本可接受；中毒引擎（死递归
/// 爆栈等）也随之自愈。
@pragma('vm:entry-point')
void qjsEvalWorkerMain(SendPort sendPort) {
  final commands = ReceivePort();
  sendPort.send(commands.sendPort);
  // 上一轮 eval 引擎延迟释放（0.0.51 隔离 eval 中断句柄安全）：
  // 宿主超时/取消时按句柄置中断旗，引擎若已在 eval 返回后
  // 立即 dispose，句柄即悬垂指针。保留到下一轮 eval 开始或
  // destroy 时才释放，句柄在宿主发 destroy 前恒有效。
  QuickjsEngine? lastEngine;

  commands.listen((raw) {
    if (raw is! Map) return;
    final reply = raw['reply'] as SendPort?;
    void answer(Object? value) =>
        reply?.send(<String, Object?>{'value': value});

    switch (raw['cmd']) {
      case 'eval':
        final cfgRaw = raw['config'];
        if (cfgRaw is! Map) {
          reply?.send(<String, Object?>{'error': '缺少引擎配置'});
          break;
        }
        final cfg = QjsWorkerConfig.fromJson(cfgRaw.cast<String, Object?>());
        _cfg = cfg;
        try {
          lastEngine?.dispose();
        } catch (_) {}
        lastEngine = null;
        final eng = QuickjsEngine.createWith(
          JsEngineConfig(
            memoryLimit: cfg.memoryLimitMb * 1024 * 1024,
            stackSize: 64 * 1024 * 1024,
          ),
          libPath: cfg.libPath,
        );
        lastEngine = eng;
        // 中断句柄回报（隔离 eval 超时/取消用；常驻 eval 不传
        // 此端口，行为不变）
        final interruptPort = cfgRaw[QjsWorkerConfig.interruptPortKey];
        if (interruptPort is SendPort) {
          interruptPort.send(eng.interruptHandle);
        }
        try {
          // 装宿主 API（同步 req/local 存取）——Agent 脚本具备抓网页/调
          // 本机网关接口的能力，纯裸引擎只能做无 IO 计算
          JsHostApi(
            engine: eng,
            siteKey: '__agent__',
            http: DartSyncHttpClient(
                authHost: cfg.authHost, authHeader: cfg.authHeader),
            storage: _FileKeyValueStore(cfg.cacheDir),
            proxyBaseUrl: cfg.proxyBaseUrl,
            logger: (m) => debugLog('[agent-eval] $m'),
          ).install();
          // JSON5 预置目录（bugfix 2026-09-30：旧代码此处误传 cacheDir，
          // json5.umd.js 恒缺失）。eval 场景无源 api 路径可推，按 cacheDir
          // 恒为 <appSupport>/js_cache/<key>（cacheDirFor 布局契约）反推
          // appSupport 下的 drpy2 bundle 解压目录；目录未生成时保持原状
          // 静默缺失（_installPresetGlobals 兜底），不引入新炸点
          _installPresetGlobals(eng, [_bundledJson5Dir(cfg.cacheDir)]);
          final log = StringBuffer();
          eng.setConsoleSink(log.writeln);
          try {
            final r = eng.evaluate(
                raw['script'] as String? ?? '',
                fileName:
                    'agent_eval_${DateTime.now().microsecondsSinceEpoch}.js');
            eng.executePendingJobs();
            answer(<String, Object?>{
              'result': r?.toString(),
              'log': log.toString(),
            });
          } catch (e, s) {
            reply?.send(<String, Object?>{
              'error': '$e',
              'stack': '$s',
              'log': log.toString(),
            });
          }
        } catch (e, s) {
          reply?.send(<String, Object?>{'error': '$e', 'stack': '$s'});
        }
        // 引擎不立即释放：见 lastEngine 注释（中断句柄安全），
        // 下一轮 eval / destroy 时释放
        break;

      case 'destroy':
        try {
          lastEngine?.dispose();
        } catch (_) {}
        lastEngine = null;
        commands.close();
        break;

      default:
        answer(null);
    }
  });
}

/// 模块源：本地缓存优先 + 未命中同步下载（docs/plugin/QJS-PLUGIN-DESIGN.md §5.4）。
///
/// 对 ModuleSource 接口注释「网络下载须在引擎初始化前完成」的有意偏离：
/// cat 源依赖树不可静态枚举，且 loadSync 发生在 worker isolate 的 FFI 栈内，
/// DartSyncHttpClient 的握手辅助 isolate 是新 spawn 的，可正常工作。
/// 原版 TVBox FileUtils.loadModule 本就是同步下载，语义一致。
class _CacheModuleSource implements ModuleSource {
  _CacheModuleSource(this._cfg, this._http);

  final QjsWorkerConfig _cfg;
  final DartSyncHttpClient _http;
  final _cache = <String, String?>{};

  /// 相对模块名 → 绝对 URL 或本地路径。
  /// [base] 为主模块地址（api），用于解析相对路径。
  String _resolve(String name, String? base) {
    if (name.startsWith('http://') || name.startsWith('https://')) return name;
    // 本地绝对路径原样（assets:// 解析产物 / loader 的 `/` 语义）：http base
    // 下 Uri.resolve 会把绝对路径拼回网关 URL，本地分支会拼成父目录串——
    // 两种 base 都必须短路（module_loader normalizeName 早有此语义，此处对齐）
    if (name.startsWith('/')) return name;
    // assets:// 协议（cat 生态库导入，resolveAssetModule 文档）；未装库包
    // 返回 null 时走下方协议短路
    final asset = resolveAssetModule(name, _cfg.assetLibDirs);
    if (asset != null) return asset;
    // 其余协议说明符（assets:// 未命中 catLib、file://、data:…）原样：
    // **禁止拼 base**——拼接产物 `http://host/cat/assets://…` 是无效 URL，
    // 会被当网络请求下载 404 → 空模块 → "Could not find export" 误导报错
    // （2026-10-15 真机实锤，tvbox_core isProtocolModuleSpec 同款）
    if (isProtocolModuleSpec(name)) {
      hintMissingAssetModule(
          name, (m) => debugLog('[qjs] $m'), _cfg.assetLibDirs);
      return name;
    }
    if (base == null) return name;
    if (!base.startsWith('http')) {
      // 本地源：相对 base 所在目录
      final dir = File(base).parent.path;
      final clean = name.replaceAll('./', '/');
      return '$dir${clean.startsWith('/') ? '' : '/'}$clean';
    }
    final b = Uri.parse(base);
    return b.resolve(name).toString();
  }

  /// 缓存文件名：URL 用 sha1 前缀 + 净化尾段，本地路径直接用原路径。
  String _cachePath(String resolved) {
    if (!resolved.startsWith('http')) return resolved;
    final digest = crypto.sha1.convert(utf8.encode(resolved)).toString();
    final tail = resolved.split('?').first.split('/').where((s) => s.isNotEmpty).last;
    final safe = tail.replaceAll(RegExp(r'[^\w.\-\u4e00-\u9fa5]'), '_');
    return '${_cfg.cacheDir}/${digest}_$safe';
  }

  /// .bb 缓存路径：内容路径 + so 版本指纹后缀（quickjs bytecode 无跨版本
  /// 兼容保证——插件升级/so 更换后旧缓存键失配自动失效，native 不会拿到
  /// 旧版本字节码，docs/plugin/DR2-OPT-DESIGN.md W7）。cacheDir 外的内容（sdcard
  /// 只读源目录）落本源 cacheDir，键 = 路径 hash。
  String _bytecodePath(String resolved) {
    final base = _cachePath(resolved);
    final suffix = '.bb.${_cfg.libVersion}';
    if (base.startsWith(_cfg.cacheDir)) return '$base$suffix';
    final digest = crypto.sha1.convert(utf8.encode(base)).toString();
    return '${_cfg.cacheDir}/bb_$digest$suffix';
  }

  @override
  String? loadSync(String name) {
    // init 主模块：api 即主模块地址（_base 由本类在首次调用时记忆）
    final resolved = _resolve(name, _base);
    _base ??= resolved.startsWith('http') ? resolved : null;
    if (_cache.containsKey(resolved)) return _cache[resolved];
    final path = _cachePath(resolved);
    final f = File(path);
    if (f.existsSync()) {
      // 远程模块 7 天有效（AVBox setCache(604800) 同款）：过期不读旧文件，
      // 往下走重新下载；下载失败返回空模块（原有逻辑），不吃旧内容。
      if (!resolved.startsWith('http') ||
          !isRemoteModuleCacheExpired(f)) {
        final c = f.readAsStringSync();
        _cache[resolved] = c;
        return c;
      }
    }
    if (!resolved.startsWith('http')) return null;
    final res = _http.execute(SyncHttpRequest(
      url: resolved,
      headers: _cfg.headers,
      timeoutMs: 15000,
    ));
    if (res.status != 200) {
      debugLog('[qjs] 模块下载失败 $resolved status=${res.status}');
      // 3.0.3：失败不记死——此前缓存 null 使同一 worker 内重试恒失败
      //（验证刚补上/网络恢复后也救不回来），不缓存允许下次调用重下
      return null;
    }
    final content = res.contentAsString;
    try {
      Directory(_cfg.cacheDir).createSync(recursive: true);
      f.writeAsStringSync(content, flush: true);
    } catch (_) {}
    _cache[resolved] = content;
    return content;
  }

  String? _base;

  @override
  void save(String name, String content) {}

  @override
  void saveBytecode(String name, Uint8List bytecode) {
    try {
      final resolved = _resolve(name, _base);
      File(_bytecodePath(resolved)).writeAsBytesSync(bytecode, flush: true);
    } catch (_) {}
  }

  @override
  Uint8List? loadBytecode(String name) {
    try {
      final resolved = _resolve(name, _base);
      // 远程模块过期时不返回旧字节码：逼 getModuleBytecode 走 loadSync
      // 重新下载并重编译，否则 7 天刷新永远生效不了（.bb 先于源码被命中）。
      if (resolved.startsWith('http')) {
        final src = File(_cachePath(resolved));
        if (!src.existsSync() || isRemoteModuleCacheExpired(src)) return null;
      }
      final f = File(_bytecodePath(resolved));
      return f.existsSync() ? f.readAsBytesSync() : null;
    } catch (_) {
      return null;
    }
  }
}

/// JS `local` 存储：json 落盘（量小写频低，docs/plugin/QJS-PLUGIN-DESIGN.md §5.5）。
/// 与 Node 桥接同文件共享（审计中等项）：旧版内存镜像只加载
/// 一次、整表写回，Node 侧新写的值会被陈旧镜像覆盖全丢，
/// 非原子写还可能撕裂文件被当空表。现行协议两边一致：
/// 跨进程 .lock 目录互斥（mkdir 原子占锁、陈旧锁 5s 抢占）、
/// 写前锁内重读磁盘合并本次增量、临时文件+rename 原子落位、
/// 读时按 mtime/大小感知外部变更重载、损坏文件先备份。
class _FileKeyValueStore implements KeyValueStore {
  _FileKeyValueStore(this._dir);

  final String _dir;
  Map<String, String> _mem = {};
  String _stamp = '';

  static const _maxBytes = 8 * 1024 * 1024;

  File get _file => File('$_dir/local_store.json');
  Directory get _lockDir => Directory('$_dir/local_store.json.lock');

  String _currentStamp() {
    try {
      if (!_file.existsSync()) return '';
      final st = _file.statSync();
      return '${st.modified.millisecondsSinceEpoch}:${st.size}';
    } catch (_) {
      return '';
    }
  }

  Map<String, String> _readDisk() {
    try {
      if (!_file.existsSync() || _file.lengthSync() > _maxBytes) return {};
      final text = _file.readAsStringSync();
      if (text.trim().isEmpty) return {};
      final raw = jsonDecode(text);
      if (raw is! Map) return {};
      return {
        for (final e in raw.entries) e.key.toString(): e.value.toString(),
      };
    } catch (_) {
      try {
        _file.renameSync(
            '${_file.path}.corrupt-${DateTime.now().millisecondsSinceEpoch}');
      } catch (_) {}
      return {};
    }
  }

  void _reloadIfChanged() {
    final stamp = _currentStamp();
    if (stamp == _stamp) return;
    _mem = _readDisk();
    _stamp = _currentStamp();
  }

  void _withLock(void Function() fn) {
    var locked = false;
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    while (DateTime.now().isBefore(deadline)) {
      try {
        // 非 recursive：已存在必须抛错才是原子占锁
        _lockDir.createSync();
        locked = true;
        break;
      } catch (_) {
        try {
          final age = DateTime.now().difference(_lockDir.statSync().modified);
          if (age > const Duration(seconds: 5)) {
            _lockDir.deleteSync();
            continue;
          }
        } catch (_) {}
        sleep(const Duration(milliseconds: 10));
      }
    }
    try {
      fn();
    } finally {
      if (locked) {
        try {
          _lockDir.deleteSync();
        } catch (_) {}
      }
    }
  }

  void _applyAndPersist(String fullKey, String? value) {
    try {
      Directory(_dir).createSync(recursive: true);
      _withLock(() {
        // 锁内重读磁盘再合并本次增量：另一引擎刚写的值不丢
        final merged = _readDisk();
        if (value == null) {
          merged.remove(fullKey);
        } else {
          merged[fullKey] = value;
        }
        final text = jsonEncode(merged);
        if (text.length <= _maxBytes) {
          final tmp = File('${_file.path}.tmp-qjs');
          tmp.writeAsStringSync(text, flush: true);
          tmp.renameSync(_file.path);
        }
        _mem = merged;
        _stamp = _currentStamp();
      });
    } catch (_) {}
  }

  @override
  String get(String id, String key, {String defaultValue = ''}) {
    _reloadIfChanged();
    return _mem['$id|$key'] ?? defaultValue;
  }

  @override
  void set(String id, String key, String value) {
    if (value.length > 1024 * 1024) return;
    _applyAndPersist('$id|$key', value);
  }

  @override
  void delete(String id, String key) {
    _applyAndPersist('$id|$key', null);
  }
}
