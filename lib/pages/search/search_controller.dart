import 'package:collection/collection.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/common/widgets/vod_card.dart' show VodCardLayout, vodCardLayoutFromPref;
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/pages/search/search_relevance.dart';
import 'package:ds_player/pages/shared/home_site_feed.dart';
import 'package:ds_player/services/t4/t4_client.dart';
import 'package:ds_player/utils/box_backup.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';

/// 单个源的搜索会话状态。翻页防御与 PagedController 同口径
/// （docs/ui/VOD-PAGING-DESIGN.md；AUDIT §H4：新页零新增判底 + 失败可重试）
class SiteSearchState {
  final T4Site site;
  final T4Client client;
  final results = <T4Vod>[].obs;
  final status = 0.obs; // 0=idle 1=loading 2=done 3=error
  final errorMsg = ''.obs;
  bool hasNext = false;
  bool _loadingMore = false;
  int page = 0;
  /// 旧搜索轮取消标记（PERF B1-3）：改词重搜后旧 state 的结果丢弃、
  /// 排队任务不再发出
  bool cancelled = false;

  /// 所属搜索轮次：旧轮结算不得污染新轮聚合/汇总（审计中等项）
  final int round;

  /// 是否占着并发槽（总槽+引擎槽）：取消时立即归还，在途请求
  /// 随后结算时凭此标记防重复归还
  bool slotHeld = false;

  /// 已入队或在途：retry 防重复入队（审计小项）
  bool queuedOrRunning = false;

  /// 触底翻页状态：0 空闲 / 1 加载中 / 2 失败（footer 可重试，分页不判死）
  final loadMoreState = 0.obs;

  SiteSearchState(this.site, {this.round = 0}) : client = T4Client(site);

  /// 翻页防御三件套（对齐 PagedController.loadMore）：
  /// - 空页 / 新页零新增（脏源重复页、恒回第一页）→ 判定翻页到底；
  /// - 失败置 [loadMoreState]=2。失败态一律 no-op：LoadMoreGate 在短列表
  ///   恒触底，放行自动触发就是无限循环（2026-09-25 真机 932 连呼实锤）；
  ///   聚合搜索无 footer 重试，恢复 = 改词重搜或进单源错误态重试
  Future<void> loadMore(String keyword) async {
    if (cancelled || _loadingMore || !hasNext || loadMoreState.value != 0) {
      return;
    }
    _loadingMore = true;
    loadMoreState.value = 1;
    try {
      final res = await client.search(keyword, pg: page + 1);
      // 期间改词/清空取消本轮：结果丢弃，不往已弃 state 里塞
      if (cancelled) {
        loadMoreState.value = 0;
        return;
      }
      if (res.list.isEmpty) {
        hasNext = false;
        loadMoreState.value = 0;
        return;
      }
      final known = results.map((e) => e.vodId).toSet();
      final fresh = res.list.where((e) => !known.contains(e.vodId)).toList();
      if (fresh.isEmpty) {
        // 新页零新增 = 脏源重复页：视为翻页到底（不 page++，保持位置可诊断）
        hasNext = false;
        loadMoreState.value = 0;
        return;
      }
      results.addAll(fresh);
      hasNext = res.hasNext;
      page++;
      loadMoreState.value = 0;
    } catch (_) {
      loadMoreState.value = cancelled ? 0 : 2;
    } finally {
      _loadingMore = false;
    }
  }
}

/// 聚合搜索控制器：并发对生效源执行，并发上限 6；
/// py 源（本地引擎 CPU 重活）额外钳 ≤2、按源轮流（docs/
/// IMAGE-PY-PERF-DEV-PLAN.md T17）
/// ponytail: 简单信号量（数组队列 + 计数）即可
class SearchController extends GetxController {
  final keyword = ''.obs;
  final states = <SiteSearchState>[].obs;

  /// 结果视图：-1 = 全部聚合，>=0 = states 下标
  final selectedIndex = (-1).obs;

