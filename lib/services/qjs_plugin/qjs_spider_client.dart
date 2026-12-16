import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show debugPrint;

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/diag/detail_trace.dart';
import 'package:ds_player/services/qjs_plugin/node_engine_client.dart';
import 'package:ds_player/services/qjs_plugin/qjs_engine_ipc.dart';
import 'package:ds_player/services/qjs_plugin/qjs_runner_pool.dart';
import 'package:ds_player/utils/extension/num_ext.dart' show toIntOrNull;
import 'package:ds_player/utils/json_utils.dart';

/// QJS 源客户端：与 T4Client/PySpiderClient 六方法同构（对外返回同构
/// 结构，调用点无感，docs/plugin/QJS-PLUGIN-DESIGN.md §6.3）。
/// 实际执行在 QjsRunnerPool 的 worker isolate（Spider 协议名）。
///
/// Node 兜底（xu 定）：QuickJS 抛异常/超时/引擎起不来时自动换 Node
/// 重跑（[_withNodeFallback]），空结果不算失败不触发；Node 跑通一次
/// 的源记住（NodeEngineChoice），下次直接走 Node。Node 也失败时
/// 上抛原 QuickJS 错误，不吞、不换错误面。桌面无 arm64 libnode，
/// 恒走 QuickJS 原路径。
class QjsSpiderClient {
  QjsSpiderClient(this.site);
  final T4Site site;

  /// 后端分派（进程隔离 §二 平台边界）：Android → :qjs 进程 IPC；
  /// 桌面 → 进程内 pool（冻结条款）。方法集同构，此处是唯一分叉点。
  final _pool = QjsRunnerPool.instance;
  QjsIpcSession get _ipc => QjsIpcSession.instance;

  /// IPC → 进程内 pool 的可回落分派：IPC 基础设施不可用时（模拟器 ABI
  /// 不匹配/引擎拉不起来）一次性降级到进程内，保证源始终可用。
  /// 「源自身报错」不触发降级（照常上抛）。
  Future<String> _dispatch(
    Future<String> Function() viaIpc,
    Future<String> Function() viaPool,
  ) async {
    if (!QjsBackend.useIpc || QjsBackend.ipcUnavailable) return viaPool();
    try {
      return await viaIpc();
    } on QjsIpcUnavailable catch (e) {
      QjsBackend.markIpcUnavailable('$e');
      return viaPool();
    }
  }

  NodeSpiderClient get _node => NodeSpiderClient(site);

  /// 记住走 Node 后连续空结果/连续失败计数（身份+方法键，
  /// 审计小项计数混算：home 空 + search 空 + detail 空不能
  /// 凑满忘记忆）：单次空结果可能是合法无结果，不立刻忘；
  /// 同方法连续多次且 QuickJS 能跑通，说明记忆已不成立，
  /// 忘掉回 QuickJS，不永久直走 Node 拿空（审计严重项）。
  /// 失败同理迟滞，防 Node/QJS 每调用来回横跳双付成本。
  static final _nodeEmptyStreak = <String, int>{};
  static final _nodeFailStreak = <String, int>{};
  static const _forgetAfterStreak = 3;

  String get _identity => NodeEngineChoice.identityOf(site);

  String _streakKey(String method) => '$_identity\n$method';

  void _forgetNode() {
    final prefix = '$_identity\n';
    _nodeEmptyStreak.removeWhere((k, _) => k.startsWith(prefix));
    _nodeFailStreak.removeWhere((k, _) => k.startsWith(prefix));
    NodeEngineChoice.forget(site);
  }

  static void _bumpStreak(Map<String, int> table, String key) {
    table[key] = (table[key] ?? 0) + 1;
    while (table.length > 512) {
      table.remove(table.keys.first);
    }
  }

