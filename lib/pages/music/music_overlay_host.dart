import 'dart:async' show Timer;

import 'package:ds_player/utils/wide_layout.dart';
import 'package:ds_player/pages/music/widgets/island_capsule.dart';
import 'package:ds_player/pages/music/widgets/music_mini_bar.dart';
import 'package:ds_player/pages/music/widgets/widget_morph.dart';
import 'package:ds_player/pages/pro/pro_section.dart';
import 'package:ds_player/plugin/mpv_kernel/utils/fullscreen.dart'
    show systemBarHidden;
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/services/music/music_widget_spec.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 路由观察（挂件显隐需要知道当前是否在音乐播放页）：
/// 注册进 GetMaterialApp.navigatorObservers，push/pop 后更新 Rx。
/// RouteObserver 的回调对所有 Route 触发（含 PopupRoute——showModalBottomSheet
/// /showDialog 等弹层路由，审计第二批 §四.7）：弹层打开期间挂件整体避让，
/// 否则悬浮层渲染在 Navigator 弹层之上（层级倒挂），穿透弹层可操作。
class MusicRouteObserver extends RouteObserver<PageRoute<dynamic>> {
  MusicRouteObserver._();

  static final MusicRouteObserver instance = MusicRouteObserver._();

  /// 当前命名路由（Rx：宿主 Obx 订阅）
  final route = ''.obs;

  /// Navigator 弹层（非 PageRoute 的 Route）计数：>0 即有弹层在前台
  final popupOpen = false.obs;
  int _popupCount = 0;

  /// 悬浮球态的迷你条展开标记（单击球 → true；收起/下滑/隐藏 → false）。
  /// 放宿主层而非 WidgetMorph State：进播放页会卸载挂件，返回后须回条态
  /// （设计 §三 BAR→FULL→BAR），展开态必须活过挂件生命周期。
  final showMiniBar = false.obs;

  void _set(String value) {
    // 首帧 mount 期间 didPush 会同步触发，写 Rx 会让宿主 Obx 在 build 中
    // 被标记重建（setState during build 实锤）——延迟到帧尾
    WidgetsBinding.instance.addPostFrameCallback((_) {
      route.value = value;
    });
  }

  /// 弹层计数维护：push +1 / pop·replace -1（非 PageRoute 才计数），
  /// replace 走 oldRoute 递减 + newRoute 递增，对称防漏。夹 0 防御
  /// 观察者中途注册导致的计数漂移。
  void _onPopupPush(Route<dynamic> route) {
    if (route is PageRoute<dynamic>) return;
    _popupCount++;
    popupOpen.value = true;
  }

  void _onPopupRemove(Route<dynamic> route) {
    if (route is PageRoute<dynamic>) return;
    if (_popupCount > 0) _popupCount--;
    popupOpen.value = _popupCount > 0;
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);
    _onPopupPush(route);
    if (route is PageRoute<dynamic>) {
      _set(route.settings.name ?? '');
    }
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPop(route, previousRoute);
    _onPopupRemove(route);
    _set(previousRoute?.settings.name ?? '');
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    super.didReplace(newRoute: newRoute, oldRoute: oldRoute);
    if (oldRoute != null) _onPopupRemove(oldRoute);
    if (newRoute != null) _onPopupPush(newRoute);
    _set(newRoute?.settings.name ?? '');
  }
}

/// 音乐挂件宿主（悬浮日志 §4.4 同款模式）：挂在 main.dart `_builder` 的
/// MediaQuery 覆盖之内、页面之外；只在自己的 Positioned 内命中，绝不吞页面
/// 事件。显隐只跟队列活跃走（不跟音乐总开关——开关关后已播队列仍可控制），
/// 叠加规则：播放页/视频全屏隐藏、视频接管前台隐藏（融合篇 §三）、
/// 挂件隐藏态（熔断区/长按菜单，隐藏后底部恢复 pill）。
/// 形态分发：悬浮球融合 → WidgetMorph；岛形胶囊 → IslandCapsule；关闭 → 无。
class MusicOverlayHost extends StatefulWidget {
  const MusicOverlayHost({super.key, required this.child});

  final Widget child;