  /// 聚合视图的排好序的结果（2.2.16）：按片名与搜索词的相关度排，
  /// 不过滤；单源视图不用它（各源自己顺序）。search() 清空、
  /// 每源结算（_release）重算一次。
  final allEntries = <MapEntry<T4Site, T4Vod>>[].obs;

  /// 聚合搜索结算快照（2.1.27 失败汇总卡 + 状态行）：只在每轮全部
  /// 结算时由 _maybeSettle 更新；重试进行中保持上一轮快照不动，
  /// 结算后一次刷新——卡片读快照，不直接读各源 status，避免
  /// 重试中途数字乱跳
  final summaryVisible = false.obs;
  final summaryDone = 0.obs;
  final summaryTotal = 0.obs;
  final summaryResults = 0.obs;
  final summaryElapsedMs = 0.obs;

  /// 本轮结算时失败的源（快照，顺序 = states 顺序）；空 = 本轮无失败
  final failedSites = <T4Site>[].obs;

  /// 失败源重试进行中：防重复提交，重试结算后由 _maybeSettle 复位
  final retryingFailed = false.obs;

  final searchHistory = <String>[].obs;

  /// 指定搜索源勾选（站点 key），按接口作用域分键持久化
  /// （见 syncSelectionForSheet）。亲手全不选的空列表是明确选择，
  /// 原样保留：搜索时提示未勾选，绝不反转成全选搜全部。
  final selectedKeys = RxList<String>();

  /// 当前勾选所属作用域与「见过」的源 key 集（新增源判定用）：
  /// sync 时与当前接口对齐，亲手编辑时连同勾选一起落盘。
  String _selectionScope = '';
  final Set<String> _knownKeys = {};

  /// 当前不在可搜索集里（被禁用/暂时消失/配置未加载）但此前
  /// 勾选着的源 key：编辑落盘时一并保留，源回来时恢复勾选——
  /// 旧版一次编辑就把它们从 selected 永久抹掉（审计中等项）。
  final Set<String> _dormantSelected = {};

  /// 当前搜索轮次（改词/清空递增）：旧轮结算凭此识别丢弃
  int _round = 0;

  /// 只搜默认源（当前站点），持久化；开启时无视勾选。
  /// 面板里亲手改勾选（全选/全不选/勾选取消）会自动关掉它，
  /// 见 _disableOnlyDefaultForExplicitSelection。
  final onlyDefault = false.obs;

  /// 结果布局：七档点播卡片布局族（按钮+弹窗选择，与热搜/点播同方式；
  /// 网格类=grid/posterLarge/still 走 GridView，其余走 ListView），持久化
  final resultLayout =
      vodCardLayoutFromPref(Pref.searchResultLayout).obs;

  /// 切换结果布局并持久化
  void setResultLayout(VodCardLayout v) {
    if (resultLayout.value == v) return;
    resultLayout.value = v;
    Pref.setSearchResultLayout(v.name);
  }

  /// 热搜布局：list = 横卡列表 / grid = 海报网格 / tag = 热词标签
  final hotLayout = Pref.getHotSearchLayout().obs;

  /// 热搜推荐：首页源的 home 推荐内容（取不到时回退静态热词）。
  /// 注意来源是「首页源」而非点播当前源（首页内容与点播分离）。
  final hot = <T4Vod>[].obs;

  /// 热搜内容所属源（卡片跳详情要带对 site）
  final hotSite = Rxn<T4Site>();

  int _active = 0;
  int _pyActive = 0;
  var _qjsActive = 0;
  var _drpy3Active = 0;
  var _jarActive = 0;
  final List<SiteSearchState> _queue = [];

  /// 本轮聚合搜索开始时间（毫秒 epoch），结算时算用时；非 Rx，
  /// 只在 search() 写、_maybeSettle() 读
  int _searchStartedMs = 0;