  /// Node 兜底路由（单一收口，六方法 + action/proxy 共用）：
  /// - 记住的判据是语义非空（[isSemanticallyEmptyResult]）：
  ///   `{"list":[]}`、错误页文本、缺方法都不记记忆（审计严重
  ///   项：旧版只认空串/`{}`，语义空被误记跑通、永久直走
  ///   Node 拿空）。
  /// - 已记住：Node 先跑。非空直接返回；空结果回 QuickJS 核对，
  ///   QuickJS 非空说明源已能在 QuickJS 跑，忘记忆返回其结果；
  ///   两边都空累计空计数（QuickJS 仍抛错时不累计——Node 是
  ///   唯一能跑的引擎，空结果多半合法）、连续 3 次忘记忆；
  ///   Node 抛错回 QuickJS，仅 QuickJS 非空跑通才累计失败
  ///   计数、连续 3 次忘记忆（两边都失败是源站问题，不忘）。
  /// - 未记住：QuickJS 先跑（空结果不触发兜底，xu 定）；抛错
  ///   换 Node，Node 语义非空才记记忆，Node 空结果原样返回
  ///   不记，Node 也失败上抛原 QuickJS 错误。
  /// - [sideEffect]（action/proxy）：任一引擎已派出执行后失败
  ///   不换另一引擎重跑（防重复提交/一次性 token 重复消费）；
  ///   只有派出前就不可用（NodeUnavailable 本体、QuickJS 引擎
  ///   起不来/初始化失败）才允许换引擎。
  Future<T> _withNodeFallback<T>(
    String method,
    Future<T> Function() viaQjs,
    Future<T> Function() viaNode,
    bool Function(T result) isEmpty, {
    bool sideEffect = false,
  }) async {
    if (!Platform.isAndroid) return viaQjs();
    if (NodeEngineChoice.isRemembered(site)) {
      try {
        final result = await viaNode();
        if (!isEmpty(result)) {
          _nodeEmptyStreak.remove(_streakKey(method));
          _nodeFailStreak.remove(_streakKey(method));
          return result;
        }
        // Node 拿空：回 QuickJS 核对（sideEffect 时空结果说明
        // Node 已执行完，不重跑 QuickJS 副作用，直接返回空）
        if (sideEffect) return result;
        try {
          final qjsResult = await viaQjs();
          if (!isEmpty(qjsResult)) {
            debugPrint('[node] ${site.key} Node 空结果而 QuickJS 非空，忘记忆');
            _forgetNode();
            return qjsResult;
          }
        } catch (_) {
          // QuickJS 仍抛错：Node 是唯一能跑的引擎，空结果多半
          // 合法无结果，不累计空计数、不忘记忆
          _nodeEmptyStreak.remove(_streakKey(method));
          return result;
        }
        _bumpStreak(_nodeEmptyStreak, _streakKey(method));
        final streak = _nodeEmptyStreak[_streakKey(method)] ?? 0;
        if (streak >= _forgetAfterStreak) {
          debugPrint('[node] ${site.key} Node 连续 $streak 次空结果，忘记忆');
          _forgetNode();
        }
        return result;
      } catch (nodeError) {
        if (nodeError is NodeMissingMethod) {
          // 缺方法不是跑通也不是失败：回 QuickJS 拿它的结果，
          // 记忆保留（其它方法可能确实只有 Node 能跑）
          return viaQjs();
        }
        debugPrint('[node] ${site.key} 已记住走 Node 但失败，回 QuickJS: $nodeError');
        final transient = nodeError is NodeUnavailable;
        if (sideEffect && !transient) rethrow;
        if (sideEffect && nodeError is NodeProcessDied) rethrow;
        try {
          final qjsResult = await viaQjs();
          // 仅 QuickJS 非空跑通才累计 Node 失败：两边都失败/
          // 都空是源站问题，忘记忆只会让下次再付 QuickJS 失败
          if (!transient && !isEmpty(qjsResult)) {
            _bumpStreak(_nodeFailStreak, _streakKey(method));
            final streak = _nodeFailStreak[_streakKey(method)] ?? 0;
            if (streak >= _forgetAfterStreak) {
              debugPrint('[node] ${site.key} Node 连续 $streak 次失败，忘记忆');
              _forgetNode();
            }
          }
          return qjsResult;
        } catch (qjsError) {
          if (nodeError is NodeUnavailable &&
              nodeError is! NodeProcessDied) {
            rethrow;
          }
          throw nodeError;
        }
      }
    }
    try {
      return await viaQjs();
    } catch (qjsError) {
      if (sideEffect && !_qjsFailedBeforeDispatch(qjsError)) rethrow;
      try {
        final result = await viaNode();
        if (!isEmpty(result)) {
          NodeEngineChoice.remember(site);
          DetailTrace.line('node-fallback-ok', 'site=${site.name}');
          debugPrint('[node] ${site.key} QuickJS 失败后 Node 非空跑通，已记住');
        } else {
          debugPrint('[node] ${site.key} Node 兜底返回空结果，不记记忆');
        }
        return result;
      } catch (nodeError) {
        debugPrint('[node] ${site.key} Node 兜底也失败: $nodeError');
        throw qjsError;
      }
    }
  }

