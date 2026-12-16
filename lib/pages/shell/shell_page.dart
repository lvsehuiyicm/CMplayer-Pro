import 'package:ds_player/utils/wide_layout.dart';
import 'package:ds_player/common/density.dart';
import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/pages/common/focus/ds_focus_scope.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/pages/common/focus/focus_wrap.dart';
import 'package:ds_player/common/widgets/lazy_indexed_stack.dart';

import 'dart:async' show unawaited;
import 'dart:math' show max;

import 'package:ds_player/services/binary_plugin/binary_plugin_manager.dart';
import 'package:ds_player/services/binary_plugin/service_manager.dart';
import 'package:ds_player/services/infra/app_shutdown.dart';
import 'package:ds_player/services/infra/storage_permission.dart';
import 'package:ds_player/services/py_plugin/py_worker_client.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:ds_player/utils/theme_utils.dart';
import 'package:ds_player/pages/home/home_controller.dart';
import 'package:ds_player/pages/home/home_page.dart';
import 'package:ds_player/pages/live/live_page.dart';
import 'package:ds_player/pages/profile/profile_page.dart';
import 'package:ds_player/pages/search/search_page.dart';
import 'package:ds_player/pages/vod/vod_controller.dart';
import 'package:ds_player/pages/vod/vod_page.dart';
import 'package:ds_player/pages/pro/pro_section.dart';
import 'package:ds_player/pages/shell/scoped_vod_page.dart';
import 'package:ds_player/models/common/custom_tab.dart';
import 'package:ds_player/models/common/custom_tab_icons.dart';
import 'package:ds_player/models/common/ui_form.dart';
import 'package:ds_player/plugin/mpv_kernel/utils/fullscreen.dart';
import 'package:ds_player/app/catalog.dart';
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/log/log_settings.dart';
import 'package:flutter/services.dart'
    show
        KeyDownEvent,
        KeyEvent,
        KeyRepeatEvent,
        LogicalKeyboardKey,
        SystemNavigator,
        SystemUiOverlayStyle;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:get/get.dart';

/// 壳内 Tab 切换（首页推荐跳分类等场景）
class ShellController extends GetxController {
  static ShellController get to => Get.find();

  final index = 0.obs;
  int? vodTargetTabIndex;

  /// 底部导航常驻首页/搜索/书架开关（设置-外观）：
  /// 首页默认开、搜索默认关。关闭的项不渲染，
  /// 其余 tab 下标相应前移。
  final showHomeTab = Pref.showHomeTab.obs;
  final showSearchTab = Pref.showSearchTab.obs;

  /// 点播/电视常驻开关（默认关，2026-10-20 用户拍板）：从「恒显固定项」
  /// 降为可关项，新装默认底栏 = 首页/我的 两项。
  /// ⚠️ 关的是**底栏可见性**，不是页面挂载——见 [pageSlotIds]。
  final showVodTab = Pref.showVodTab.obs;
  final showLiveTab = Pref.showLiveTab.obs;

  /// 自定义底部导航标签页配置（docs/ui/CUSTOM-NAV-TAB-DESIGN.md §四）：
  /// 启动读 Pref；增删改/启停统一走 [saveCustomTabs] 写回——底栏/Rail 的
  /// Obx 即时重建
  final customTabs = Pref.customTabs.obs;

  /// 启用的自定义项（底栏/Rail 组装口径）
  List<CustomTabConfig> get enabledCustomTabs =>
      customTabs.where((c) => c.enabled).toList();

  /// tabId 反查配置（详情页换源收敛用；查无 = 已删/停用，调用方退化全局）
  CustomTabConfig? customTabById(String id) {
    for (final c in customTabs) {
      if (c.id == id) return c;
    }
    return null;
  }

  Worker? _sitesWorker;

  @override
  void onInit() {
    super.onInit();
    // 源列表变化 → 作用域自愈（记忆源被删/过滤器收窄后回退首个命中源，
    // docs/ui/CUSTOM-NAV-TAB-DESIGN.md §三）。生产环境 SiteController 在
    // main 全局先注册；纯 VM 测试（shell_nav_ids_test）无它，守卫跳过
    if (Get.isRegistered<SiteController>()) {
      _sitesWorker = ever<void>(
        SiteController.to.sites,
        (_) => revalidateScopedSites(),
      );
    }
  }

  @override
  void onClose() {
    _sitesWorker?.dispose();
    super.onClose();
  }

  /// 配置变更统一咽喉（管理页保存/启停/排序/删除全走此入口）：持久化 +
  /// 作用域自愈 + 底栏 Obx 即时重建。被删/停用的 tab 同步清算特化
  /// VodController 实例（红线 R4：不删则 ever worker 与 client 残留）
  void saveCustomTabs(List<CustomTabConfig> next) {
    final nextIds = {
      for (final c in next)
        if (c.enabled) c.id,
    };
    for (final old in customTabs) {
      final goneOrDisabled = !nextIds.contains(old.id);
      if (goneOrDisabled &&
          Get.isRegistered<VodController>(tag: 'custom-tab:${old.id}')) {
        // get fork 的 Get.delete 是同步 bool（非标准 getx Future）
        Get.delete<VodController>(tag: 'custom-tab:${old.id}');
      }
    }
    customTabs.assignAll(next);
    Pref.customTabs = next;
    revalidateScopedSites();
  }

  /// 启用守门：把 [target] 计入启用态后总项数是否超 maxNavCount
  ///（管理页启停开关与编辑弹层保存共用）。target 不在现有列表（新增）
  /// 时按其 enabled 追加计数
  bool navCountExceeds(CustomTabConfig target) {
    var n =
        3 +
        (showHomeTab.value ? 1 : 0) +
        (showSearchTab.value ? 1 : 0);
    var counted = false; // target 是否已在现有配置里（编辑顶替）
    for (final c in customTabs) {
      if (c.id == target.id) counted = true;
      final enabled = c.id == target.id ? target.enabled : c.enabled;
      if (enabled) n++;
    }
    if (target.enabled && !counted) n++;
    return n > maxNavCount;
  }

  void revalidateScopedSites() {
    // 纯 VM 测试环境无 SiteController（守卫同 onInit）
    if (!Get.isRegistered<SiteController>()) return;
    SiteController.to.revalidateScopedSites(customTabs.toList());
  }

  /// 壳内页面数量（= [_pages] 长度）。
  ///
  /// ⚠️ 与底栏可见项数**不再恒等**（2026-10-20）：点播/电视页面恒挂载、
  /// 仅底栏可见性受开关控制——VodController/LiveController 由页面 State
  /// 注册，若页面随开关卸载则 `play`/`fm.openVod` 等程序化路径全部失效。
  int get navCount => pageSlotIds.length;