  /// 可搜索源（勾选面板与生效源计算共用）。
  /// api 空否只约束 http 源；引擎类源（py-local 的 api 恒空串）不消费 api，
  /// 不得因此挡出聚合搜索。基集 = activeSites：禁用源不参与聚合搜索、
  /// 不出现在指定搜索源面板（SOURCE-CHECK-DESIGN §五消费点 3/4，
  /// msearch 条目跳全局搜索同链覆盖）
  List<T4Site> get searchable => SiteController.to.activeSites
      .where((s) => s.canSearch && (!s.usesHttpApi || s.api.isNotEmpty))
      .toList();

  @override
  void onInit() {
    super.onInit();
    searchHistory.value = GStorage.getSearchHistory();
    syncSelectionForSheet();
    onlyDefault.value = GStorage.getSearchOnlyDefault();
    loadHot();
    // 热搜跟随首页源：首页源变更（含跟随模式下的点播换源）后重拉
    // （ever 监听统一走 HomeSiteFeed，AUDIT §N2）
    HomeSiteFeed.instance.listen(() => loadHot(force: true));
  }

  /// 同步勾选到当前接口作用域（面板打开与每次搜索前都走）：
  /// - 勾选按作用域分键存，切接口互不串选、互不覆盖；
  /// - 该作用域从未亲手编辑过 → 默认全选（只放内存不写盘）；
  /// - 存过选择 → 已勾 ∩ 当前可搜索源，再并上新增源（不在 known
  ///   里的源默认勾选，旧版新增源永远漏搜）；被禁用/暂时消失
  ///   的已勾源进休眠集保留，回来恢复勾选，不被一次编辑抹掉；
  /// - 亲手全不选存的是 selected=[] + known=当时全部源，同步后
  ///   仍为空——搜索提示未勾选，不反转搜全部（审计严重项）。
  /// 旧版全局一份勾选迁入当前作用域（known=当前全部可搜索源，
  /// 保住当时取消勾选的源），其余作用域默认全选。迁移只在
  /// 当前源集非空且与旧勾选有交集时消费：配置未加载时同步
  /// （current 空）或切错作用域时不吞旧勾选（审计小项）。
  void syncSelectionForSheet() {
    final scope = SiteController.to.siteScopeKey;
    final current = searchable.map((s) => s.key).toSet().toList();
    var saved = GStorage.getSearchSelection(scope);
    if (saved == null && current.isNotEmpty) {
      final legacy = GStorage.getLegacySearchSiteKeys();
      if (legacy != null &&
          legacy.isNotEmpty &&
          legacy.any(current.contains)) {
        saved = (selected: legacy, known: current);
        GStorage.setSearchSelection(scope, legacy, current);
        GStorage.clearLegacySearchSiteKeys();
      }
    }
    _selectionScope = scope;
    if (saved == null) {
      _knownKeys
        ..clear()
        ..addAll(current);
      _dormantSelected.clear();
      selectedKeys.value = current;
      return;
    }
    final known = saved.known.toSet();
    final selected = saved.selected.toSet();
    _knownKeys
      ..clear()
      ..addAll(known)
      ..addAll(current);
    _dormantSelected
      ..clear()
      ..addAll(selected.difference(current.toSet()));
    selectedKeys.value = [
      for (final k in current)
        if (selected.contains(k) || !known.contains(k)) k,
    ];
    // 顺带把并入新增源的结果回写？不回写：known 一旦扩到含
    // 新增源，新增源默认勾选就只剩这一次机会；等用户亲手
    // 编辑时 _persistSelection 才把 known 更新到当时全集。
  }

  /// 本次搜索实际生效的源
  List<T4Site> _effectiveSites() {
    final all = searchable;
    if (onlyDefault.value) {
      // 只搜默认源也要过可搜索/禁用过滤（searchable 已含两道）：
      // 当前源不可搜或被禁用时返回空，由 search() 提示，
      // 不绕过过滤硬搜。
      final cur = SiteController.to.current.value;
      if (cur == null) return const [];
      final hit = all.where((s) => s.key == cur.key).toList();
      return hit;
    }
    // 每次搜索前与当前作用域对齐：切接口后内存勾选可能是上一
    // 接口的，控制器创建也可能早于站点配置加载。
    syncSelectionForSheet();
    final selected = selectedKeys.toSet();
    return all.where((s) => selected.contains(s.key)).toList();
  }