  /// QuickJS 错误是否发生在方法派出前（引擎起不来/源初始化
  /// 失败/规则拉取失败）：这类错误下 action/proxy 本体没执行
  /// 过，换 Node 重跑无副作用风险。方法执行中抛错/超时不在
  /// 此列；引擎进程崩溃也不在——崩溃可能发生在 action 执行
  /// 中途，换引擎重跑会重复提交（审计中等项 sideEffect 漏口）。
  static bool _qjsFailedBeforeDispatch(Object e) {
    final t = '$e';
    return t.contains('引擎不可用') ||
        t.contains('引擎进程启动失败') ||
        t.contains('源初始化失败') ||
        t.contains('规则源拉取失败');
  }

  /// 语义空判定（审计严重项）：六方法结果按消费形态判——
  /// `{"list":[]}`、错误码对象、错误页 HTML/纯文本都算空，
  /// 不记 Node 记忆、不当跑通。home 认分类或推荐列表，
  /// play 认 url/urls，其余认 list 里有带标识的条目。
  static bool isSemanticallyEmptyResult(String method, String r) {
    final t = r.trim();
    if (t.isEmpty || t == '{}' || t == '[]' || t == 'null') return true;
    var parsed = JsonUtils.parse(t);
    // 双重编码的 JSON 字符串再解一层
    if (parsed is String) parsed = JsonUtils.parse(parsed.trim());
    if (parsed is List) {
      return !_listHasMeaningfulEntry(parsed);
    }
    if (parsed is! Map) return true;
    final map = parsed;
    if (method == 'play') {
      bool hasUrl(Object? v) =>
          (v is String && v.trim().isNotEmpty) ||
          (v is List &&
              v.any((e) => e is String && e.trim().isNotEmpty));
      return !(hasUrl(map['url']) ||
          hasUrl(map['play_url']) ||
          hasUrl(map['urls']));
    }
    if (method == 'home') {
      final classes = map['class'];
      if (classes is List && _listHasMeaningfulEntry(classes)) return false;
    }
    final list = map['list'];
    return !(list is List && _listHasMeaningfulEntry(list));
  }

  static bool _listHasMeaningfulEntry(List<dynamic> list) {
    const idKeys = [
      'vod_id',
      'vodId',
      'vod_name',
      'vod_play_url',
      'type_id',
      'type_name',
      'id',
      'name',
    ];
    for (final e in list) {
      if (e is! Map) continue;
      for (final k in idKeys) {
        final v = e[k];
        if (v != null && v.toString().trim().isNotEmpty) return true;
      }
    }
    return false;
  }

  bool Function(String) _emptyOf(String method) =>
      (r) => isSemanticallyEmptyResult(method, r);

  Future<String> _home(bool filter) => _withNodeFallback(
        'home',
        () => _dispatch(
          () => _ipc.homeContent(site, filter),
          () => _pool.homeContent(site, filter),
        ),
        () => _node.homeContent(filter),
        _emptyOf('home'),
      );
  Future<String> _homeVideo() => _withNodeFallback(
        'homeVod',
        () => _dispatch(
          () => _ipc.homeVideoContent(site),
          () => _pool.homeVideoContent(site),
        ),
        () => _node.homeVideoContent(),
        _emptyOf('homeVod'),
      );
  Future<String> _category(String tid, String pg, Map<String, String> ext) =>
      _withNodeFallback(
        'category',
        () => _dispatch(
          () => _ipc.categoryContent(site, tid, pg, true, ext),
          () => _pool.categoryContent(site, tid, pg, true, ext),
        ),
        () => _node.categoryContent(tid, pg, true, ext),
        _emptyOf('category'),
      );
  Future<String> _detail(List<String> ids) => _withNodeFallback(
        'detail',
        () => _dispatch(
          () => _ipc.detailContent(site, ids),
          () => _pool.detailContent(site, ids),
        ),
        () => _node.detailContent(ids),
        _emptyOf('detail'),
      );
  Future<String> _search(String kw, String pg) => _withNodeFallback(
        'search',
        () => _dispatch(
          () => _ipc.searchContent(site, kw, false, pg),
          () => _pool.searchContent(site, kw, false, pg),
        ),
        () => _node.searchContent(kw, false, pg),
        _emptyOf('search'),
      );
  Future<String> _play(String flag, String url) => _withNodeFallback(
        'play',
        () => _dispatch(
          () => _ipc.playerContent(site, flag, url),
          () => _pool.playerContent(site, flag, url),
        ),
        () => _node.playerContent(flag, url),
        _emptyOf('play'),
      );