  /// 守门水位：总启用项 ≤12（防滥用宽松值——超出底栏可见容量的项自动
  /// 收进「更多」溢出菜单仍可用，2026-10-03 用户拍板；不做横滑）
  static const int maxNavCount = 12;

  /// 底栏可见容量：固定 9（2026-10-03 用户拍板口径——9 个按钮全显，
  /// 10 个才出「更多」收 2 个；K60U ~393dp 实测 9 项无溢出 label 完整。
  /// 早期按 屏宽/44 自适应会在这类屏算出 8 导致 9 项就出更多，废弃；
  /// 360dp 窄屏 9 项偏挤属可接受退化，参数 widthDp 保留供未来窄屏
  /// 自适应回归）
  static int bottomCapacity(double widthDp) => 9;

  /// 底栏容量裁剪：[capacity] 内按序全显；「首页/点播/电视/我的」恒可见，
  /// 其余（自定义/书架/搜索）超容量收进「更多」溢出菜单
  ///（2026-10-03 用户拍板：不做横滑）。返回 (可见序, 溢出序)——可见序含
  /// 'nav.more'（仅溢出非空时）。
  ///
  /// 点播/电视可关（2026-10-20）后锚点集是动态的：只把**当前可见**的
  /// 锚点计入 pinned，否则关闭态会白占槽位并让 rest 计算错位。
  (List<String>, List<String>) splitBottomNav(int capacity) {
    final ids = bottomNavIds;
    if (ids.length <= capacity) return (ids, const []);
    const anchors = ['nav.home', 'nav.vod', 'nav.live'];
    const profile = 'nav.profile';
    final pinned = ids.where(anchors.contains).toList();
    final rest = ids
        .where((i) => !anchors.contains(i) && i != profile)
        .toList();
    final slots = (capacity - pinned.length - 2).clamp(
      0,
      rest.length,
    ); // -更多 -我的
    final visible = [...pinned, ...rest.take(slots), 'nav.more', profile];
    final overflow = rest.skip(slots).toList();
    return (visible, overflow);
  }

  /// 壳内页面槽位 id 序（= [_pages] 的下标语义，single source）。
  ///
  /// **授权门控（2026-10-20 用户拍板）**：未授权时影视类页面**不挂载**——
  /// 不是「隐藏但仍构建」（那样纯浪费资源，用户点名反对）。因此
  /// 点播/电视/书架/自定义 tab 在 [ProCatalog.mediaVisible] 为 false 时
  /// 整项从本表剔除，连同 [_pages] 一起消失。
  ///
  /// 点播/电视的 [showVodTab]/[showLiveTab] 是**已授权前提下的用户偏好**：
  /// 关掉只隐藏底栏按钮、页面仍挂载（VodController 等靠页面 State 注册，
  /// 卸载会让 play/fm.openVod 等程序化路径失效）；授权门则是更高一层的
  /// 「整块功能不存在」。
  List<String> get pageSlotIds => [
    if (showHomeTab.value) 'nav.home',
    if (media) ...['nav.vod', 'nav.live'],
    if (media)
      for (final c in enabledCustomTabs) 'nav.custom.${c.id}',
    if (showSearchTab.value) 'nav.search',
    'nav.profile',
  ];

  /// 影视类功能是否可用（open 版恒可用）。UI 渲染判据统一走这里。
  bool get media => ProCatalog.mediaVisible;

  /// 壳 tab 下标（[pageSlotIds] 位置）。不存在返回 -1。
  int tabIndexOf(String navId) => pageSlotIds.indexOf(navId);

  int get vodTabIndex => tabIndexOf('nav.vod');
  int get liveTabIndex => tabIndexOf('nav.live');
  int get searchTabIndex => tabIndexOf('nav.search');

  /// 「我的」动态下标（末位）。=navCount-1：恒等式，组合枚举安全
  int get profileTabIndex => navCount - 1;

  /// 底栏项 id 列表（single source：底栏 destinations/Rail 高亮/自动化同
  /// 消费；序号分发作废统一走 id）。
  /// 自定义特化项插「电视后、书架前」（内容区段内，点播系相邻）。
  /// 授权门同 [pageSlotIds]：未授权时影视类项整块不出现。
  List<String> get bottomNavIds => [
    if (showHomeTab.value) 'nav.home',
    if (media && showVodTab.value) 'nav.vod',
    if (media && showLiveTab.value) 'nav.live',
    if (media)
      for (final c in enabledCustomTabs) 'nav.custom.${c.id}',
    if (showSearchTab.value) 'nav.search',
    'nav.profile',
  ];

  /// 首个自定义项的壳 tab 下标（首页 + 点播/电视之后；未授权时后两者
  /// 不挂载，基准相应前移）
  int get customTabBaseIndex => (showHomeTab.value ? 1 : 0) + (media ? 2 : 0);

  /// 壳 tab 下标 → 自定义项（非自定义区间返回 null）
  CustomTabConfig? customTabAt(int index) {
    final i = index - customTabBaseIndex;
    final list = enabledCustomTabs;
    if (i < 0 || i >= list.length) return null;
    return list[i];
  }

  /// 按 nav id 切 tab（不存在该页时返回 false，不误切到相邻页）。
  /// **外部调用应优先用这个而不是裸 switchTab(index)**：可关项关闭后
  /// 下标计算会变化，裸下标可能落到别的页上。
  ///
  /// 注意 pageSlotIds 恒含点播/电视（页面恒挂载），故关闭底栏开关后
  /// 程序化切过去仍成功——这是自动化/MCP/web 桥保功能的关键。
  bool switchToId(String navId) {
    final i = tabIndexOf(navId);
    if (i < 0) return false;
    switchTab(i);
    return true;
  }

  /// tab 切换语义咽喉（Rail/底栏/自动化 nav 同入口）；切回首页时空态补拉
  /// （竞态自愈耗尽后的用户侧恢复入口，tv34 reverse 断链实锤，
  /// 见 HomeController.ensureOnShow）。首页 tab 可关：关闭时 index 0 是
  /// 点播页，判定须带 showHomeTab（与 nav.home 映射同款守卫）
  void switchTab(int i) {
    index.value = i;
    if (showHomeTab.value && i == 0 && Get.isRegistered<HomeController>()) {
      unawaited(Get.find<HomeController>().ensureOnShow());
    }
  }
}

/// 应用壳：桌面 NavigationRail + 移动底部导航（断点 Bp.tablet）
class ShellPage extends StatefulWidget {
  const ShellPage({super.key});

  @override
  State<ShellPage> createState() => _ShellPageState();
}

class _ShellPageState extends State<ShellPage> {
  late final ShellController _shell = Get.put(ShellController());

  /// TV 形态焦点分区（docs/ui/TV-FOCUS-NAV-DESIGN.md §六）：左栏 Rail 与
  /// 内容区各一个 scope 节点。2026-09-26 用户拍板交互反转：方向键**单向
  /// 通道**——Rail 按右进内容区（+ 上下端点回绕循环），内容区方向键困在
  /// 域内不逃回 Rail，唯一逃离通道 = 返回键
  final _railScope = FocusScopeNode();
  final _contentScope = FocusScopeNode();