  /// 当前源 + 首页源提到队首（2.1.9）：两处都是已热引擎（当前源启动后
  /// 预热过、首页源与热搜同源），首批结果 1 秒内出；其余源顺序与范围
  /// 不变。当前源不在本次生效源里（未勾选/禁用）时跳过，不强行加入；
  /// 两处同源时只放一次。
  List<T4Site> _prioritizeCurrentAndHome(List<T4Site> sites) {
    if (sites.length < 2) return sites;
    final front = <T4Site>[];
    final frontKeys = <String>{};
    for (final s in [
      SiteController.to.current.value,
      SiteController.to.homeSite,
    ]) {
      if (s == null || frontKeys.contains(s.key)) continue;
      final hit = sites.firstWhereOrNull((e) => e.key == s.key);
      if (hit == null) continue;
      frontKeys.add(s.key);
      front.add(hit);
    }
    if (front.isEmpty) return sites;
    return [...front, ...sites.where((s) => !frontKeys.contains(s.key))];
  }

  void search(String kw) {
    kw = kw.trim();
    if (kw.isEmpty) return;
    final sites = _effectiveSites();
    if (sites.isEmpty) {
      SmartDialog.showToast(onlyDefault.value
          ? '当前源不可搜索或已被禁用，请切换源或在「指定搜索源」里选择'
          : '未勾选搜索源，请在「指定搜索源」里选择');
      return;
    }
    keyword.value = kw;
    GStorage.addSearchHistory(kw);
    searchHistory.value = GStorage.getSearchHistory();

    // 新一轮：结算快照复位（搜索中卡片/状态行隐藏，结算后由 _maybeSettle 重算）
    _searchStartedMs = DateTime.now().millisecondsSinceEpoch;
    summaryVisible.value = false;
    failedSites.clear();
    retryingFailed.value = false;

    // 旧轮取消：排队任务清空、在途标记取消并立即归还并发槽
    // （审计中等项：旧版在途旧轮占槽到请求返回，新轮被堵；
    // 引擎内同源串行自有队列，槽位计数不再等它）
    _cancelCurrentRound();
    // 当前源 + 首页源提到队首（2.1.9）：两处都是已热引擎，首批结果
    // 1 秒内出；其余源顺序与范围不变（不改默认搜索范围）
    final ordered = _prioritizeCurrentAndHome(sites);
    states.value = [
      for (final s in ordered) SiteSearchState(s, round: _round),
    ];
    allEntries.clear();
    selectedIndex.value = -1;

    for (final state in states) {
      _enqueue(state);
    }
    _pump();
  }

  /// 取消当前轮：递增轮次、清队列、标记取消、归还在途槽位。
  /// 在途请求随后结算时 _release 凭 slotHeld 防重复归还、
  /// 凭 round 不污染新轮聚合/汇总。
  void _cancelCurrentRound() {
    _round++;
    for (final s in _queue) {
      s.queuedOrRunning = false;
    }
    _queue.clear();
    for (final s in states) {
      s
        ..cancelled = true
        ..queuedOrRunning = false;
      _releaseSlot(s);
    }
  }

  void _releaseSlot(SiteSearchState state) {
    if (!state.slotHeld) return;
    state.slotHeld = false;
    _active--;
    if (state.site.isPy) _pyActive--;
    if (state.site.isQjs) _qjsActive--;
    if (state.site.isDrpy3) _drpy3Active--;
    if (state.site.isJar) _jarActive--;
  }

  /// 入队防重：已入队/在途/已取消/旧轮一律不重复入队
  bool _enqueue(SiteSearchState state) {
    if (state.cancelled ||
        state.queuedOrRunning ||
        state.round != _round) {
      return false;
    }
    state.queuedOrRunning = true;
    _queue.add(state);
    return true;
  }

