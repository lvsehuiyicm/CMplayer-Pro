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

  /// 触底翻页状态：0 空闲 / 1 加载中 / 2 失败（footer 可重试，分页不判死）
  final loadMoreState = 0.obs;

  SiteSearchState(this.site) : client = T4Client(site);

  /// 翻页防御三件套（对齐 PagedController.loadMore）：
  /// - 空页 / 新页零新增（脏源重复页、恒回第一页）→ 判定翻页到底；
  /// - 失败置 [loadMoreState]=2。失败态一律 no-op：LoadMoreGate 在短列表
  ///   恒触底，放行自动触发就是无限循环（2026-09-25 真机 932 连呼实锤）；
  ///   聚合搜索无 footer 重试，恢复 = 改词重搜或进单源错误态重试
  Future<void> loadMore(String keyword) async {
    if (_loadingMore || !hasNext || loadMoreState.value != 0) return;
    _loadingMore = true;
    loadMoreState.value = 1;
    try {
      final res = await client.search(keyword, pg: page + 1);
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
      loadMoreState.value = 2;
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

  /// 指定搜索源勾选（站点 key），持久化；存过的空列表不代表选择——
  /// 空选择搜不出东西只会弹提示，是死状态不是用户想要的（2.1.14）：
  /// 存过的空列表按从未存过处理，默认全选（见 syncSelectionForSheet）。
  final selectedKeys = RxList<String>();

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

  /// 打开「指定搜索源」面板时同步一次勾选（2.1.13，2.1.14 改规则）：
  /// - 从未存过选择（getSearchSiteKeys() == null）→ 默认全选：取当前
  ///   可搜索源的全部 key。只放内存、不写盘——新源加入后下次打开仍
  ///   默认全选，不会被一份快照冻住；用户动了开关才由 setSiteSelected
  ///   / selectAllSites / deselectAllSites 写盘，写盘后即按用户的来。
  /// - 存过选择 → 以持久化为准（顺带修 run44 遗留：改名迁移只改了
  ///   持久化列表，后台开着的搜索页内存里还是旧 key，面板重开即对齐）。
  /// - 存过的空列表不算选择（2.1.14）：空选择搜不出东西，只会弹
  ///   「未勾选搜索源」，是死状态不是用户想要的——按从未存过处理，
  ///   默认全选。2.1.13 曾把存过的空列表当明确选择原样保留，结果
  ///   用户手机上存了一份空列表，面板一直全关、搜索一直弹提示。
  /// 顺带修 onInit 的旧坑：控制器创建时站点配置可能还没加载完，
  /// searchable 为空会让 selectedKeys 在内存里停在空列表，面板上
  /// 全是关——面板打开时（站点已就绪）按上面规则重新同步一次。
  void syncSelectionForSheet() {
    final saved = GStorage.getSearchSiteKeys();
    if (saved != null && saved.isNotEmpty) {
      selectedKeys.value = saved.toList();
    } else {
      selectedKeys.value = searchable.map((s) => s.key).toList();
    }
  }

  /// 本次搜索实际生效的源
  List<T4Site> _effectiveSites() {
    final all = searchable;
    if (onlyDefault.value) {
      final cur = SiteController.to.current.value;
      if (cur != null) return [cur];
    }
    // 控制器创建可能早于站点配置加载：没存过勾选、或存的是空列表时，
    // 不该停在「全不选」（与 syncSelectionForSheet 同一条规则：
    // 没存过、或存过的空列表 = 默认全选，2.1.14）。
    final saved = GStorage.getSearchSiteKeys();
    if (selectedKeys.isEmpty && (saved == null || saved.isEmpty)) {
      syncSelectionForSheet();
    }
    return all.where((s) => selectedKeys.contains(s.key)).toList();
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
      SmartDialog.showToast('未勾选搜索源，请在「指定搜索源」里选择');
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

    // 旧轮取消（PERF B1-3）：排队任务清空、在途标记取消——孤儿请求不再
    // 占并发槽空烧（py/qjs 名额尤其宝贵）
    _queue.clear();
    for (final s in states) {
      s.cancelled = true;
    }
    // 当前源 + 首页源提到队首（2.1.9）：两处都是已热引擎，首批结果
    // 1 秒内出；其余源顺序与范围不变（不改默认搜索范围）
    final ordered = _prioritizeCurrentAndHome(sites);
    states.value = ordered.map(SiteSearchState.new).toList();
    allEntries.clear();
    selectedIndex.value = -1;

    for (final state in states) {
      _queue.add(state);
    }
    _pump();
  }

  /// 持久化当前勾选：非空写盘；空 = 未选——按 2.1.14 规则不留存空列表
  /// （空选择是死状态：留存它只会让下次打开面板/搜索回到全关），
  /// 而是清掉存过的 key，下次打开按默认全选走。2.1.13 的「全不选」
  /// 会存一份 []、关掉最后一个源也会存 []，就是这么留下来的。
  void _persistSelection() {
    if (selectedKeys.isEmpty) {
      GStorage.clearSearchSiteKeys();
    } else {
      GStorage.setSearchSiteKeys(selectedKeys.toList());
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
    _disableOnlyDefaultForExplicitSelection();
    selectedKeys.remove(site.key);
    if (selected) selectedKeys.add(site.key);
    _persistSelection();
  }

  void selectAllSites() {
    _disableOnlyDefaultForExplicitSelection();
    selectedKeys.value = searchable.map((s) => s.key).toList();
    _persistSelection();
  }

  void deselectAllSites() {
    _disableOnlyDefaultForExplicitSelection();
    selectedKeys.clear();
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
    keyword.value = '';
    states.clear();
    allEntries.clear();
    // 结算快照同步清掉：回搜索首页时卡片/状态行不残留
    summaryVisible.value = false;
    failedSites.clear();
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
    if (state.cancelled) {
      _release(state);
      return;
    }
    state.status.value = 1;
    try {
      final page = await state.client.search(keyword.value, pg: 1);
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
    _active--;
    // py 名额归还（顺手修真 bug：原 finally 只还 qjs 名额——py 源搜索两次
    // 后 _pyActive 恒 >=2，后续 py 源永远排队死等）
    if (state.site.isPy) _pyActive--;
    if (state.site.isQjs) _qjsActive--;
    if (state.site.isDrpy3) _drpy3Active--;
    if (state.site.isJar) _jarActive--;
    _pump();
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
    summaryResults.value =
        states.fold<int>(0, (n, s) => n + s.results.length);
    summaryElapsedMs.value =
        DateTime.now().millisecondsSinceEpoch - _searchStartedMs;
    failedSites.value =
        states.where((s) => s.status.value == 3).map((s) => s.site).toList();
    retryingFailed.value = false;
    summaryVisible.value = true;
  }

  Future<void> retry(SiteSearchState state) async {
    _queue.add(state);
    _pump();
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
    retryingFailed.value = true;
    for (final state in failed) {
      _queue.add(state);
    }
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