  @override
  State<MusicOverlayHost> createState() => _MusicOverlayHostState();
}

class _MusicOverlayHostState extends State<MusicOverlayHost> {
  /// 播放方式汉字提醒显隐（控制器 modeToastSeq 驱动，居中浮层
  /// pill，1.6 秒自动隐；队列面板/播放页/音乐库/设置任一入口
  /// 切换都看得见，不被悬浮条与底栏挡）
  bool _modeToastVisible = false;
  Timer? _modeToastTimer;
  Worker? _modeToastWorker;

  @override
  void initState() {
    super.initState();
    _modeToastWorker = ever<int>(MusicController.to.modeToastSeq, (seq) {
      if (seq == 0 || !mounted) return;
      _modeToastTimer?.cancel();
      setState(() => _modeToastVisible = true);
      _modeToastTimer = Timer(const Duration(milliseconds: 1600), () {
        if (mounted) setState(() => _modeToastVisible = false);
      });
    });
    // 音乐分区内已有底栏上方迷你播放条（0.0.8），悬浮挂件让位防重复；
    // 切到影视/书籍恢复挂件。分区是 ValueNotifier，订阅重建宿主
    ProSection.current.addListener(_onSectionChanged);
    UiActions.bindScope('music', {
      // DebugAutomation music_* 之外的语义补充（控件级）
      'music.player.open': () => MusicController.to.openPlayerPage(),
      'music.library.open': () => Get.toNamed(Routes.musicLib),
      'music.widget.restore': () => MusicController.to.restoreWidget(),
    });
  }

  void _onSectionChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _modeToastTimer?.cancel();
    _modeToastWorker?.dispose();
    ProSection.current.removeListener(_onSectionChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final c = MusicController.to;
      final form = c.widgetForm.value;
      final currentRoute = MusicRouteObserver.instance.route.value;
      final inPlayerPage = currentRoute == Routes.music;
      // 横屏界面模式下系统栏常驻隐藏（TV 沉浸），systemBarHidden 不再
      // 表示「视频全屏」——视频播放中的让位由 videoForeground 条件承担
      // （2026-09-25 实锤：横屏下音乐球被本条件永久误伤隐藏）
      final fsHidden = systemBarHidden.value && !isLandscapeUiForm;
      // Navigator 弹层（showDialog/showModalBottomSheet 等 PopupRoute）打开
      // 时整体避让（审计第二批 §四.7）：悬浮层 z 序在弹层之上，不避让会
      // 穿透弹层可操作。Obx 同步段读 Rx 即注册依赖。
      final popupHidden = MusicRouteObserver.instance.popupOpen.value;
      // widgetVisible：stopped（播完/熔断停）队列不显示挂件——队列保留但
      // 没在播，常驻挂件会在视频起播前闪现（2026-09-22 用户实锤）
      final baseVisible = c.widgetVisible &&
          ProSection.current.value != 1 &&
          !inPlayerPage &&
          !fsHidden &&
          !popupHidden &&
          !c.videoForeground.value;
      // 球态宿主不因 widgetHidden 卸载：WidgetMorph 内部做缩隐动画
      final showBall = baseVisible && form == MusicWidgetForm.ball;
      final showIsland = baseVisible &&
          form == MusicWidgetForm.island &&
          !c.widgetHidden.value;
      final showPill = baseVisible &&
          form == MusicWidgetForm.ball &&
          c.widgetHidden.value;
      // 音乐分区悬浮播放条（xu 2026-12-14）：只要在音乐界面就
      // 出现，含推入的歌单/搜索页；全屏播放页/弹层时避让。
      // 壳路由（底栏在）悬在底栏上方，推入页悬在底部安全区上方
      final showMini = c.widgetVisible &&
          ProSection.current.value == 1 &&
          !inPlayerPage &&
          !fsHidden &&
          !popupHidden &&
          !c.videoForeground.value;
      // 播放方式汉字提醒：同步段读文案/锚点注册依赖，显隐由 seq 计时
      final modeToast = c.modeToastText.value;
      final modeAnchor = c.modeToastAnchor.value;
      if (!showBall &&
          !showIsland &&
          !showPill &&
          !showMini &&
          !_modeToastVisible) {
        return widget.child;
      }
      // LayoutBuilder 提供真实布局约束口径（悬浮件几何统一来源）：
      // Positioned.fill 给 WidgetMorph 全屏约束（其内部 LayoutBuilder 会断
      // ParentData 链，Positioned 必须放进它自建的 Stack）；岛形胶囊的
      // 展开宽度吃 screenWidth（MediaQuery.sizeOf 是等效口径，uiScale≠1
      // 时与真实约束错位）
      return LayoutBuilder(
        builder: (context, cons) => Stack(
          fit: StackFit.passthrough,
          children: [
            widget.child,
            if (showBall) const Positioned.fill(child: WidgetMorph()),
            if (showIsland)
              IslandCapsule(screenWidth: cons.biggest.width),
            if (showPill) const _WidgetRestorePill(),
            if (showMini)
              Positioned(
                left: 12,
                right: 12,
                // 壳路由：底栏高 Ds.navBarHeight=54（另含底部安全区），
                // 悬浮条底边抬到安全区+66，底栏完整露在下边可点
                // （xu 2026-12-15：悬浮卡片把下边菜单挡住了，往上做；
                // 此前路由观察者没注册，currentRoute 恒空、一直按
                // 推入页 14 偏移压在底栏上）。推入页无底栏，贴安全区+14。
                bottom: MediaQuery.paddingOf(context).bottom +
                    (currentRoute == Routes.shell ? 66 : 14),
                child: const MusicMiniBar(),
              ),
            if (_modeToastVisible && modeToast.isNotEmpty)
              _ModeToast(text: modeToast, anchor: modeAnchor),
          ],
        ),
      );
    });
  }
}