  /// 预热（2.1.2）：拉起该源的 QJS worker（IPC 路拉起 :qjs 引擎进程 +
  /// 开会话；进程内路 spawn + init worker），不发任何爬虫调用。
  /// IPC 不可用时同 [_dispatch] 口径回落进程内；失败上抛由调用方静默。
  Future<void> warmup() async {
    // 已记住走 Node 的源预热 Node 会话；未记住只预热 QuickJS，
    // 预热失败不触发兜底（投机性预热不该为没打开的源拉 Node）
    if (Platform.isAndroid && NodeEngineChoice.isRemembered(site)) {
      await _node.open();
      return;
    }
    if (!QjsBackend.useIpc || QjsBackend.ipcUnavailable) {
      await _pool.init(site);
      return;
    }
    try {
      await _ipc.open(site);
    } on QjsIpcUnavailable catch (e) {
      QjsBackend.markIpcUnavailable('$e');
      await _pool.init(site);
    }
  }

  /// 首页：home(filter) + homeVod() 并行，list 缺失时用 homeVod 补。
  Future<({List<T4Category> classes, Map<String, List<T4FilterGroup>> filters,
          List<T4Vod> list})>
      home() async {
    final homeJson = await _invokeMap(() => _home(true), 'homeContent');
    final classes = (homeJson?['class'] as List? ?? [])
        .map((e) => T4Category.fromJson(Map<String, dynamic>.from(e)))
        .toList();
    final filters = <String, List<T4FilterGroup>>{};
    final rawFilters = homeJson?['filters'];
    if (rawFilters is Map) {
      rawFilters.forEach((tid, groups) {
        if (groups is List) {
          filters[tid.toString()] = groups
              .map((g) => T4FilterGroup.fromJson(Map<String, dynamic>.from(g)))
              .toList();
        }
      });
    }
    var list = _parseVodList(homeJson?['list']);
    if (list.isEmpty) {
      // 推荐补拉失败只丢推荐、不丢分类（腾腾实锤 2026-12-10）：drpy2
      // homeVod 要抓源站首页，弱网超时/抓取抛错时此前整份 home() 作废，
      // 已拿到的 class 一起丢、首页只剩「暂无推荐内容」且分类全无。
      // VM 实测同一规则 home 返回 7 个分类、homeVod 空 list，分类本身
      // 没坏——失败点在补拉这一步，兜底后分类照常出、点分类走一级。
      try {
        final vodJson = await _invokeMap(_homeVideo, 'homeVideoContent');
        list = _parseVodList(vodJson?['list']);
      } on Object catch (_) {
        list = <T4Vod>[];
      }
    }
    return (classes: classes, filters: filters, list: list);
  }

  Future<T4Page> category({
    required String tid,
    int pg = 1,
    Map<String, String> ext = const {},
  }) async {
    final json = await _invokeMap(
        () => _category(tid, '$pg', ext), 'categoryContent');
    final list = _parseVodList(json?['list']);
    final hasNext = _resolveHasNext(json, list, pg);
    return T4Page(
      list: list,
      page: pg,
      hasNext: hasNext,
      style: T4CardStyle.fromStyleJson(json?['style']),
    );
  }

  Future<T4Vod?> detail(String vodId) async {
    final json = await _invokeMap(() => _detail([vodId]), 'detailContent');
    final list = _parseVodList(json?['list']);
    for (final vod in list) {
      if (vod.vodId == vodId) return vod;
    }
    return list.isEmpty ? null : list.first;
  }