  /// Rail 项焦点节点表（nav id → 节点）：返回键从内容区回 Rail 时落
  /// 「当前 tab 对应项」而非 Rail 首项（在点播页按返回，焦点回「点播」钮）
  final Map<String, FocusNode> _railNodes = {};

  FocusNode _railNodeFor(String id) => _railNodes.putIfAbsent(
    id,
    () => FocusNode(debugLabel: 'rail:$id'),
  );

  /// 双击返回退出：窗口期内第二次返回才真正退出
  DateTime? _lastBackPress;

  /// 退出清算进行中防重入：清算未完再按返回会让 pop 抢先、
  /// 复活武装与清算交错（审计竞态项）
  bool _exiting = false;

  @override
  void initState() {
    super.initState();
    // Rail 项语义 id（自动化禁坐标铁律）：tap nav.profile 等；顺序与
    // _tvRailItems 一一对应
    // 界面模式切换（外观页 form.* 同款动作常驻化：外观 tab 不挂载时
    // 自动化/遥控仍可切横竖屏——forceAppUpdate 重建曾丢 scope 实锤）
    UiActions.bindScope('ui', {
      'form.auto': () => _setUiFormGlobal(UiForm.auto),
      'form.portrait': () => _setUiFormGlobal(UiForm.portrait),
      'form.landscape': () => _setUiFormGlobal(UiForm.landscape),
      // 焦点回 Rail 首项（GATEWAY-HOME 网页遥控器/切形态后焦点散落的
      // 自愈入口；常驻 id，外观页/自动化/网关均可invoke）
      'ui.railFocus': _focusRail,
    });
    UiActions.bindScope('nav', _navActionsMap());
    // 自定义项配置变化后重绑 nav scope（动态 id 随增删/启停刷新）
    _rebindNavOnTabsChanged();
    // 宽屏布局（TV 形态 + 手机横屏调试）：壳挂载后焦点落 Rail 首项
    // （遥控进 app 即有焦点可动）。触摸形态 automatic 高亮策略下无视觉
    // 副作用，竖屏窄屏布局不挂 Rail（scope 无 context）自然跳过。
    // isWideLayout 依赖 MediaQuery，必须在首帧后判定（initState 违规红屏）
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && isWideLayout && _railScope.context != null) {
        _railScope
          ..requestFocus()
          ..nextFocus();
      }
    });
    // 首次启动强制提醒开「所有文件访问」：没这个权限，导入的源文件读不
    // 出来（全新安装导入报 0 个的实锤根因）。点「取消」下次启动再提醒；
    // 已授权则不弹。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_promptStoragePermissionIfNeeded());
    });
  }

  /// 本次启动是否已弹过「所有文件访问」提醒（static：壳重建不重复弹；
  /// 点「取消」后下次启动再提醒）。
  static bool _storagePromptShown = false;

  /// 首次启动强制提醒开「所有文件访问」权限（仅 Android、仅未授权时）。
  Future<void> _promptStoragePermissionIfNeeded() async {
    if (_storagePromptShown || !mounted) return;
    if (!PlatformUtils.isAndroid) return;
    if (await StoragePermission.has()) return;
    _storagePromptShown = true;
    if (!mounted) return;
    final ok = await confirmAction(
      context,
      content: 'CMplayer 的源文件（py/js）都存在手机存储里，要先打开「所有文件访问」权限才能读到。没开的话，导入文件夹会一个源都读不出来。\n\n这次先不开也行，下次打开还会再提醒。',
      confirmText: '去开启',
    );
    if (!ok || !mounted) return;
    final err = await StoragePermission.ensure();
    if (err != null && mounted) SmartDialog.showToast(err);
  }

  /// nav scope 全量动作表（静态项 + 自定义项动态 id，tap 切 tab）；
  /// 配置变化时整体覆盖式重绑（bindScope 语义）
  Map<String, VoidCallback> _navActionsMap() => {
    'nav.home': () => _onRailItemTap('nav.home'),
    'nav.vod': () => _onRailItemTap('nav.vod'),
    'nav.live': () => _onRailItemTap('nav.live'),
    'nav.more': () => _onRailItemTap('nav.more'),
    'nav.search': () => _onRailItemTap('nav.search'),
    'nav.profile': () => _onRailItemTap('nav.profile'),
    'nav.favorite': () => _onRailItemTap('nav.favorite'),
    'nav.history': () => _onRailItemTap('nav.history'),
    'nav.settings': () => _onRailItemTap('nav.settings'),
    for (final c in _shell.enabledCustomTabs)
      'nav.custom.${c.id}': () => _onRailItemTap('nav.custom.${c.id}'),
  };

  /// 页面 State 的 worker 必须随 dispose 取消（CLAUDE.md Obx 坑④）
  Worker? _customTabsWorker;

  void _rebindNavOnTabsChanged() {
    _customTabsWorker = ever(
      _shell.customTabs,
      (_) => UiActions.bindScope('nav', _navActionsMap()),
    );
  }

  /// 界面模式切换（外观页 _setUiForm 的壳侧等价）：落盘 + 方向/系统栏
  /// 联动 + 全树重建（Rail/底栏分叉读 Pref 非响应式）
  void _setUiFormGlobal(UiForm form) {
    Pref.uiForm = form;
    applyUiFormOrientation();
    ThemeUtils.bumpRevision();
    _refocusRailAfterFrame();
  }

  /// 宽屏形态下把焦点拉回 Rail 首项。forceAppUpdate 可能复用 State
  /// （initState 不重跑），切形态后焦点散落在旧语义节点上——实体遥控器
  /// 与网页遥控器的方向键都会因此失效（2026-09-26 荣耀真机实锤：焦点卡
  /// 在图片节点，上下左右全无反应）。下一帧清焦重落。
  void _refocusRailAfterFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !isWideLayout) return;
      UiActions.invoke('ui.railFocus');
    });
  }

  void _focusRail() {
    FocusManager.instance.primaryFocus?.unfocus();
    if (_railScope.context != null) {
      _railScope
        ..requestFocus()
        ..nextFocus();
    }
  }

  /// 焦点从内容区交回 Rail「当前 tab 对应项」（返回键逃离通道的落点：
  /// 在点播页按返回，焦点回「点播」钮）。节点表无命中时兜底 Rail 首项
  void _focusRailCurrent() {
    final node = _railNodes[_currentNavId()];
    if (node != null && node.context != null) {
      node.requestFocus();
      return;
    }
    _focusRail();
  }

  /// Rail 域键层拦截（挂 Rail 容器 Focus.onKeyEvent，事件链上先于全局
  /// Shortcuts/Actions）：↑↓ 域内线性循环（端点回绕）。
  /// **按右不再进内容区**（2026-09-27 用户拍板：没点确认键不该获得对应
  /// 页面的焦点——进内容区唯一通道 = OK 激活 Rail 项）。
  /// ← 与其余键放行（域内几何移动无候选自然不动）。
  /// 只在焦点位于 Rail 域内时消费——焦点不在（如散焦态）不抢
  KeyEventResult _onRailKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (!isFocusWithinScope(_railScope)) return KeyEventResult.ignored;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowUp:
        moveFocusWrapInScope(_railScope, forward: false);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowDown:
        moveFocusWrapInScope(_railScope, forward: true);
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  @override
  void dispose() {
    UiActions.unbindOwner('nav');
    UiActions.unbindOwner('ui');
    _customTabsWorker?.dispose();
    _railScope.dispose();
    _contentScope.dispose();
    for (final n in _railNodes.values) {
      n.dispose();
    }
    super.dispose();
  }

  /// 返回键拦截（TV 与手机竖屏共用）：悬浮日志窗/其弹层开着先收起；
  /// Rail 形态下焦点在内容区时返回 = 焦点交回 Rail 当前 tab 项（方向键
  /// 困域后的唯一逃离通道，不计入退出）；否则首次提示，2s 内再按退出
  ///（防误触直接杀掉 app）
  void _onBackInvoked(bool didPop, Object? result) {
    if (didPop) return;
    // Pro 底栏状态机返回分层（xu 2026-12-15）：在音乐/书籍按
    // 返回先回主页门户，不进双击退出；影视的回主页在宽屏焦点
    // 逃离之后（TV 内容区返回先交回 Rail），主页再按双击退出
    if (ProSection.current.value == ProSection.music ||
        ProSection.current.value == ProSection.book) {
      ProSection.goHome();
      return;
    }
    // 悬浮层在路由栈外不拦返回键，不接管的话窗开着也直接进双击退出，
    // 提示 toast 还被窗口盖住（2026-09-13 用户反馈）
    if (LogSettings.backHandler?.call() ?? false) return;
    // 首页浏览器返回分层（关查找/覆盖层 → 全屏退出 → WebView 后退 → 关标签）；
    // 仅首页 tab 生效。宽屏焦点在 Rail 上时不抢——Rail 的返回语义是
    // 退出确认，不是网页后退；沉浸全屏（Rail 已收起）时正常走浏览器分层
    if (isWideLayout && isFocusWithinScope(_contentScope)) {
      debugPrint('[DSDEBUG] back: content->rail');
      _focusRailCurrent();
      return;
    }
    // Pro：影视内按返回回主页门户（主页钮同去向），不在影视
    // 直接双击退出
    if (ProSection.current.value == ProSection.film) {
      ProSection.goHome();
      return;
    }
    if (_exiting) return;
    final now = DateTime.now();
    if (_lastBackPress == null ||
        now.difference(_lastBackPress!) > const Duration(seconds: 2)) {
      _lastBackPress = now;
      SmartDialog.showToast('再按一次返回键退出');
      return;
    }
    _exiting = true;
    _lastBackPress = null;
    // binary 插件 + 用户服务子进程全量清算后再 pop——SystemNavigator.pop
    // 实为 moveTaskToBack（进程不死、onDestroy 不触发），stopAll 若
    // unawaited 会被引擎销毁竞态打断（收养服务漏杀实锤，2026-09-17）。
    // 无前台服务就没有常驻资格，全停后 autoStart 随下次启动拉回
    // 退出必须走 AppShutdown（2.1.19）：此前只停服务不刷盘不快照，
    // 首页源等只写 Hive 的偏好丢了就从旧快照还原、回到旧源；
    // AppShutdown 幂等 + 12s 超时兜底，不会挂住退出
    unawaited(() async {
      try {
        debugPrint('[DSDEBUG] back: exit-run stopAll+pop');
        await BinaryPluginManager.stopAll();
        await ServiceManager.stopAll();
        // PC py worker 常驻进程清算（PC-PY-EXEC-DESIGN §5.2；窗口直关 X 等
        // 未走清算的路径靠下次启动收养扫描兜底，Android 上是 no-op）
        await PyWorkerClient.shutdown();
        await AppShutdown.run();
        await SystemNavigator.pop();
        // pop 只是退后台、进程不死：武装回前台复活，否则重开后
        // 网关/服务/Node 兜底在本进程永久死亡（审计严重项）
        AppShutdown.armReviveOnResume();
        debugPrint('[DSDEBUG] back: exit-run pop-done');
      } finally {
        _exiting = false;
      }
    }());
  }

  // 底部导航减负：插件入口在「我的」页；首页/搜索按设置开关动态
  // 成为 tab；自定义特化 tab = ScopedVodPage 薄壳镜像（key 区分冻结缓存，§三）。
  //
  // **两层门控，语义不同**（2026-10-20）：
  // 1. **授权门**（[ProCatalog.mediaVisible]）：未授权 = 影视功能不存在 →
  //    点播/电视/书架/自定义 tab **连 Widget 都不构建**（用户点名反对
  //    「隐藏页面还挂载着」，纯浪费资源）；
  // 2. **偏好开关**（showVodTab/showLiveTab，授权后才可能关）：只隐藏底栏
  //    按钮、页面仍挂载——VodController/LiveController 由页面 State
  //    `Get.put`，卸载会让 play/category/channel/fm.openVod 等程序化路径失效。
  //
  // 顺序必须与 [ShellController.pageSlotIds] 逐项对齐。
  List<Widget> get _pages => [
    if (_shell.showHomeTab.value) const HomePage(),
    if (_shell.media) ...const [VodPage(), LivePage()],
    if (_shell.media)
      for (final c in _shell.enabledCustomTabs)
        ScopedVodPage(config: c, key: ValueKey(c.id)),
    if (_shell.showSearchTab.value) const SearchPage(),
    const ProfilePage(),
  ];

  /// 宽屏布局分叉（壳 Rail ↔ 底栏）：收敛到共享 isWideLayoutOf
  /// （width > Bp.tablet || 界面模式横屏），TV 与手机横屏调试模式天然
  /// 命中 Rail 形态（docs/ui/TV-FOCUS-NAV-DESIGN.md §3.2）
  bool get isWideLayout => isWideLayoutOf(context);

  /// 底栏图标视觉校正。Material Icons 各字形在 24px 网格内的 ink（实际
  /// 笔画）中心并非严格一致——解析 MaterialIcons-Regular.otf 实测：
  /// menu_book 偏下 1.0px、home 偏上 0.5px、live_tv 字形高达 20px（其余
  /// 约 16px），真机截图像素测量与之吻合。这里统一补偿到同一视觉中线，
  /// live_tv 额外缩到 22 收敛体量差。改图标时须重新测量并更新 dy。
  Widget _navIcon(IconData icon, {double dy = 0, double size = 24}) {
    return Transform.translate(
      offset: Offset(0, dy),
      child: Icon(icon, size: size),
    );
  }

  /// 选中态胶囊（自绘，替代 M3 内置 indicator——docs：theme_utils
  /// navigationBarTheme.indicatorColor=transparent 处注释）。
  /// 尺寸：宽 = clamp(icon 槽宽-4, 36, 64)、高 24、全圆角 12 ——
  /// 9 项底栏实测 36×24（宽高比 1.5，直边段 12dp）vs 内置的 40×28
  /// 短粗椭圆（1.43、直边≈0）；3 项底栏则取 64×24 长胶囊。
  /// 动画：复刻内置的横向拉伸弹入（X 轴 0.55→1 + 淡入，250ms）。
  Widget _selectedPill(Widget child) {
    final cs = Theme.of(context).colorScheme;
    return _NavPill(color: cs.secondaryContainer, child: child);
  }

  /// 当前壳 tab 下标对应的 nav id（无匹配返回 null）。
  /// 直接按 [ShellController.pageSlotIds] 反查（2026-10-20 收敛）——
  /// 原实现逐项 if 判断且依赖「下标=渲染序」，点播/电视可关后该假设
  /// 不再成立（页面槽位恒含 vod/live，底栏可见集不含）
  String? _currentNavId() {
    final idx = _shell.index.value;
    final slots = _shell.pageSlotIds;
    if (idx < 0 || idx >= slots.length) return null;
    return slots[idx];
  }

  /// 当前壳 tab 下标 → 底栏渲染序号（高亮用）。激活项被收进溢出菜单时
  /// 高亮「更多」项
  int _selectedNavIndex() {
    final (visible, overflow) = _shell.splitBottomNav(_navCapacity(context));
    final current = _currentNavId();
    if (current != null) {
      if (visible.contains(current)) return visible.indexOf(current);
      if (overflow.contains(current)) {
        final moreIdx = visible.indexOf('nav.more');
        if (moreIdx >= 0) return moreIdx;
      }
    }
    return 0;
  }

  /// 宽屏布局：进 tab 后焦点落内容区首项（遍历序第一个可交互项，
  /// 设计稿 §六「进入任何 tab 后焦点落在第一个可交互项」）
  void _focusContentAfterFrame() {
    if (isWideLayout) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _contentScope.context != null) {
          _contentScope
            ..requestFocus()
            ..nextFocus();
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    // 背景层已上移到全局（main._builder → AppBackground.globalWrapper 包
    // Navigator，所有路由页共享）；壳子只负责把 Scaffold/导航栏透明化透出。
    //
    // 系统导航栏（三大金刚键）颜色必须显式跟随主题：启动时设置的透明色
    // 会被 AppBar 的系统栏样式/MIUI 透明 fallback 覆盖回黑色——用
    // AnnotatedRegion 常驻声明，亮暗主题切换随 forceAppUpdate 自动跟随。
    //
    // 状态栏三件套（颜色+图标亮度）必须在此声明齐全：AnnotatedRegion 的
    // style 是「null 字段不修改」，锁屏解锁后 Android 会重置状态栏外观，
    // 而 主 tab 页（首页/点播/电视/我的）与详情页没有 AppBar，本 region
    // 是它们唯一的状态栏声明——漏了图标亮度，解锁后深色图标被重置成浅色
    // 且永远无人纠正（蒙雾看不清，切到 AppBar 页才恢复，2026-09-07 实锤）
    final cs = Theme.of(context).colorScheme;
    final isDark = cs.brightness == Brightness.dark;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
        statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
        systemNavigationBarColor: isDark
            ? const Color(0xFF16161C)
            : const Color(0xFFFAFAF7),
        systemNavigationBarIconBrightness: isDark
            ? Brightness.light
            : Brightness.dark,
        systemNavigationBarDividerColor: Colors.transparent,
        systemNavigationBarContrastEnforced: false,
      ),
      child: PopScope(
        // 返回拦截提为宽屏/竖屏公共层：TV 形态（_buildDesktop）此前无
        // PopScope，遥控返回键裸奔直接退 app（2026-09-26 用户实锤）；
        // 分层语义见 _onBackInvoked
        canPop: false,
        onPopInvokedWithResult: _onBackInvoked,
        child: isWideLayout ? _buildDesktop(context) : _buildMobile(context),
      ),
    );
  }

  Widget _buildDesktop(BuildContext context) {
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      body: Row(
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 焦点分区：左栏 scope + 键层拦截。方向键单向通道（2026-09-26
              // 用户拍板）：Rail 按右进内容区 + 上下端点回绕循环（一直按下
              // 从「设置」回「首页」）；内容区方向键困域内，不再按左逃回
              // Rail——逃离只走返回键（_onBackInvoked 分层）。
              // 拦截必须挂 Focus.onKeyEvent 而非 DsFocusScope.onBoundary：
              // 方向键在焦点项的 DsFocusable Actions 层就被 DirectionalFocus
              // fallback 消费，scope 级 Actions 收不到边界事件（真机实锤，
              // 与播放器控制栏 onKeyEvent 同构方案）
              Focus(
                onKeyEvent: _onRailKey,
                child: DsFocusScope(
                  node: _railScope,
                  // 宽屏形态（TV/手机横屏/桌面）统一走 TV 式恒展开两行式 Rail
                  //（原型 19 .rail/.ritem）——桌面并入 TV 形态（2026-10-08 用户
                  // 拍板 PC 体验对齐 TV 版，旧 NavigationRail extended 已删）。
                  // _buildTvRail 自含 Obx（读 index 高亮），此处不再包一层——
                  // 双层 Obx 外层零依赖直接红屏（AVD 实锤）。
                  // removeTop 保留（手机横屏视口 ~390dp 比TV 540 更矮，顶部
                  // 系统栏 inset 挤占会让 Rail 项高自适应也溢出）。left 一并剥离：
                  // 挖孔不再整边 SafeArea（~32dp 死区实锤），Rail 贴屏左缘、仅
                  // 图标列避孔（_buildTvRail）；removeLeft 让子树读到 0 而非静默保留
                  child: MediaQuery.removePadding(
                    context: context,
                    removeTop: true,
                    removeLeft: true,
                    child: _buildTvRail(context),
                  ),
                ),
              ),
              const VerticalDivider(width: 1, thickness: 1),
            ],
          ),
          Expanded(
            // 内容区独立 scope 无边界回调：方向键到域边即停（焦点困域，
            // 逃离唯一通道 = 返回键 → _onBackInvoked 交回 Rail 当前项）
            child: DsFocusScope(
              node: _contentScope,
              child: _buildTvContent(context),
            ),
          ),
        ],
      ),
    );
  }

  /// TV 形态内容区：首页/点播 tab 上方挂壳顶栏 54dp（原型 19 .tbar），
  /// 其余 tab 直连。底部版本/源状态条 TV 形态整体不挂（顶栏已含源信息，
  /// 且原实现只挂非 tbar 分支导致 tab 间不一致——统一去掉）
  Widget _buildTvContent(BuildContext context) {
    // 壳顶栏（搜索胶囊/源快切/连接状态）已按用户拍板整体移除
    //（2026-09-24：占横屏稀缺高度且无实用信息——搜索走 Rail 搜索项，
    // 换源在点播页内部），54dp 高度全部让给分类头与内容区。
    // 挖孔深（~32dp）< Rail 宽（76dp），孔物理上够不到内容区：剥掉 left
    // 防内容页 body:SafeArea 对挖孔 left 二次整边避让（首页/点播/电视等
    // 在有孔手机横屏下又冒出一条 ~32dp 死区）
    return MediaQuery.removePadding(
      context: context,
      removeLeft: true,
      child: Obx(() {
        final idx = _shell.index.value;
        return LazyIndexedStack(
          index: idx.clamp(0, _pages.length - 1),
          children: _pages,
        );
      }),
    );
  }

  Widget _buildMobile(BuildContext context) {
    final brightness = Theme.of(context).colorScheme.brightness;
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      // 键盘弹起不压缩 body（2026-10-22）：壳内常驻 tab 的输入框都在
      // 顶部（键盘够不着），底部弹层/dialog 是独立路由自带 viewInsets
      // 避让；默认 true 会让背景页被压矮跳变——浏览器地址弹窗聚焦时
      // 起始页快捷行被顶到键盘上沿（真机实锤），底栏被键盘盖住才是
      // 主流 app 表现。二级路由页有自己的 Scaffold 自行避让。
      resizeToAvoidBottomInset: false,
      body: Obx(() {
        final idx = _shell.index.value;
        return LazyIndexedStack(
          index: idx.clamp(0, _pages.length - 1),
          children: _pages,
        );
      }),
      // 底部导航：常驻 3 项（点播/电视/我的）；设置-外观 可开「搜索常驻」
      // （插在电视后）或关「首页常驻」（首页在第 0 位，关闭后其余前移）。
      // 恢复旧版两行布局（上图标下文字）。
      // 背景启用时整体包毛玻璃（BackdropFilter）+ 半透明底色
      bottomNavigationBar: Obx(
        () => AppBackground.glassBar(
          brightness,
          // 系统导航栏（金刚键）已改不透明主题色：导航条不再延伸到其后，
          // 需自行避让系统栏 inset，防金刚键压住导航项
          SafeArea(
            top: false,
            child: NavigationBar(
              // 玻璃条底色（半透明），配合外层毛玻璃
              backgroundColor: AppBackground.barColor(brightness),
              selectedIndex: _selectedNavIndex(),
              onDestinationSelected: (i) {
                final visible = _visibleNavIds(context);
                // Pro 主页钮恒在最右（xu 2026-12-15）：点回主页
                // 门户，下边变回影视/音乐/书籍/主页
                if (i == visible.length) {
                  ProSection.goHome();
                  return;
                }
                if (i < 0 || i >= visible.length) return;
                _onRailItemTap(visible[i]);
              },
              // 容量裁剪（2026-10-03 用户拍板：超容量收「更多」溢出菜单，
              // 不做横滑）：destinations 按 visibleIds 统一工厂生成；
              // 末尾恒加 Pro 主页钮（容量已在 _navCapacity 预留一位）
              destinations: [
                for (final id in _visibleNavIds(context))
                  ?_destinationFor(context, id),
                NavigationDestination(
                  icon: _navIcon(Icons.home_outlined, dy: 0.5),
                  selectedIcon: _selectedPill(
                    _navIcon(Icons.home, dy: 0.5),
                  ),
                  label: '主页',
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 底栏可见容量。⚠️ 勿在此订阅 MediaQuery（sizeOf）——bottomCapacity 当前
  /// 为常量 9，订阅纯属浪费；且 size 含随键盘弹收抖动的窗口高度，HTML 源
  /// 加载时站内自动聚焦弹/收 IME → resize → sizeOf 高频通知 → 底栏 Obx
  /// 重建，M3 导航 pill 动画重放即「按钮闪动」（2026-10-11 实锤）。未来
  /// 恢复按屏宽自适应时改 LayoutBuilder 的 constraints.maxWidth
  /// （布局约束不随键盘抖动）
  // Pro 主页钮恒占最右一位，影视菜单容量减一（超出的进「更多」）
  int _navCapacity(BuildContext context) =>
      ShellController.bottomCapacity(0) - 1;

  /// 当前可见的底栏 id 序（含溢出时的 'nav.more'）
  List<String> _visibleNavIds(BuildContext context) =>
      _shell.splitBottomNav(_navCapacity(context)).$1;

  /// 当前收进「更多」的溢出 id 序
  List<String> _overflowNavIds(BuildContext context) =>
      _shell.splitBottomNav(_navCapacity(context)).$2;

  /// id → 底栏 destination（含视觉校正 dy 与自定义三态图标）。
  /// selectedIcon 一律包 [_selectedPill] 自绘胶囊（内置 indicator 已透明）
  NavigationDestination? _destinationFor(BuildContext context, String id) {
    return switch (id) {
      'nav.home' => NavigationDestination(
        icon: _navIcon(Icons.home_outlined, dy: 0.5),
        selectedIcon: _selectedPill(_navIcon(Icons.home, dy: 0.5)),
        label: '首页',
      ),
      'nav.vod' => NavigationDestination(
        icon: const Icon(Icons.movie_outlined),
        selectedIcon: _selectedPill(const Icon(Icons.movie)),
        label: '点播',
      ),
      'nav.live' => NavigationDestination(
        icon: _navIcon(Icons.live_tv_outlined, size: 22),
        selectedIcon: _selectedPill(_navIcon(Icons.live_tv, size: 22)),
        label: '电视',
      ),
      'nav.search' => NavigationDestination(
        icon: const Icon(Icons.search_outlined),
        selectedIcon: _selectedPill(const Icon(Icons.search)),
        label: '搜索',
      ),
      'nav.profile' => NavigationDestination(
        icon: const Icon(Icons.person_outline),
        selectedIcon: _selectedPill(const Icon(Icons.person)),
        label: '我的',
      ),
      'nav.more' => NavigationDestination(
        icon: const Icon(Icons.more_horiz),
        selectedIcon: _selectedPill(const Icon(Icons.more_horiz)),
        label: '更多',
      ),
      _ => () {
        final c = _shell.customTabById(id.substring('nav.custom.'.length));
        if (c == null) return null;
        return NavigationDestination(
          icon: customTabIconWidget(c, size: 22),
          selectedIcon: _selectedPill(customTabIconWidget(c, size: 22)),
          label: c.label,
        );
      }(),
    };
  }

  /// 溢出菜单（「更多」项弹层）：列出被收纳的 tab，点选切换
  Future<void> _showNavOverflowSheet() async {
    final overflow = _overflowNavIds(context);
    if (overflow.isEmpty) return;
    final cs = Theme.of(context).colorScheme;
    final brightness = cs.brightness;
    await showAppSheetBox<void>(
      context,
      backgroundColor: AppBackground.sheetColor(brightness),
      builder: (sheetContext) => AppBackground.glassSheet(
        sheetContext,
        SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 10, 16, 6),
                child: Text(
                  '更多标签页',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                ),
              ),
              for (final id in overflow)
                ListTile(
                  dense: true,
                  leading: _overflowLeadingIcon(id, cs),
                  title: Text(
                    _navLabelOf(id),
                    style: const TextStyle(fontSize: 14),
                  ),
                  trailing: Icon(
                    Icons.chevron_right,
                    size: 18,
                    color: cs.outline,
                  ),
                  onTap: () {
                    Navigator.of(sheetContext).pop();
                    _onRailItemTap(id);
                  },
                ),
              const SizedBox(height: 6),
            ],
          ),
        ),
      ),
    );
  }

  /// 溢出项图标（自定义走三态 Widget，其余预设）
  Widget _overflowLeadingIcon(String id, ColorScheme cs) {
    if (id.startsWith('nav.custom.')) {
      final c = _shell.customTabById(id.substring('nav.custom.'.length));
      if (c != null) {
        return SizedBox(
          width: 26,
          height: 26,
          child: Center(child: customTabIconWidget(c)),
        );
      }
    }
    return switch (id) {
      'nav.home' => const Icon(Icons.home_outlined, size: 22),
      'nav.vod' => const Icon(Icons.movie_outlined, size: 22),
      'nav.live' => const Icon(Icons.live_tv_outlined, size: 22),
      'nav.search' => const Icon(Icons.search_outlined, size: 22),
      'nav.profile' => const Icon(Icons.person_outline, size: 22),
      _ => const Icon(Icons.tab_outlined, size: 22),
    };
  }

  /// id 显示名（溢出弹层用）
  String _navLabelOf(String id) => switch (id) {
    'nav.home' => '首页',
    'nav.vod' => '点播',
    'nav.live' => '电视',
    'nav.search' => '搜索',
    _ => () {
      final c = _shell.customTabById(id.substring('nav.custom.'.length));
      return c?.label ?? '标签页';
    }(),
  };

  /// TV Rail 项（原型 19 .ritem）：图标 22 + 文字 10 两行、64×54，末元 =
  /// UiActions id。首页/搜索两项受「外观-首页常驻/搜索常驻」开关联动
  ///（2026-09-24 用户实锤：静态表不吃开关，关了 Rail 还在），与移动端
  /// 底栏条件渲染同语义
  List<(IconData, IconData, String, String)> _tvRailItems() => [
    if (_shell.showHomeTab.value)
      (Icons.home_outlined, Icons.home, '首页', 'nav.home'),
    // 点播/电视可关（2026-10-20）：Rail 与底栏同源联动，
    // 否则关了底栏开关 Rail 还留着（2026-09-24 同款实锤）
    if (_shell.showVodTab.value)
      (Icons.movie_outlined, Icons.movie, '点播', 'nav.vod'),
    if (_shell.showLiveTab.value)
      (Icons.live_tv_outlined, Icons.live_tv, '电视', 'nav.live'),
    // 自定义特化项：Rail record 只装 IconData——emoji tab 的图标列
    // 退化用预设 iconKey 兜底（label 恒显示），§四
    for (final c in _shell.enabledCustomTabs)
      (
        customTabIconOf(c),
        customTabIconOf(c),
        c.label,
        'nav.custom.${c.id}',
      ),
    if (_shell.showSearchTab.value)
      (Icons.search_outlined, Icons.search, '搜索', 'nav.search'),
    (Icons.person_outline, Icons.person, '我的', 'nav.profile'),
    (Icons.favorite_outline, Icons.favorite, '收藏', 'nav.favorite'),
    (Icons.history_outlined, Icons.history, '历史', 'nav.history'),
    (Icons.settings_outlined, Icons.settings, '设置', 'nav.settings'),
  ];

  /// Rail 项 id → 壳 tab 下标（tab 项）；路由项返回 null。
  /// 关闭态返回 null（项已隐藏，防自动化残留 id 误切到相邻页）。
  /// 注意：点播/电视**页面恒挂载**，其 index 恒有效——关闭时返回 null 只是
  /// 「Rail 没有这一项」，程序化切页请走 `_onRailItemTap`/`switchToId`。
  int? _railTabTarget(String id) {
    // 自定义特化项：id 前缀通配反解（不需要逐 tab 分支，§四）
    if (id.startsWith('nav.custom.')) {
      final cid = id.substring('nav.custom.'.length);
      final list = _shell.enabledCustomTabs;
      final i = list.indexWhere((c) => c.id == cid);
      if (i < 0) return null; // 已删/停用的残留 id
      return _shell.customTabBaseIndex + i;
    }
    return switch (id) {
      'nav.home' => _shell.showHomeTab.value ? 0 : null,
      'nav.vod' => _shell.showVodTab.value ? _shell.vodTabIndex : null,
      'nav.live' => _shell.showLiveTab.value ? _shell.liveTabIndex : null,
      // 搜索 = 壳内 tab（TV 批次前底栏原语义）：推全屏路由会让底栏
      // 消失/高亮不跟走/壳内搜索 tab 不可达（2026-09-25 回归实锤）
      'nav.search' => _shell.showSearchTab.value ? _shell.searchTabIndex : null,
      'nav.profile' => _shell.profileTabIndex,
      _ => null,
    };
  }

  void _onRailItemTap(String id) {
    // 底栏「更多」溢出菜单（2026-10-03 用户拍板：容量裁剪吸收项）
    if (id == 'nav.more') {
      _showNavOverflowSheet();
      return;
    }
    final tab = _railTabTarget(id);
    if (tab != null) {
      _shell.switchTab(tab);
      _focusContentAfterFrame();
      return;
    }
    // 点播/电视关闭的只是「底栏可见性」，页面恒挂载——程序化入口
    //（自动化 tap nav.vod / MCP ui_tap / web 桥 ds.tab）仍应能切过去，
    // 否则关掉底栏开关后这些功能整片失效
    if (id == 'nav.vod' || id == 'nav.live') {
      final i = _shell.tabIndexOf(id);
      if (i >= 0) {
        _shell.switchTab(i);
        _focusContentAfterFrame();
        return;
      }
    }
    switch (id) {
      case 'nav.search':
        Get.toNamed(Routes.search);
      case 'nav.favorite':
        Get.toNamed(Routes.favorite);
      case 'nav.history':
        Get.toNamed(Routes.history);
      case 'nav.settings':
        Get.toNamed(Routes.settings);
    }
  }

  /// TV 形态 Rail（原型 19 .rail）：76dp 恒展开、图标+文字两行、选中
  /// primary-soft 底 + 左缘 3dp 指示条——「TV 恒展开，不靠悬停」。
  /// 项高随视口自适应收缩（TV 540dp 恒 54 满档；更矮的手机横屏不溢出）。
  /// 原型顶部的「DS」品牌方块已删（2026-09-24 用户质疑：不可点无功能、
  /// 3 米外不可辨，纯占位）——Rail 直接从首项开始，矮视口多 42dp 余量
  Widget _buildTvRail(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Obx(() {
      final idx = _shell.index.value;
      // 项列表必须在 Obx 同步段构建（showHomeTab/showSearchTab 开关联动）：
      // 放进 LayoutBuilder builder 就落在布局阶段，读 Rx 不注册依赖——
      // 开关切换后 Rail 纹丝不动（2026-09-24 实锤）
      final items = _tvRailItems();
      // 挖孔避让（2026-09-25 左缘死区实锤）：横屏常驻沉浸下系统栏 inset
      // 归零，MediaQuery.padding.left 即挖孔 safe inset（TV/无孔屏恒 0，
      // 布局与原型 19 完全一致）。Rail 贴屏幕物理左缘——背景与选中指示条
      // 吃满左缘，只有图标列右移到孔深之后；深药丸孔（>61dp）Rail 相应
      // 加宽。clamp 上限 96 防个别 ROM 异常值把 Rail 撑爆
      final cutout = MediaQuery.paddingOf(context).left.clamp(0.0, 96.0);
      final iconCx = max(
        Ds.tvRailWidth / 2,
        cutout + 15.0,
      ); // 15 = 半图标 11 + 间隙 4
      final railW = max(Ds.tvRailWidth, iconCx + 16.0);
      final iconShift = iconCx - railW / 2;
      return Container(
        width: railW,
        color:
            AppBackground.barColor(cs.brightness) ??
            AppBackground.scaffoldColor,
        child: LayoutBuilder(
          builder: (context, cons) {
            // 10 = 顶部留白；下限 32 保手机横屏矮视口（~390dp）不溢出
            //（TV 540dp 恒 54 满档）
            final itemH = ((cons.maxHeight - 10) / items.length).clamp(
              32.0,
              Ds.tvRailItemHeight,
            );
            return Column(
              children: [
                const SizedBox(height: 10),
                for (var i = 0; i < items.length; i++)
                  _tvRailItem(
                    context,
                    items[i],
                    idx == _railTabTarget(items[i].$4),
                    itemH,
                    railW,
                    iconShift,
                  ),
              ],
            );
          },
        ),
      );
    });
  }

  Widget _tvRailItem(
    BuildContext context,
    (IconData, IconData, String, String) item,
    bool selected,
    double itemH,
    double railW,
    double iconShift,
  ) {
    final cs = Theme.of(context).colorScheme;
    final tint = selected ? cs.primary : cs.onSurfaceVariant;
    return SizedBox(
      width: railW,
      height: itemH,
      child: Stack(
        alignment: Alignment.center,
        children: [
          // 图标列整体右移避挖孔（无孔设备 iconShift=0 布局不变）；translate
          // 不改布局槽位，hit test / 焦点几何随变换走
          Transform.translate(
            offset: Offset(iconShift, 0),
            child: DsFocusable(
              showBadge: false,
              borderRadius: 12,
              // 外部持久节点：返回键从内容区逃离时按 nav id 落当前项
              focusNode: _railNodeFor(item.$4),
              onActivate: () => _onRailItemTap(item.$4),
              child: GestureDetector(
                onTap: () => _onRailItemTap(item.$4),
                behavior: HitTestBehavior.opaque,
                child: Container(
                  width: 64,
                  height: itemH,
                  decoration: selected
                      ? BoxDecoration(
                          color: cs.primary.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(12),
                        )
                      : null,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(selected ? item.$2 : item.$1, size: 22, color: tint),
                      const SizedBox(height: 3),
                      Text(
                        item.$3,
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: 10,
                          height: 1,
                          fontWeight: selected
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: tint,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          // 左缘指示条（原型 .ritem.on::before：贴 Rail 左缘 3×26）
          if (selected)
            Positioned(
              left: 0,
              top: (itemH - 26) / 2,
              child: Container(
                width: 3,
                height: 26,
                decoration: BoxDecoration(
                  color: cs.primary,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 底栏选中态胶囊（自绘，替代 M3 内置 indicator——内置尺寸固定 64×32 且
/// 受 icon 槽约束压成短粗椭圆，9 项底栏实测 40×28、宽高比 1.43、直边段≈0，
/// "不够胶囊"2026-10-16 用户实锤）。
///
/// 尺寸：宽 = clamp(icon 槽宽-4, 36, 64)、高 24、全圆角 12 —— 9 项底栏取
/// 36×24（宽高比 1.5），宽项底栏取 64×24 长胶囊。内置 indicator 已由
/// theme（navigationBarTheme.indicatorColor=transparent）置透明。
///
/// 动画：**自持 controller 挂载时播一次**横向拉伸弹入（复刻内置动效）。
/// ⚠ 勿改用 TweenAnimationBuilder——隐式动画在 didUpdateWidget 路径会重算
/// tween，底栏高频 rebuild 场景（首页加载/重试）下选中胶囊整块透明闪烁
/// （2026-10-16 真机实锤）；自持 controller 在 State 复用期间不重播。
class _NavPill extends StatefulWidget {
  const _NavPill({required this.color, required this.child});

  final Color color;
  final Widget child;

  @override
  State<_NavPill> createState() => _NavPillState();
}

class _NavPillState extends State<_NavPill>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 250),
  );

  @override
  void initState() {
    super.initState();
    // 选中即挂载（M3 按状态切换 icon/selectedIcon）→ 每次选中播一次弹入
    _c.forward();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (context, pill) => Opacity(
        opacity: _c.value,
        child: Transform(
          alignment: Alignment.center,
          transform: Matrix4.diagonal3Values(0.55 + 0.45 * _c.value, 1.0, 1.0),
          child: pill,
        ),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final w = (constraints.maxWidth - 4).clamp(36.0, 64.0);
          return Container(
            width: w,
            height: 24,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: widget.color,
              // 全圆角胶囊：Ds.rCapsule(999) 由 Skia 自动收敛为高的一半
              // （24→12），语义即「胶囊」且免字面量（闸门 G1-3）
              borderRadius: BorderRadius.circular(Ds.rCapsule),
            ),
            child: widget.child,
          );
        },
      ),
    );
  }
}