/// 挂件隐藏后的底部恢复 pill（融合篇 §三「底部 toast 提示可恢复」，原型同款）
class _WidgetRestorePill extends StatelessWidget {
  const _WidgetRestorePill();

  @override
  Widget build(BuildContext context) {
    final bottom = MediaQuery.paddingOf(context).bottom;
    return Positioned(
      left: 0,
      right: 0,
      bottom: bottom + 36,
      child: Center(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: MusicController.to.restoreWidget,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
            decoration: BoxDecoration(
              color: AppColors.text1,
              borderRadius: BorderRadius.circular(22),
            ),
            child: Text(
              '挂件已隐藏 · 播放继续中 · 点此恢复',
              style: TextStyle(fontSize: 12, color: AppColors.bgApp),
            ),
          ),
        ),
      ),
    );
  }
}

/// 播放方式提醒（xu 2026-12-15）：只显示四字方式名，字号 14，
/// 半透明底看得清、无下划线；只给纯图标方式钮（播放页）用，
/// 放按钮上方居中，不挡左右相邻按钮；带方式名的按钮不弹
/// 提醒（按钮本身有字）；无锚点回落底部控件上方居中。
class _ModeToast extends StatelessWidget {
  const _ModeToast({required this.text, required this.anchor});

  final String text;
  final Rect? anchor;

  @override
  Widget build(BuildContext context) {
    const toastH = 30.0;
    // 四字 14 号 + 左右内边距，估宽用于贴边翻转
    const toastW = 84.0;
    final size = MediaQuery.sizeOf(context);
    final a = anchor;
    double left;
    double top;
    if (a == null) {
      left = (size.width - toastW) / 2;
      top = size.height - MediaQuery.paddingOf(context).bottom - 150;
    } else {
      // 按钮上方居中：不挡左右相邻按钮（xu 2026-12-15 实锤
      // 放右边挡住播放列表钮）；上方放不下翻到按钮下方
      left = (a.center.dx - toastW / 2).clamp(8.0, size.width - toastW - 8);
      top = a.top - toastH - 8;
      if (top < 8) top = a.bottom + 8;
      top = top.clamp(8.0, size.height - toastH - 8);
    }
    return Positioned(
      left: left,
      top: top,
      child: IgnorePointer(
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.55),
            borderRadius: BorderRadius.circular(999),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Text(
              text,
              style: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: Colors.white,
                decoration: TextDecoration.none,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