  /// 持久化当前勾选到当前作用域：selected 原样写盘（空列表也是
  /// 明确选择，绝不清掉反转成默认全选），休眠勾选（禁用/消失
  /// 源）一并保留；known 更新为编辑时见过的全部可搜索源，
  /// 之后新增的源不在 known 里、默认勾选。当前源集为空
  /// （配置未加载）时不落盘，防把已有勾选写空抹掉。
  void _persistSelection() {
    final current = searchable.map((s) => s.key).toList();
    if (current.isEmpty) return;
    _knownKeys.addAll(current);
    GStorage.setSearchSelection(
      _selectionScope.isEmpty
          ? SiteController.to.siteScopeKey
          : _selectionScope,
      {...selectedKeys, ..._dormantSelected}.toList(),
      _knownKeys.toList(),
    );
  }

  /// 亲手编辑前确保勾选已对齐当前作用域（面板打开已 sync，
  /// 这里防切接口后旧作用域勾选被写进新作用域）。
  void _ensureSelectionScope() {
    if (_selectionScope != SiteController.to.siteScopeKey) {
      syncSelectionForSheet();
    }
  }

  /// 用户在「指定搜索源」面板里亲手改了勾选（全选 / 全不选 /
  /// 勾选或取消任一源），说明他要按勾选范围搜——自动关掉
  /// 「只搜默认源」并持久化。否则该开关默认开（未设置 = true）、
  /// 又藏在面板底部，用户全选了仍只搜当前源 1 个、0 结果
  /// （xu 2026-12-16 录屏搜「疾风劲草」实锤）。
  /// 只在亲手改勾选时关：打开面板的 syncSelectionForSheet 不关，
  /// 底部开关本身仍可手动重新打开（setOnlyDefault 不受影响）。
  void _disableOnlyDefaultForExplicitSelection() {
    if (onlyDefault.value) setOnlyDefault(false);
  }

  void setSiteSelected(T4Site site, bool selected) {
    _ensureSelectionScope();
    _disableOnlyDefaultForExplicitSelection();
    selectedKeys.remove(site.key);
    _dormantSelected.remove(site.key);
    if (selected) selectedKeys.add(site.key);
    _persistSelection();
  }

  void selectAllSites() {
    _ensureSelectionScope();
    _disableOnlyDefaultForExplicitSelection();
    selectedKeys.value = searchable.map((s) => s.key).toList();
    _persistSelection();
  }

  void deselectAllSites() {
    _ensureSelectionScope();
    _disableOnlyDefaultForExplicitSelection();
    selectedKeys.clear();
    // 全不选是明确意图：休眠勾选一并清掉，源回来也不复活
    _dormantSelected.clear();
    _persistSelection();
  }

  void setOnlyDefault(bool value) {
    onlyDefault.value = value;
    GStorage.setSearchOnlyDefault(value);
  }

  /// 首页源推荐内容做热搜榜（失败静默，UI 回退静态热词）。
  /// force = 首页源切换后重拉；否则同一源且已有数据时跳过（页面每次进入都调用）
  Future<void> loadHot({bool force = false}) async {
    final site = SiteController.to.homeSite;
    if (site == null) return;
    if (!force &&
        hotSite.value?.key == site.key &&
        hot.isNotEmpty) {
      return;
    }
    hotSite.value = site;
    hot.value = [];
    try {
      // TTL 快照（HomeSiteFeed）：与首页共享同一份 home 数据，不再重复打接口
      final res = await HomeSiteFeed.instance.snapshot(site, force: force);
      // 请求期间首页源又切走了：丢弃过期结果
      if (hotSite.value?.key != site.key) return;
      hot.value = res?.list ?? [];
    } catch (_) {}
  }

  void setHotLayout(String mode) {
    hotLayout.value = mode;
    Pref.setHotSearchLayout(mode);
  }