  Future<T4Page> search(String keyword, {int pg = 1}) async {
    final json =
        await _invokeMap(() => _search(keyword, '$pg'), 'searchContent');
    final list = _parseVodList(json?['list']);
    return T4Page(list: list, page: pg, hasNext: _resolveHasNext(json, list, pg));
  }

  /// 播放：playerContent 原始 JSON 直接进 PlayResolver 管线（TVBox 形态，
  /// hipy py 源同血统——parse/playUrl/url/header 字段）。
  Future<Map<String, dynamic>?> playRaw({
    required String playUrl,
    String flag = '',
  }) =>
      _invokeMap(() => _play(flag, playUrl), 'playerContent');

  /// 代理请求（网关 /proxy 转发，docs/infra/LOCAL-PROXY-MCP-DESIGN.md §4.3）。
  /// 返回 [status, contentType, body, headers?] 四元组。
  Future<List?> proxyLocal(Map<String, String> params) =>
      _withNodeFallback(
        'proxy',
        () async {
          if (!QjsBackend.useIpc || QjsBackend.ipcUnavailable) {
            return _pool.proxyLocal(site, params);
          }
          try {
            return await _ipc.proxyLocal(site, params);
          } on QjsIpcUnavailable catch (e) {
            QjsBackend.markIpcUnavailable('$e');
            return _pool.proxyLocal(site, params);
          }
        },
        () => _node.proxyLocal(params),
        // 错误状态的 body（错误页）不算跑通、不记记忆；已记住
        // 时 sideEffect 直接返回该结果，不换引擎重跑
        (r) =>
            r == null ||
            r.isEmpty ||
            (r.length > 2 && r[2] == null) ||
            (int.tryParse('${r[0]}') ?? 200) >= 400,
        sideEffect: true,
      );

  /// 源内动作（T4Client.action 的 qjs 分支）：走 action 档位。
  Future<String?> action(String action) => _withNodeFallback(
        'action',
        () async {
          if (!QjsBackend.useIpc || QjsBackend.ipcUnavailable) {
            return _pool.action(site, action);
          }
          try {
            return await _ipc.action(site, action);
          } on QjsIpcUnavailable catch (e) {
            QjsBackend.markIpcUnavailable('$e');
            return _pool.action(site, action);
          }
        },
        () => _node.action(action),
        (r) => r == null || r.trim().isEmpty,
        sideEffect: true,
      );

  // ============ 内部 ============

  /// 统一调用口 + 追踪（2.2.59 取证：QJS 调用此前不进
  /// last-detail-trace，腾腾首页空白无据可查）。记 call-start /
  /// call-returned(len) / call-throw(错误原文)，与 jar 侧同口径。
  Future<Map<String, dynamic>?> _invokeMap(
      Future<String> Function() fn, String method) async {
    DetailTrace.line('call-start', '$method site=${site.name}');
    final sw = Stopwatch()..start();
    try {
      final raw = await fn();
      DetailTrace.line('call-returned',
          '$method ms=${sw.elapsedMilliseconds} len=${raw.length} empty=${raw.isEmpty}');
      if (raw.isEmpty) return null;
      return JsonUtils.parseMap(raw);
    } catch (e) {
      DetailTrace.line(
          'call-throw', '$method ms=${sw.elapsedMilliseconds} $e');
      rethrow;
    }
  }

  List<T4Vod> _parseVodList(dynamic raw) {
    if (raw is! List) return [];
    return raw
        .map((e) =>
            T4Vod.fromJson(Map<String, dynamic>.from(e as Map)))
        .where((v) => v.isValid)
        .toList();
  }

  bool _resolveHasNext(Map<String, dynamic>? json, List<T4Vod> list, int pg) {
    if (json == null) return false;
    final pagecount =
        toIntOrNull(json['pagecount']) ?? toIntOrNull(json['totalPages']);
    if (pagecount != null) return pg < pagecount;
    if (list.isEmpty) return false;
    final limit = toIntOrNull(json['limit']) ?? toIntOrNull(json['pagesize']);
    final total = toIntOrNull(json['total']);
    if (limit != null && limit > 0 && total != null) return pg * limit < total;
    return true;
  }
}