  void clearKeyword() {
    // 清空即取消本轮（审计中等项：旧版只清 UI，排队/在途
    // 继续占槽跑完、结果还可能回填聚合）
    _cancelCurrentRound();
    keyword.value = '';
    states.clear();
    allEntries.clear();
    selectedIndex.value = -1;
    // 结算快照同步清掉：回搜索首页时卡片/状态行不残留
    summaryVisible.value = false;
    summaryDone.value = 0;
    summaryTotal.value = 0;
    summaryResults.value = 0;
    summaryElapsedMs.value = 0;
    failedSites.clear();
    retryingFailed.value = false;
  }

  void _pump() {
    // 引擎并发可配（2026-10-14 用户需求：插件卡操作列滑块 0-32 默认 8；
    // 0 视为 1 串行）。总闸 8 = 单类上限默认值，dr3 仍结构性串行
    const maxConcurrency = 8;
    final maxPyConcurrency = Pref.pyEngineConcurrency;
    final maxQjsConcurrency = Pref.qjsEngineConcurrency;
    // drpy3 维持 1：Drpy3Service 是单 worker isolate（内含多 host 池），
    // 同步消息循环天然串行——多源涌入即排队超时（多 worker 化是二期）
    const maxDrpy3Concurrency = 1;
    // jar 维持 4：桥侧 JarSpiderBridge 是固定 4 线程池，超了也在桥侧排队；
    // 并行 4 与池子对齐，不额外积压
    const maxJarConcurrency = 4;
    while (_active < maxConcurrency && _queue.isNotEmpty) {
      // 名额已满的源跳过，让后续可跑的源先行；全部满则等待下次 _pump
      var idx = 0;
      while (idx < _queue.length &&
          !_canRun(_queue[idx].site, maxPyConcurrency, maxQjsConcurrency,
              maxDrpy3Concurrency, maxJarConcurrency)) {
        idx++;
      }
      if (idx >= _queue.length) break;
      final state = _queue.removeAt(idx);
      if (state.site.isPy) _pyActive++;
      if (state.site.isQjs) _qjsActive++;
      if (state.site.isDrpy3) _drpy3Active++;
      if (state.site.isJar) _jarActive++;
      _active++;
      state.slotHeld = true;
      _run(state);
    }
  }

  bool _canRun(T4Site site, int maxPy, int maxQjs, int maxDrpy3, int maxJar) {
    if (site.isPy && _pyActive >= maxPy) return false;
    if (site.isQjs && _qjsActive >= maxQjs) return false;
    if (site.isDrpy3 && _drpy3Active >= maxDrpy3) return false;
    if (site.isJar && _jarActive >= maxJar) return false;
    return true;
  }

  Future<void> _run(SiteSearchState state) async {
    if (state.cancelled || state.round != _round) {
      _release(state);
      return;
    }
    state.status.value = 1;
    // 捕获本轮关键词：排队期间改词时旧 state 已取消，不会
    // 拿新词去搜旧 state
    final kw = keyword.value;
    try {
      final page = await state.client.search(kw, pg: 1);
      if (state.cancelled) return; // 旧轮结果丢弃（新轮已接管 UI）
      state
        ..results.value = page.list
        ..hasNext = page.hasNext && page.list.isNotEmpty
        ..page = 1
        ..status.value = 2;
    } catch (e) {
      if (state.cancelled) return;
      state.errorMsg.value = '$e';
      state.status.value = 3;
    } finally {
      _release(state);
    }
  }

  void _release(SiteSearchState state) {
    state.queuedOrRunning = false;
    // 槽位归还凭 slotHeld 防重复（取消时已归还的旧轮在途
    // 请求结算到这里不再重复扣计数）
    _releaseSlot(state);
    _pump();
    // 旧轮结算不污染新轮聚合/汇总
    if (state.round != _round) return;
    // 聚合视图重排（2.2.16）：本轮 states 拼一张按相关度排好的表
    _rebuildAllEntries();
    // 本轮可能刚结算：快照落点（2.1.27）
    _maybeSettle();
  }

  /// 聚合视图重排（2.2.16 排序 → 2.2.18 藏不沾边）：把各源结果拼成一张
  /// 按相关度排好的表，一个字都不沾的（4 档）不进表。只在每源结算时重算
  /// 一次；结果上千条时一次排序也是毫秒级。
  /// 聚合视图不翻页（_allGrid 不调 loadMore），单源翻页不影响这张表。
  void _rebuildAllEntries() {
    final flat = <MapEntry<T4Site, T4Vod>>[];
    for (final s in states) {
      for (final v in s.results) {
        flat.add(MapEntry(s.site, v));
      }
    }
    allEntries.value =
        sortSearchEntries(flat, keyword.value, hideUnrelated: true);
  }

  /// 每轮结算（2.1.27）：全部源状态 ≥2（完成/失败）、无排队、无在途
  /// 时落一次结算快照，供失败汇总卡与状态行读取。重试轮同样走这里，
  /// 结算后快照一次刷新（仍失败的源留卡上，全过则卡消失）。
  void _maybeSettle() {
    if (states.isEmpty || _queue.isNotEmpty || _active != 0) return;
    if (states.any((s) => s.status.value < 2)) return;
    summaryDone.value = states.where((s) => s.status.value >= 2).length;
    summaryTotal.value = states.length;
    // 结果数与聚合视图同口径（藏不沾边后 allEntries 才是用户
    // 看到的数；旧版按各源原始条数混算，数字对不上列表）
    summaryResults.value = allEntries.length;
    summaryElapsedMs.value =
        DateTime.now().millisecondsSinceEpoch - _searchStartedMs;
    failedSites.value =
        states.where((s) => s.status.value == 3).map((s) => s.site).toList();
    retryingFailed.value = false;
    summaryVisible.value = true;
  }

  /// 单源重试：仅失败态可重试，重复点按/已入队/旧轮直接丢弃
  /// （审计小项 retry 无防重：旧版可把同一 state 多次入队并发跑）
  Future<void> retry(SiteSearchState state) {
    if (state.status.value == 3 && _enqueue(state)) _pump();
    return Future<void>.value();
  }

  /// 只重搜本轮失败的源（失败汇总卡「重试」）：复用单源 retry 的
  /// 入队 + _run 路径；已成功的源不重跑，已有结果原地保留——
  /// 失败源的 results 本就为空，重跑成功后 _run 的
  /// `results.value = page.list` 只把新结果并进聚合视图，
  /// 不清掉任何已有结果。重试中重复点按直接丢弃。
  void retryFailed() {
    if (retryingFailed.value) return;
    final failed = states.where((s) => s.status.value == 3).toList();
    if (failed.isEmpty) return;
    var queued = 0;
    for (final state in failed) {
      if (_enqueue(state)) queued++;
    }
    if (queued == 0) return;
    retryingFailed.value = true;
    _pump();
  }

  Future<void> loadMore(SiteSearchState state) =>
      state.loadMore(keyword.value);

  void removeHistory(String kw) {
    GStorage.removeSearchHistory(kw);
    searchHistory.value = GStorage.getSearchHistory();
  }

  void clearHistory() {
    GStorage.clearSearchHistory();
    // 清空语义闭环（2.1.10）：作废 historyWord 备份，防「清空 → 损坏
    // 恢复 → 搜索历史复活」（同 FavoriteService.clear 的 discard 范式；
    // discard 放调用方：storage.dart 引 box_backup 会成循环 import）
    BoxBackups.historyWord.discard();
    searchHistory.clear();
  }
}

/// 热搜推荐兜底词（当前源推荐取不到时展示）
const List<String> kHotSearchWords = [
  '凡人修仙传',
  '庆余年',
  '三体',
  '哪吒',
  '狂飙',
  '甄嬛传',
  '流浪地球',
  '新闻联播',
];
