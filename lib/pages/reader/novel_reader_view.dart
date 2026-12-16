import 'dart:async' show Timer, unawaited;
import 'dart:math' show pow;

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/pages/detail/detail_controller.dart';
import 'package:ds_player/pages/reader/page_compositor.dart';
import 'package:ds_player/pages/reader/reader_controller.dart';
import 'package:ds_player/pages/reader/widgets/chapter_picker_sheet.dart';
import 'package:ds_player/pages/reader/widgets/novel_page_body.dart';
import 'package:ds_player/pages/reader/widgets/reader_bottom_bar.dart';
import 'package:ds_player/pages/reader/widgets/reader_chapter_sheet.dart';
import 'package:ds_player/pages/reader/widgets/reader_extras_sheet.dart';
import 'package:ds_player/pages/reader/widgets/reader_footer.dart';
import 'package:ds_player/pages/reader/widgets/reader_settings_sheet.dart';
import 'package:ds_player/pages/reader/widgets/reader_top_bar.dart';
import 'package:ds_player/pages/reader/widgets/tts_bar.dart';
import 'package:ds_player/services/book/legado_content_image.dart';
import 'package:ds_player/services/book/reader_extras_service.dart';
import 'package:ds_player/services/book/reader_tts_service.dart';
import 'package:ds_player/services/book/volume_key_service.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/reader_theme.dart';
import 'package:ds_player/utils/tv_keys.dart';
import 'package:flutter/services.dart'
    show
        Clipboard,
        ClipboardData,
        KeyDownEvent,
        KeyRepeatEvent,
        KeyUpEvent;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 小说阅读视图（docs/reader/READER-DESIGN.md §4.3 + §八 + 升级稿）：
/// 内嵌与全屏沉浸共用。内嵌恒滚动（升级稿 §6.1.1）；全屏沉浸按设置
/// pageMode 渲染滚动/左右滑动/覆盖三模式。含页脚信息行、亮度遮罩、
/// 自动滚动、chrome 焦点移交（§8.2 修 TV 不可达实锤）。
class NovelReaderView extends StatefulWidget {
  const NovelReaderView({super.key, this.immersive = false});

  /// 全屏沉浸壳：顶栏返回 = 关全屏回详情；false = 详情内嵌（顶栏无返回）
  final bool immersive;

  @override
  State<NovelReaderView> createState() => _NovelReaderViewState();
}

class _NovelReaderViewState extends State<NovelReaderView>
    with WidgetsBindingObserver {
  ReaderController get _reader => Get.find<ReaderController>();

  final ScrollController _scroll = ScrollController();

  /// 翻页体系控制器（设计稿风险节：与滚动体系互斥——同一时刻只允许
  /// 一个活滚动体系，按 pageMode 单例持有，切换彻底 dispose 旧值）
  PageController? _pageController;

  String _pageBuildKey = '';
  int _pageCount = 1;

  /// 连点翻页目标页：动画未落位时页码还没变，旧版
  /// 快速连点每次都 animate 到同一页（只翻一页）
  int _pageTarget = 0;
  bool _pageAnimating = false;
  int _pageAnimSeq = 0;
  bool _chapterFlipPending = false;

  bool _chromeVisible = false;

  // 点按判定（Pro 0.0.40）：正文每段 SelectableText 的 tap 识别器在手势
  // 竞技场赢过外层 GestureDetector，点在字上（几乎全屏）菜单不出、只有
  // 点空白边距才灵。改走 Listener 原始指针：短按小位移即点按，不经竞技
  // 场；长按（选字）时长超阈值不触发，滑动位移超阈值不触发。
  int? _tapPointer;
  Offset _tapDownPos = Offset.zero;
  DateTime _tapDownAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _hasSelection = false;
  bool _selectionAtDown = false;
  int? _buttonPointer;

  /// BACK 收栏后等待消费的 KeyUp 尾巴：Android 引擎对**未被消费的 BACK
  /// KeyUp** 兜底 popRoute（标准 KEYCODE_BACK 语义在 up 触发）——chrome
  /// 层 KeyDown 收栏后焦点已回正文，KeyUp 冒泡到 _onKey，不消费会把
  /// 详情页/全屏直接退出（九期真机实锤「BACK 收不了栏反而退出」）
  bool _chromeBackSwallow = false;

  /// TV 键位焦点层（正文态收键）；chrome 唤出后焦点移交顶栏首按钮
  final FocusNode _readerFocus = FocusNode(debugLabel: 'novelReaderKeys');
  final FocusNode _chromeSeed = FocusNode(debugLabel: 'novelChromeSeed');

  /// chrome 顶/底栏 Focus 显式节点（五期）：_chromeOrderedNodes 以此
  /// 收集 chrome 子树内可焦按钮
  final FocusNode _chromeTopNode = FocusNode(debugLabel: 'novelChromeTop');
  final FocusNode _chromeBottomNode = FocusNode(
    debugLabel: 'novelChromeBottom',
  );

  /// 进度恢复：进入/翻章时按滚动比例定位（滚动模式消费；翻页模式在
  /// 排版时直接读 _reader.novelScrollRatio 换算 initialPage）
  double? _pendingRatio;

  /// 续滑翻章：滚动=底部纵向上滑 / 翻页=首末页横向越滑，同 72px + 2s
  double _overscroll = 0;
  DateTime _flipCooldownUntil = DateTime.fromMillisecondsSinceEpoch(0);

  static const double _flipThreshold = 72;
  static const Duration _flipCooldown = Duration(seconds: 2);

  // ===== 自动滚动（升级稿 §7.4，滚动模式专属）=====
  Timer? _autoTimer;
  String _autoSignature = '';
  int _stuckTicks = 0;
  bool _autoFlipPending = false;

  /// 页脚进度文本（滚动 = 42% / 翻页 = 3/14；ValueNotifier 直驱页脚，
  /// 不经 setState 全树重建）
  final ValueNotifier<String> _progressText = ValueNotifier<String>('');

  Worker? _autoWorker;
  Worker? _volumeWorker;
  Worker? _closeTickWorker;

  @override
  void initState() {
    super.initState();
    // 重挂（切集 resolving 原位替换）时清掉上一实例的让位信号：新实例
    // chrome 恒收起，残留 true 会让详情页 BACK 白让一次位
    _reader.previewChromeVisible = false;
    _pendingRatio = _reader.novelScrollRatio > 0.001
        ? _reader.novelScrollRatio
        : null;
    // TV 内嵌态焦点抢占（四期用户实锤：详情页内嵌播放小说时 OK 全死）：
    // autofocus 不抢占已有焦点——详情页焦点还在 route scope/选集格上，阅读
    // 器键位（OK 呼 chrome/方向键）全部收不到。**单次 postFrame 实测不够**
    // （正文异步解析完成才可见，挂载早于内容，route scope 会压回焦点），
    // 改三段重试覆盖全部时序；全屏路由态 hasFocus 短路幂等无害。
    // 抢占限「焦点真空」：切集 resolving 会把播放区原位替换成 loading，
    // 本 State 随之卸载重挂——若此时用户焦点在选集格（具体控件）上，
    // 无条件抢占会把焦点吞回阅读区（九期用户实锤）。primaryFocus 为
    // null 或 route scope 空转持焦（FocusScopeNode，四期 OK 全死场景）
    // 时才接管，用户焦点永不被程序抢
    void tryGrab() {
      if (!mounted || _readerFocus.hasFocus) return;
      final cur = FocusManager.instance.primaryFocus;
      if (cur != null && cur is! FocusScopeNode) return;
      _readerFocus.requestFocus();
    }

    WidgetsBinding.instance.addPostFrameCallback((_) => tryGrab());
    Future.delayed(const Duration(milliseconds: 800), tryGrab);
    Future.delayed(const Duration(milliseconds: 2000), tryGrab);
    UiActions.bindScope('reader', {
      // 显式返回（不依赖 chrome 显隐/焦点遍历）：关全屏回详情
      'reader.back': Get.back,
      'reader.settings': () => ReaderSettingsSheet.show(context),
      'reader.chapters': () => ReaderChapterSheet.show(context),
      'reader.prev': () => _reader.prevChapter(),
      'reader.next': () => _reader.nextChapter(),
      'reader.chrome_toggle': () => _setChrome(!_chromeVisible),
      'reader.fullscreen': () =>
          widget.immersive ? Get.back() : Get.toNamed('/reader'),
      'reader.theme_next': _cycleTheme,
      // ===== 升级稿 §九 自动化增补 =====
      'reader.tab.font': () => ReaderSettingsSheet.show(context, initialTab: 0),
      'reader.tab.layout': () =>
          ReaderSettingsSheet.show(context, initialTab: 1),
      'reader.tab.theme': () =>
          ReaderSettingsSheet.show(context, initialTab: 2),
      'reader.tab.misc': () => ReaderSettingsSheet.show(context, initialTab: 3),
      'reader.page.next': () => _pageBy(1),
      'reader.page.prev': () => _pageBy(-1),
      'reader.autoscroll': _toggleAutoScroll,
      'reader.dim_cycle': _cycleDim,
      'reader.pagemode_next': _cyclePageMode,
    });
    // 自动滚动启停随设置联动（开关/切模式即时生效）；进页面同步一次
    // （worker 只在变化时触发，autoScroll 已开时直接进入不会续跑）
    _autoWorker = ever<NovelReaderSettings>(
      _reader.novelSettings,
      (_) => _syncAutoScroll(),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncAutoScroll());
    // 音量键翻页（Pro 0.0.24）：仅全屏沉浸注册，开关变化即时同步
    if (widget.immersive) {
      VolumeKeyService.register(_onVolumeKey,
          enabled: _reader.novelSettings.value.volumeKeyPage);
      _volumeWorker = ever<NovelReaderSettings>(
        _reader.novelSettings,
        (s) => VolumeKeyService.setEnabled(s.volumeKeyPage),
      );
    }
    // 内嵌实例：全屏关闭时按 ratio 一次性回同步（comic
    // fullscreenCloseTick 同构，升级稿风险节顺手项）
    if (!widget.immersive) {
      _closeTickWorker = ever<int>(_reader.fullscreenCloseTick, (_) {
        final ratio = _reader.novelScrollRatio;
        if (ratio <= 0.001 || !_scroll.hasClients) return;
        final max = _scroll.position.maxScrollExtent;
        if (max <= 0) return;
        _scroll.jumpTo((max * ratio).clamp(0.0, max));
      });
    }
  }

  @override
  void dispose() {
    // 退出阅读停听书（Pro）
    unawaited(ReaderTtsService.instance.stop());
    _autoWorker?.dispose();
    _volumeWorker?.dispose();
    if (widget.immersive) VolumeKeyService.unregister(_onVolumeKey);
    _closeTickWorker?.dispose();
    _autoTimer?.cancel();
    _pageController?.dispose();
    _progressText.dispose();
    UiActions.unbindOwner('reader');
    _scroll.dispose();
    _chromeSeed.dispose();
    _chromeTopNode.dispose();
    _chromeBottomNode.dispose();
    _readerFocus.dispose();
    super.dispose();
  }

  /// 当前是否翻页模式（升级稿 §6.1.1：仅全屏沉浸生效，内嵌恒滚动）
  bool _paging(NovelReaderSettings s) =>
      widget.immersive && s.pageMode != ReaderPageMode.scroll;

  /// 主题循环切换（跟随壳子 → 浅色组 → 深色组，分组序与枚举序解耦）
  void _cycleTheme() {
    const order = <ReaderThemeMode>[
      ReaderThemeMode.adaptive,
      ...kReaderLightThemes,
      ...kReaderDarkThemes,
    ];
    final s = _reader.novelSettings.value;
    final next = order[(order.indexOf(s.theme) + 1) % order.length];
    _reader.updateNovelSettings(s.copyWith(theme: next));
    SmartDialog.showToast('阅读主题：${readerThemeLabel(next)}');
  }

  /// 阅读亮度遮罩循环 0 → 25% → 50% → 0（§九验收用）
  void _cycleDim() {
    final s = _reader.novelSettings.value;
    final next = s.dimLevel < 0.125
        ? 0.25
        : s.dimLevel < 0.375
        ? 0.5
        : 0.0;
    _reader.updateNovelSettings(s.copyWith(dimLevel: next));
    SmartDialog.showToast('阅读亮度：${(next * 100).round()}%');
  }

  /// 翻页模式循环：滚动 → 左右滑动 → 覆盖（§九；仿真 = Pro 预留不进循环）
  void _cyclePageMode() {
    final s = _reader.novelSettings.value;
    const order = [
      ReaderPageMode.scroll,
      ReaderPageMode.horizontal,
      ReaderPageMode.cover,
    ];
    final next = order[(order.indexOf(s.pageMode) + 1) % order.length];
    _reader.updateNovelSettings(s.copyWith(pageMode: next));
    SmartDialog.showToast(
      '翻页模式：${switch (next) {
        ReaderPageMode.scroll => '滚动',
        ReaderPageMode.horizontal => '左右滑动',
        ReaderPageMode.cover => '覆盖',
        ReaderPageMode.simul => '仿真',
      }}',
    );
  }

  void _toggleAutoScroll() {
    final s = _reader.novelSettings.value;
    _reader.updateNovelSettings(s.copyWith(autoScroll: !s.autoScroll));
  }

  // ===== chrome 显隐 + 焦点移交（升级稿 §8.2）=====

  /// chrome 显隐统一入口：唤出即焦点移交顶栏首按钮（方向键自然落入
  /// SDK 默认遍历，修 _onKey 全量 handled 导致按钮不可达的实锤）；
  /// 收起时焦点强制归位正文（防「焦点挂空」——AnimatedSlide 移出屏幕
  /// 后按钮仍在树上，焦点留在上面 BACK/OK 行为错乱）
  void _setChrome(bool visible) {
    if (!mounted || _chromeVisible == visible) return;
    setState(() => _chromeVisible = visible);
    // 内嵌实例上报 chrome 显隐：详情页 PopScope 回调据此让位（BACK 只
    // 收栏不退详情页，详见 ReaderController.previewChromeVisible）
    if (!widget.immersive) _reader.previewChromeVisible = visible;
    if (visible) {
      _chromeSeed.requestFocus();
    } else if (FocusManager.instance.primaryFocus != _readerFocus) {
      // 判定必须用严格主焦点：hasFocus 是「自己或后代持焦」，而 chrome
      // 子树挂在正文 Focus 内——seed 持焦时 hasFocus 恒 true，归位永远
      // 被短路（九期真机实锤：BACK 收栏后焦点错留 chrome 按钮）
      _readerFocus.requestFocus();
    }
  }

  /// chrome 子树内可焦节点按屏幕读序排列（rect 先行后列）。
  /// 自算序列是五期最终方案：policy.next/previous 是黑盒——内部自行
  /// requestFocus（异步生效，同步判定拿旧焦点）且会跨 Group 跳出 chrome
  /// 串到详情页控件（真机实锤按右跳 dsFocusable）
  List<FocusNode> _chromeOrderedNodes() {
    final nodes =
        [
            ..._chromeTopNode.descendants,
            ..._chromeBottomNode.descendants,
          ].where((n) => n.canRequestFocus && n.context != null).toList()
          ..sort((a, b) {
            final ra = a.context!.findRenderObject();
            final rb = b.context!.findRenderObject();
            if (ra is! RenderBox || !ra.hasSize) return 0;
            if (rb is! RenderBox || !rb.hasSize) return 0;
            final pa = ra.localToGlobal(Offset.zero);
            final pb = rb.localToGlobal(Offset.zero);
            if ((pa.dy - pb.dy).abs() > 24) return pa.dy.compareTo(pb.dy);
            return pa.dx.compareTo(pb.dx);
          });
    return nodes;
  }

  /// BACK 分层走 build 顶层的 PopScope（canPop=!_chromeVisible）：遥控
  /// BACK 未被 KeyEvent 消费时引擎转 popRoute → navigator.maybePop →
  /// ModalRoute.popDisposition 查 PopScope 注册——canPop=false 时回调
  /// onPopInvokedWithResult(didPop:false) 且不 pop，收栏即可。注意
  /// handlePopRoute 对 observer 是**正序遍历**（SDK binding.dart 实锤），
  /// _WidgetsAppState 恒先答（直接 maybePop 弹路由），didPopRoute 覆写
  /// 永远轮不到（七期方案死代码已删）——「后注册先问」的注释是误记

  /// chrome 内按键处理（八期内嵌焦点流重构，漫画版同款）：
  /// - ←→ = 按钮间读序循环移动（顶栏⇄底栏跨栏相连）
  /// - ↓ 顶栏 → 显式跨底栏；↑ 底栏 → 显式回顶栏
  /// - 顶栏按 ↑ / 底栏按 ↓ = **出栏**：放行走 SDK 几何遍历，焦点落到
  ///   详情页上下相邻控件——内嵌态逃逸通道（用户实锤焦点出不了控制栏）
  /// - BACK 收栏焦点回正文
  KeyEventResult _onChromeKey(FocusNode node, KeyEvent event) {
    // BACK 的 Down 收栏、Down/Up 全消费：只消费 Down 的话 Up 会在焦点
    // 归位正文后无人接——引擎兜底 popRoute 退出所在路由（九期实锤）
    if (TvKeys.isBack(event.logicalKey) && event is! KeyRepeatEvent) {
      if (event is KeyDownEvent) {
        _setChrome(false);
        _chromeBackSwallow = true;
      }
      return .handled;
    }
    if (event is KeyDownEvent && _chromeVisible) {
      final key = event.logicalKey;
      final cur = FocusManager.instance.primaryFocus;
      if (cur == null) return .ignored;
      final inTop =
          cur == _chromeTopNode || cur.ancestors.contains(_chromeTopNode);
      final inBottom =
          cur == _chromeBottomNode || cur.ancestors.contains(_chromeBottomNode);
      // ↑↓：顶/底栏间显式跨栏；边界出栏放行几何遍历
      if (TvKeys.isDown(key) || TvKeys.isUp(key)) {
        final goingBottom = TvKeys.isDown(key);
        final inSourceRow = goingBottom ? inTop : inBottom;
        if (inSourceRow) {
          final targetRoot = goingBottom ? _chromeBottomNode : _chromeTopNode;
          final row =
              targetRoot.descendants
                  .where((n) => n.canRequestFocus && n.context != null)
                  .toList()
                ..sort((a, b) {
                  final ra = a.context!.findRenderObject();
                  final rb = b.context!.findRenderObject();
                  if (ra is! RenderBox || !ra.hasSize) return 0;
                  if (rb is! RenderBox || !rb.hasSize) return 0;
                  return ra
                      .localToGlobal(Offset.zero)
                      .dx
                      .compareTo(rb.localToGlobal(Offset.zero).dx);
                });
          if (row.isNotEmpty) {
            final curX = (cur.context!.findRenderObject()! as RenderBox)
                .localToGlobal(Offset.zero)
                .dx;
            FocusNode best = row.first;
            for (final n in row) {
              final nx = (n.context!.findRenderObject()! as RenderBox)
                  .localToGlobal(Offset.zero)
                  .dx;
              if ((nx - curX).abs() <
                  ((best.context!.findRenderObject()! as RenderBox)
                              .localToGlobal(Offset.zero)
                              .dx -
                          curX)
                      .abs()) {
                best = n;
              }
            }
            best.requestFocus();
            return .handled;
          }
        }
        // 底栏按 ↓ / 顶栏按 ↑：出栏（详情页下方/上方控件）
        return .ignored;
      }
      // ←→：按钮间读序循环移动
      final forward = TvKeys.isRight(key);
      final backward = TvKeys.isLeft(key);
      if (forward || backward) {
        final nodes = _chromeOrderedNodes();
        final i = nodes.indexOf(cur);
        if (i < 0) return .ignored;
        final j = forward
            ? (i + 1) % nodes.length
            : (i - 1 + nodes.length) % nodes.length;
        nodes[j].requestFocus();
        return .handled;
      }
    }
    return .ignored;
  }

  /// TV 遥控键位（升级稿 §8.3 矩阵）：
  /// - 滚动模式：←→ 翻章、↑↓ 滚动、OK 唤出/收起 chrome（移交焦点）；
  /// - 翻页模式：←→↑↓ 翻页（章边界自动跨章）、OK chrome；
  /// - 自动滚动开启：任何键 = 关（§7.4 一次性语义）。
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    // BACK 尾巴消费：chrome 层收栏（KeyDown）后焦点已归正文，跟来的
    // KeyUp 在此消费——不消费会被引擎兜底 popRoute 退出所在路由
    if (event is KeyUpEvent && TvKeys.isBack(event.logicalKey)) {
      if (_chromeBackSwallow) {
        _chromeBackSwallow = false;
        return .handled;
      }
      return .ignored;
    }
    if (event is! KeyDownEvent) return .ignored;
    final key = event.logicalKey;
    final s = _reader.novelSettings.value;
    if (s.autoScroll) {
      _reader.updateNovelSettings(s.copyWith(autoScroll: false));
      return .handled;
    }
    // 焦点在 chrome 按钮上（_onKey 挂正文 Focus，chrome 子树的按键会
    // 冒泡到这里——不放行 OK 会被本 handler 抢走 toggle chrome，按钮的
    // ActivateIntent 永远收不到；方向键同理会被拦成翻章而非按钮间移动。
    // 四期真机实锤：chrome 呼出后按钮全部按不了）→ 全部放行走 SDK 默认
    // 遍历/激活；BACK 已由 chrome 层 _onChromeKey 在更深处先消费
    final focus = FocusManager.instance.primaryFocus;
    if (_chromeVisible && focus != null && focus != _readerFocus) {
      return .ignored;
    }
    if (TvKeys.isOk(key)) {
      _setChrome(!_chromeVisible);
      return .handled;
    }
    // chrome 开着但焦点在正文（触摸/UiActions 呼出的形态）：BACK 收栏
    //（焦点已在正文，KeyUp 仍冒泡到本 handler 被尾巴逻辑消费）
    if (TvKeys.isBack(key) && _chromeVisible) {
      _setChrome(false);
      _chromeBackSwallow = true;
      return .handled;
    }
    // 内嵌态（八期内嵌焦点流重构，漫画版同款）：←→ 几何出阅读区——
    // 详情页元数据列/选集板可与阅读区互相到达，翻章走 chrome 底栏
    if (!widget.immersive && (TvKeys.isLeft(key) || TvKeys.isRight(key))) {
      return .ignored;
    }
    if (_paging(s)) {
      if (TvKeys.isLeft(key) || TvKeys.isUp(key)) {
        _pageBy(-1);
        return .handled;
      }
      if (TvKeys.isRight(key) || TvKeys.isDown(key)) {
        _pageBy(1);
        return .handled;
      }
      return .ignored;
    }
    if (TvKeys.isLeft(key)) {
      _reader.prevChapter();
      return .handled;
    }
    if (TvKeys.isRight(key)) {
      _reader.nextChapter();
      return .handled;
    }
    if (TvKeys.isUp(key) || TvKeys.isDown(key)) {
      if (!_scroll.hasClients) return .ignored;
      final m = _scroll.position;
      _scroll.animateTo(
        (m.pixels + (TvKeys.isDown(key) ? 1 : -1) * m.viewportDimension * 0.6)
            .clamp(0.0, m.maxScrollExtent),
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOutCubic,
      );
      return .handled;
    }
    return .ignored;
  }

  // ===== 翻页体系（P1b）=====

  /// 前/后翻页；章边界自动跨章（§6.4）。滚动模式映射翻章（§九）。
  /// 仿真 = Pro 预留：落盘值命中时按翻页体系处理（cover 回落）。
  void _pageBy(int dir) {
    _hasSelection = false; // 翻页后旧选区已失效，不卡后续点按
    if (!_paging(_reader.novelSettings.value)) {
      dir > 0 ? _reader.nextChapter() : _reader.prevChapter();
      return;
    }
    final c = _pageController;
    if (c == null || !c.hasClients || _pageCount == 0) return;
    // 非动画期以 PageView 实际落位为准：手滑打断点按动画后
    // _pageTarget 停在旧目标，下一次点按会跳错页（脱节）
    final base = _pageAnimating
        ? _pageTarget
        : (c.page?.round() ?? _pageTarget);
    final next = base + dir;
    if (next >= 0 && next < _pageCount) {
      _pageTarget = next;
      _pageAnimating = true;
      final seq = ++_pageAnimSeq;
      unawaited(c
          .animateToPage(
            next,
            duration: const Duration(milliseconds: 240),
            curve: Curves.easeOutCubic,
          )
          .whenComplete(() {
        if (seq != _pageAnimSeq) return;
        _pageAnimating = false;
        // 动画被手滑打断时实际落位不是 next：目标跟随落位，
        // 后续手滑 onPageChanged 继续同步
        if (c.hasClients) {
          _pageTarget = (c.page?.round() ?? next)
              .clamp(0, _pageCount - 1);
        }
      }));
    } else if (!_chapterFlipPending) {
      // 章边界连点只翻一次章，防动画/加载期重复 nextChapter 跳章
      _chapterFlipPending = true;
      unawaited(() async {
        try {
          if (next < 0) {
            if (_reader.chapterIndex > 0) await _reader.prevChapter();
          } else if (_reader.chapterIndex < _reader.chapterTotal - 1) {
            await _reader.nextChapter();
          }
        } finally {
          _chapterFlipPending = false;
        }
      }());
    }
  }

  /// 音量键翻页：滚动模式滚一屏，翻页模式翻页
  void _onVolumeKey(int dir) {
    if (!mounted) return;
    if (_paging(_reader.novelSettings.value)) {
      _pageBy(dir);
    } else if (_scroll.hasClients) {
      final m = _scroll.position;
      _scroll.animateTo(
        (m.pixels + dir * m.viewportDimension * 0.9)
            .clamp(0.0, m.maxScrollExtent),
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOutCubic,
      );
    }
  }

  /// 点击三分区（§6.1）：左 1/3 上一页、右 1/3 下一页、中 1/3 chrome
  void _onPageTap(double dx) {
    final w = MediaQuery.sizeOf(context).width;
    if (dx < w / 3) {
      _pageBy(-1);
    } else if (dx > w * 2 / 3) {
      _pageBy(1);
    } else {
      _setChrome(!_chromeVisible);
    }
  }

  void _onTapPointerDown(PointerDownEvent e) {
    _stopAutoScrollByTouch();
    if (_tapPointer != null) return;
    _tapPointer = e.pointer;
    _tapDownPos = e.position;
    _tapDownAt = DateTime.now();
    _selectionAtDown = _hasSelection;
  }

  void _onTapPointerUp(PointerUpEvent e) {
    if (e.pointer != _tapPointer) return;
    _tapPointer = null;
    final wasButton = e.pointer == _buttonPointer;
    // 用完即清：pointer id 会被系统复用，旧版不清导致点过翻章
    // 按钮后，后续同 id 点正文永远被当按钮点、菜单失效
    _buttonPointer = null;
    final dt = DateTime.now().difference(_tapDownAt).inMilliseconds;
    final moved = (e.position - _tapDownPos).distance;
    // 长按选字（>=400ms）/滑动翻页滚动（位移>=24）/翻章按钮
    // 都不算点按分区；快速轻点立即开关上下栏或翻页
    if (dt >= 400 || moved >= 24 || wasButton) return;
    if (_selectionAtDown) {
      // 点按消选区只吃这一次；旧版 _hasSelection 不复位会
      // 把之后所有点按都挡掉（选字后翻页/菜单卡死）
      _hasSelection = false;
      _selectionAtDown = false;
      return;
    }
    if (_paging(_reader.novelSettings.value)) {
      _onPageTap(e.position.dx);
    } else {
      _setChrome(!_chromeVisible);
    }
  }

  /// 翻页排版（LayoutBuilder 内同步排版，指纹命中零成本）：
  /// 版心 = 屏 - 三向边距 - 固定章题 - 页脚占位（§6.2 + 用户实锤补章题：
  /// 滚动模式有固定章题而翻页没有，视觉割裂），指纹含 viewport 天然隔离
  /// 内嵌/全屏两套排版结果。horizontal/cover → PageView（cover = 出页
  /// 钉住补偿）；simul = Pro 预留未实现，落盘值命中按 cover 回落。
  Widget _buildPaged(
    BuildContext context,
    NovelChapterContent content,
    NovelReaderSettings s,
    ReaderPalette p,
    double mTop,
    double mBottom,
  ) {
    final media = MediaQuery.sizeOf(context);
    final maxW = (s.dualPage && media.width > media.height)
        ? 1100.0
        : 640.0;
    final contentW = (media.width - 2 * s.pageMargin).clamp(80.0, maxW);
    final titleH = _ChapterHeader.heightOf(s, singleLine: true);
    // 版心公式与渲染实际严格同式（2026-10-13 修页内容恒定溢出 1.5~8.5px
    // 黄黑条）：渲染侧从屏高里实际扣掉的是——章题区（mTop + vMarginTop +
    // titleH，header padding 含 vMarginTop）+ 页 padding 上边距（又一个
    // vMarginTop）+ 页 padding 下边距（vMarginBottom + 4）+ 页脚遮让
    // （footerHeight + mBottom，footer 叠加不占布局但视觉要让位）
    final contentH =
        (media.height -
                mTop -
                s.vMarginTop * 2 -
                titleH -
                (s.vMarginBottom + s.footerHeight() + mBottom) -
                4)
            .clamp(80.0, double.infinity);
    final pages = PageCompositor.compose(
      content: content.content,
      style: PageLayoutStyle(
        fontSize: s.fontSize,
        bold: s.bold,
        fontFamily: s.fontFamily,
        letterSpacing: s.letterSpacing,
        lineHeight: s.lineHeight,
        paraSpacing: s.paraSpacing,
      ),
      viewport: Size(contentW, contentH),
    );
    // 章/页数/模式变化 → 重建控制器（风险节铁律：翻章必须换 controller，
    // 防 PageView 复用旧章页缓存；pageMode 入指纹——滚动↔翻页往返时
    // 按 novelScrollRatio 重算 initialPage，否则 PageController 复用旧
    // 位置、页脚页码与内容不同步实锤）；initialPage 按 ratio 语义恢复
    // （切模式/重排保位与历史进度同一公式 §6.3）
    final buildKey = '${content.hashCode}|${pages.length}|${s.pageMode.index}';
    if (_pageBuildKey != buildKey) {
      _pageController?.dispose();
      final ratio = _reader.novelScrollRatio;
      final initial = ratio > 0.001 && pages.isNotEmpty
          ? ((ratio * pages.length) - 0.5).round().clamp(0, pages.length - 1)
          : 0;
      _pageController = PageController(initialPage: initial);
      _pageTarget = initial;
      _pageAnimSeq++;
      _pageAnimating = false;
      _hasSelection = false;
      _pageBuildKey = buildKey;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        // initialPage 只在 position 首次 attach 应用；换 controller 时
        // PageView 可能保留旧视觉位（滚动↔翻页往返实锤）——显式钉一次
        if (_pageController?.hasClients == true) {
          _pageController!.jumpToPage(initial);
        }
        _setProgressText(pages.isEmpty ? '' : '${initial + 1}/${pages.length}');
        _warmNextChapter(s, contentW, contentH);
      });
    }
    _pageCount = pages.length;

    // 仿真 = Pro 预留（实现已裁撤）：落盘值命中按 cover 回落渲染
    final body = NovelPageBody(
      controller: _pageController!,
      pages: pages,
      settings: s,
      palette: p,
      cover: s.pageMode != ReaderPageMode.horizontal,
      highlights: [
        for (final a in ReaderExtras.loadAnnotations(_extrasBookKey))
          if (a.chapter == _reader.chapterIndex) a.quote,
      ],
      onSelectionAction: _onSelectionAction,
      onSelectionChanged: (v) => _hasSelection = v,
      onPageChanged: (page) {
        if (!_pageAnimating) _pageTarget = page; // 手滑落位同步
        _hasSelection = false;
        _reader.reportScrollRatio((page + 0.5) / _pageCount);
        _setProgressText('${page + 1}/$_pageCount');
      },
    );
    return Column(
      children: [
        // 固定章题（用户实锤补齐）：与滚动模式同款视觉，翻页时钉在顶部
        _ChapterHeader(
          title: content.title,
          settings: s,
          palette: p,
          topInset: mTop,
          singleLine: true,
        ),
        Expanded(child: body),
      ],
    );
  }

  /// 预排版下一章（§6.2：预取命中即顺带排版，到章尾翻页即显）
  void _warmNextChapter(NovelReaderSettings s, double w, double h) {
    final reader = _reader;
    if (reader.isOffline) return;
    final text = reader.peekPrefetchContent(reader.chapterIndex + 1);
    if (text == null || text.isEmpty) return;
    PageCompositor.compose(
      content: text,
      style: PageLayoutStyle(
        fontSize: s.fontSize,
        bold: s.bold,
        fontFamily: s.fontFamily,
        letterSpacing: s.letterSpacing,
        lineHeight: s.lineHeight,
        paraSpacing: s.paraSpacing,
      ),
      viewport: Size(w, h),
    );
  }

  void _setProgressText(String v) {
    if (_progressText.value != v) _progressText.value = v;
  }

  // ===== 续滑翻章（滚动纵向 / 翻页横向越界，§6.4）=====

  void _onPointerMove(PointerMoveEvent event) {
    if (_paging(_reader.novelSettings.value)) {
      _onPagePointerMove(event);
      return;
    }
    if (!_scroll.hasClients) return;
    final m = _scroll.position;
    if (m.pixels < m.maxScrollExtent - 1) {
      _overscroll = 0;
      return;
    }
    // 已在底部：继续上滑（dy < 0）累计
    if (event.delta.dy < 0) {
      _overscroll += -event.delta.dy;
      if (_overscroll > 8) setState(() {});
    } else {
      _overscroll = 0;
    }
    // 触发翻章：超过阈值 + 冷却外 + 有下一章
    _maybeFlipChapter(atEnd: true);
  }

  void _onPagePointerMove(PointerMoveEvent event) {
    final c = _pageController;
    if (c == null || !c.hasClients) return;
    final m = c.position;
    final atEnd = m.pixels >= m.maxScrollExtent - 1;
    final atStart = m.pixels <= 1;
    if (atEnd && event.delta.dx < 0) {
      _overscroll += -event.delta.dx;
    } else if (atStart && event.delta.dx > 0) {
      _overscroll += event.delta.dx;
    } else {
      if (_overscroll > 8 && mounted) setState(() => _overscroll = 0);
      _overscroll = 0;
      return;
    }
    if (_overscroll > 8 && mounted) setState(() {});
    _maybeFlipChapter(atEnd: atEnd);
  }

  void _maybeFlipChapter({required bool atEnd}) {
    if (_overscroll < _flipThreshold ||
        DateTime.now().isBefore(_flipCooldownUntil)) {
      return;
    }
    final reader = _reader;
    if (atEnd) {
      if (reader.chapterIndex >= reader.chapterTotal - 1) return;
      _resetOverscrollForFlip();
      reader.nextChapter();
    } else {
      if (reader.chapterIndex <= 0) return;
      _resetOverscrollForFlip();
      reader.prevChapter();
    }
    if (mounted) setState(() {});
  }

  void _resetOverscrollForFlip() {
    _overscroll = 0;
    _flipCooldownUntil = DateTime.now().add(_flipCooldown);
  }

  // ===== 滚动通知（滚动模式）=====

  void _onScroll(ScrollMetrics metrics) {
    if (metrics.maxScrollExtent > 0) {
      final ratio = (metrics.pixels / metrics.maxScrollExtent).clamp(0.0, 1.0);
      _reader.reportScrollRatio(ratio);
      _setProgressText('${(ratio * 100).round()}%');
    }
    // 滚动中自动隐藏 chrome（焦点随收起归位正文）
    if (_chromeVisible && mounted) _setChrome(false);
    _overscroll = 0;
    // 翻章后新章顶部续滚（自动滚动连读链路的 pending 清除点）
    _autoFlipPending = false;
  }

  // ===== 自动滚动（§7.4）=====

  void _syncAutoScroll() {
    final s = _reader.novelSettings.value;
    final should = s.autoScroll &&
        _reader.novel.value != null &&
        _reader.error.value.isEmpty;
    final paging = _paging(s);
    // 速度/模式变化必须重建 timer：旧版 timer 已存在就不再建，
    // 改速度不生效、切模式后回调还按旧模式翻（跳章/不翻）
    final signature = '$paging|${s.autoScrollSpeed.round()}';
    if (should && (_autoTimer == null || _autoSignature != signature)) {
      _autoTimer?.cancel();
      _autoSignature = signature;
      _stuckTicks = 0;
      _autoFlipPending = false;
      _autoTimer = Timer.periodic(
        paging
            ? Duration(
                milliseconds:
                    ((14 - s.autoScrollSpeed / 10).clamp(3.0, 14.0) * 1000)
                        .round())
            : const Duration(milliseconds: 16),
        (_) => paging ? _pageBy(1) : _autoTick(),
      );
    } else if (!should && _autoTimer != null) {
      _autoTimer?.cancel();
      _autoTimer = null;
      _autoSignature = '';
    }
  }

  void _autoTick() {
    final s = _reader.novelSettings.value;
    if (!s.autoScroll || !_scroll.hasClients) {
      _autoTimer?.cancel();
      _autoTimer = null;
      return;
    }
    final m = _scroll.position;
    // speed 1–100 → 40–400 px/s 指数插值（低速段细腻）：十倍程
    // pow(10, t)∈[1,10]，t = (speed-1)/99——勿写成 log(10)*t（log 是
    // 自然对数，会把上限抬到 ~8000px/s，评审实锤）
    final v = 40.0 * pow(10.0, (s.autoScrollSpeed - 1) / 99.0);
    final before = m.pixels;
    _scroll.jumpTo((m.pixels + v * 0.016).clamp(0.0, m.maxScrollExtent));
    if ((m.pixels - before).abs() < 0.01) {
      // 已被 maxScrollExtent clamp 住：底部停滞 ~0.5s 自动翻章连读
      _stuckTicks++;
      if (_stuckTicks > 31 && !_autoFlipPending) {
        if (_reader.chapterIndex >= _reader.chapterTotal - 1) {
          _reader.updateNovelSettings(s.copyWith(autoScroll: false));
          SmartDialog.showToast('已是最后一章');
        } else {
          _autoFlipPending = true;
          unawaited(_reader.nextChapter());
        }
      }
    } else {
      _stuckTicks = 0;
    }
  }

  /// 触摸即停（一次性语义：关开关本身，§7.4）
  void _stopAutoScrollByTouch() {
    final s = _reader.novelSettings.value;
    if (s.autoScroll) {
      _reader.updateNovelSettings(s.copyWith(autoScroll: false));
    }
  }

  // ===== 阅读 extras（Pro 0.0.23）：搜索/书签/笔记/选字 =====

  String get _extrasBookKey {
    if (_reader.isOffline) return _reader.offlineKey.value;
    final detail = Get.find<DetailController>();
    return NovelDownloadService.shelfKey(
        detail.site.key, detail.vod.vodId);
  }

  void _jumpToChapterRatio(int chapter, double ratio) {
    _pendingRatio = ratio;
    _reader.novelScrollRatio = ratio;
    unawaited(() async {
      await _reader.openChapter(chapter);
      if (!mounted) return;
      // 跳转失败（未下载/抓取失败/被更新的翻章取代）不落位：
      // 旧版无条件把比例套到当前章，跳错章还跳错位置
      if (_reader.chapterIndex != chapter ||
          _reader.error.value.isNotEmpty) {
        _pendingRatio = null;
        return;
      }
      // openChapter 会把比例清零，落位后再恢复并定位
      // （翻页模式靠 novelScrollRatio 算 initialPage）
      _pendingRatio = ratio;
      _reader.novelScrollRatio = ratio;
      _applyRatioNow(ratio);
    }());
  }

  void _showBookSearch() {
    if (!_reader.isOffline) {
      SmartDialog.showToast('全书搜索在本地/已下载书可用');
      return;
    }
    unawaited(showBookSearchSheet(
      context,
      bookKey: _extrasBookKey,
      chapterTotal: _reader.chapterTotal,
      onJump: _jumpToChapterRatio,
    ));
  }

  Future<void> _addBookmark() async {
    final titles = _reader.chapterTitles;
    final chapter = _reader.chapterIndex;
    final added = await NovelDownloadService.addBookmark(
      _extrasBookKey,
      {
        'chapter': chapter,
        'ratio': _reader.novelScrollRatio,
        'label': chapter < titles.length ? titles[chapter] : '第 ${chapter + 1} 章',
        'time': DateTime.now().millisecondsSinceEpoch,
      },
    );
    SmartDialog.showToast(added ? '书签已添加' : '这里已有书签');
  }

  void _showNotes() {
    unawaited(showAnnotationsSheet(
      context,
      bookKey: _extrasBookKey,
      bookTitle: _reader.offlineItem?.vodName ?? '本书',
      chapterTitles: _reader.chapterTitles,
      onJump: (chapter, quote) =>
          unawaited(_jumpToQuote(chapter, quote)),
    ));
  }

  void _showBookmarks() {
    unawaited(showBookmarksSheet(
      context,
      bookKey: _extrasBookKey,
      onJump: _jumpToChapterRatio,
    ));
  }

  /// 笔记跳转定位到划线处（旧版只跳章首）：在目标章正文里
  /// 找 quote 算比例，找不到才回章首。定位文本必须先过
  /// 净化/繁转简变换——quote 是变换后显示文本里选的，拿
  /// 原文（繁体）找简体 quote 永远找不到（定位失效）。
  /// 跳转失败不落位，免得在错章套比例。
  Future<void> _jumpToQuote(int chapter, String quote) async {
    double ratioOf(String? text) {
      if (text == null || text.isEmpty || quote.trim().isEmpty) {
        return 0;
      }
      final shown = ReaderExtras.transform(text,
          simplified: _reader.novelSettings.value.toSimplified);
      final at = shown.indexOf(quote.trim());
      return at < 0 ? 0 : (at / shown.length).clamp(0.0, 1.0);
    }

    if (chapter != _reader.chapterIndex) {
      await _reader.openChapter(chapter);
      if (!mounted) return;
      if (_reader.chapterIndex != chapter ||
          _reader.error.value.isNotEmpty) {
        return;
      }
    }
    // 离线缺章现抓后 novel 才是目标章正文；旧版先读本地
    // 文件（缺章为 null）算出 0 就跳章首
    final ratio = ratioOf(_reader.novel.value?.content);
    _pendingRatio = ratio;
    _reader.novelScrollRatio = ratio;
    _applyRatioNow(ratio);
  }

  void _applyRatioNow(double ratio) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_paging(_reader.novelSettings.value)) {
        final c = _pageController;
        if (c != null && c.hasClients && _pageCount > 0) {
          final page =
              (ratio * _pageCount).floor().clamp(0, _pageCount - 1);
          _pageTarget = page;
          _pageAnimSeq++;
          _pageAnimating = false;
          c.jumpToPage(page);
        }
      } else if (_scroll.hasClients) {
        final max = _scroll.position.maxScrollExtent;
        if (max > 0) _scroll.jumpTo(max * ratio);
      }
    });
  }

  Future<void> _onSelectionAction(String action, String text) async {
    final quote = text.trim();
    if (quote.isEmpty) return;
    switch (action) {
      case 'highlight':
        await ReaderExtras.addAnnotation(_extrasBookKey,
            chapter: _reader.chapterIndex, quote: quote);
        SmartDialog.showToast('已划线');
        if (mounted) setState(() {});
      case 'note':
        final note = await showNoteInputDialog(context);
        if (note == null) return;
        await ReaderExtras.addAnnotation(_extrasBookKey,
            chapter: _reader.chapterIndex, quote: quote, note: note);
        SmartDialog.showToast('笔记已保存');
        if (mounted) setState(() {});
      case 'lookup':
        final ok = await ReaderExtras.lookupWord(quote);
        if (!ok) SmartDialog.showToast('没找到词典应用，已复制选中的字');
      case 'copy':
        await Clipboard.setData(ClipboardData(text: quote));
        SmartDialog.showToast('已复制');
    }
  }

  NovelChapterContent? _transformCache;
  String _transformKey = '';

  NovelChapterContent _transformed(
      NovelChapterContent content, NovelReaderSettings settings) {
    final key = '${content.hashCode}|${settings.toSimplified}'
        '|${settings.firstLineIndent}|${ReaderExtras.rulesRevision}';
    if (_transformKey == key && _transformCache != null) {
      return _transformCache!;
    }
    var text = ReaderExtras.transform(content.content,
        simplified: settings.toSimplified);
    if (settings.firstLineIndent) {
      text = text.split('\n').map((line) {
        final t = line.trimLeft();
        // 图片占位行不加缩进（整行标记须保持可识别）
        if (LegadoContentImage.isImageLine(t)) return t;
        return t.isEmpty || t.startsWith('　') ? line : '　　$t';
      }).join('\n');
    }
    final out = NovelChapterContent(title: content.title, content: text);
    _transformKey = key;
    _transformCache = out;
    return out;
  }

  // ===== 下载（docs/reader/READER-DESIGN.md §八 P2 选章对话框）=====

  Future<void> _download() async {
    final reader = _reader;
    if (reader.isOffline) return;
    final detail = Get.find<DetailController>();
    final line = detail.lines[detail.lineIndex.value];
    final key = NovelDownloadService.shelfKey(
      detail.site.key,
      detail.vod.vodId,
    );
    final statuses =
        NovelDownloadService.to.items[key]?.chapterStatus ?? const <int>[];
    final indices = await showChapterPicker(
      context,
      names: reader.chapterTitles,
      statuses: statuses,
    );
    if (indices == null) return; // 用户放弃
    await NovelDownloadService.to.startDownload(
      tuple: SiteTuple(
        key: detail.site.key,
        api: detail.site.api,
        ext: detail.site.ext,
        sourceType: detail.site.sourceType,
      ),
      vodId: detail.vod.vodId,
      vodName: detail.vod.vodName,
      vodPic: detail.vod.vodPic,
      author: detail.vod.director,
      lineIndex: detail.lineIndex.value,
      lineName: line.name,
      episodes: line.episodes,
      indices: indices,
    );
    SmartDialog.showToast(
      indices.length == reader.chapterTotal
          ? '整本已加入下载队列，可在书架查看进度'
          : '已选 ${indices.length} 章加入下载队列',
    );
  }

  @override
  Widget build(BuildContext context) {
    final readerTree = Focus(
      focusNode: _readerFocus,
      autofocus: true,
      onKeyEvent: _onKey,
      child: Obx(() {
        final reader = _reader;
        final rawContent = reader.novel.value;
        final content = rawContent == null
            ? null
            : _transformed(rawContent, reader.novelSettings.value);
        final loading = reader.loading.value;
        final error = reader.error.value;
        final settings = reader.novelSettings.value;
        // 调色板解析：「默认」主题运行时合成（强调色=壳子渲染主题色，
        // 底/字色随日夜场；启用背景图时底透明透出壳子背景层）
        final palette = settings.theme == ReaderThemeMode.adaptive
            ? adaptiveReaderPalette(
                isDark:
                    Theme.of(context).colorScheme.brightness == Brightness.dark,
                accent: Theme.of(context).colorScheme.primary,
                bgEnabled: AppBackground.enabled,
              )
            : kReaderPalettes[settings.theme]!;
        // 全屏沉浸：正文版心从状态栏下沿起步（内嵌态父级 SafeArea 已消费，为 0）
        final media = MediaQuery.paddingOf(context);
        final topInset = widget.immersive ? media.top : 0.0;
        final bottomInset = media.bottom;
        final paging = _paging(settings);

        return Scaffold(
          backgroundColor: palette.background,
          body: Stack(
            children: [
              if (loading || error.isNotEmpty || content == null)
                Center(
                  child: loading
                      ? const CircularProgressIndicator()
                      : Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              error.isEmpty ? '本章暂无内容' : error,
                              style: TextStyle(
                                color: palette.subText,
                                fontSize: 14,
                              ),
                            ),
                            const SizedBox(height: 12),
                            TextButton(
                              onPressed: () =>
                                  reader.openChapter(reader.chapterIndex),
                              child: Text(
                                '重试',
                                style: TextStyle(color: palette.accent),
                              ),
                            ),
                          ],
                        ),
                )
              else
                Positioned.fill(
                  child: Listener(
                    onPointerDown: _onTapPointerDown,
                    onPointerUp: _onTapPointerUp,
                    onPointerCancel: (e) {
                      if (e.pointer == _tapPointer) _tapPointer = null;
                      if (e.pointer == _buttonPointer) {
                        _buttonPointer = null;
                      }
                    },
                    onPointerMove: _onPointerMove,
                    child: NotificationListener<ScrollNotification>(
                        onNotification: (n) {
                          if (n is ScrollUpdateNotification ||
                              n is ScrollEndNotification) {
                            if (paging) {
                              // PageView 无需滚动侧处理（进度走
                              // onPageChanged；越界走 onPointerMove）
                            } else {
                              _onScroll(n.metrics);
                            }
                          }
                          return false;
                        },
                        child: paging
                            ? _buildPaged(
                                context,
                                content,
                                settings,
                                palette,
                                topInset,
                                bottomInset,
                              )
                            : _ChapterBody(
                                key: ValueKey(content),
                                scroll: _scroll,
                                content: content,
                                settings: settings,
                                palette: palette,
                                topInset: topInset,
                                footerInset:
                                    settings.vMarginBottom +
                                    settings.footerHeight() +
                                    bottomInset,
                                pendingRatio: _pendingRatio,
                                onRatioRestored: () => _pendingRatio = null,
                                reader: reader,
                                highlights: [
                                  for (final a in ReaderExtras
                                      .loadAnnotations(_extrasBookKey))
                                    if (a.chapter == reader.chapterIndex)
                                      a.quote,
                                ],
                                onSelectionAction: _onSelectionAction,
                                onSelectionChanged: (v) =>
                                    _hasSelection = v,
                                onButtonPointer: (id) =>
                                    _buttonPointer = id,
                              ),
                    ),
                  ),
                ),
              // 页脚信息行（§7.1）：正文之上、遮罩之下（遮罩压正文与页脚）
              if (content != null && settings.footerHeight() > 0)
                Positioned(
                  left: settings.pageMargin,
                  right: settings.pageMargin,
                  bottom: settings.vMarginBottom + bottomInset + 2,
                  child: IgnorePointer(
                    // 横屏页脚与正文版心同宽居中
                    child: Center(
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: (settings.dualPage &&
                                  MediaQuery.sizeOf(context).width >
                                      MediaQuery.sizeOf(context).height)
                              ? 1100
                              : 640,
                        ),
                        child: ReaderFooter(
                      key: ValueKey(
                        'footer-${settings.showClock}'
                        '-${settings.showBattery}-${settings.showProgress}'
                        '-${settings.fontSize.round()}',
                      ),
                      settings: settings,
                      palette: palette,
                          progress: _progressText,
                        ),
                      ),
                    ),
                  ),
                ),
              // 阅读亮度遮罩（§7.2 遮罩法）：层序 正文<遮罩<chrome——
              // 放 chrome 之上会把面板一起压暗（风险节铁律）
              if (settings.dimLevel > 0)
                Positioned.fill(
                  child: IgnorePointer(
                    child: ColoredBox(
                      color: Colors.black.withValues(alpha: settings.dimLevel),
                    ),
                  ),
                ),
              // 续滑翻章提示
              if (_overscroll > 8 &&
                  reader.chapterIndex < reader.chapterTotal - 1)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 64,
                  child: IgnorePointer(
                    child: Center(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 7,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black54,
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Text(
                          '继续${paging ? '左滑' : '上滑'}翻到下一章',
                          style: TextStyle(
                            color: Colors.white.withValues(alpha: 0.9),
                            fontSize: 12,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              // chrome：顶栏（Focus 拦 BACK/方向——焦点在 chrome 内时返回
              // 只收栏、方向读序移动按钮）。FocusTraversalGroup 限定读序
              // 遍历边界（防几何近邻串出 chrome）
              Focus(
                focusNode: _chromeTopNode,
                skipTraversal: true,
                onKeyEvent: _onChromeKey,
                child: FocusTraversalGroup(
                  child: AnimatedSlide(
                    duration: const Duration(milliseconds: 300),
                    curve: Curves.easeInOut,
                    offset: _chromeVisible ? Offset.zero : const Offset(0, -1),
                    child: ReaderTopBar(
                      title: content?.title ?? '',
                      immersive: widget.immersive,
                      seedNode: _chromeSeed,
                      onBack: Get.back,
                      onChapters: () => ReaderChapterSheet.show(context),
                      onSettings: () => ReaderSettingsSheet.show(context),
                      onFullscreen: widget.immersive
                          ? null
                          : () => Get.toNamed('/reader'),
                      onDownload: reader.isOffline ? null : _download,
                      onSearch: _showBookSearch,
                      onBookmark: () => unawaited(_addBookmark()),
                      onBookmarks: _showBookmarks,
                      onNotes: _showNotes,
                    ),
                  ),
                ),
              ),
              // 听书控制条（chrome 收起时贴底，展开时让出底栏高度）
              AnimatedPositioned(
                duration: const Duration(milliseconds: 300),
                curve: Curves.easeInOut,
                left: 0,
                right: 0,
                bottom: _chromeVisible ? 96 : 0,
                child: const ReaderTtsBar(),
              ),
              // chrome：底栏
              Align(
                alignment: Alignment.bottomCenter,
                child: Focus(
                  focusNode: _chromeBottomNode,
                  skipTraversal: true,
                  onKeyEvent: _onChromeKey,
                  child: FocusTraversalGroup(
                    child: AnimatedSlide(
                      duration: const Duration(milliseconds: 300),
                      curve: Curves.easeInOut,
                      offset: _chromeVisible ? Offset.zero : const Offset(0, 1),
                      child: ReaderBottomBar(
                        controller: reader,
                        onTts: () {
                          final tts = ReaderTtsService.instance;
                          if (tts.active.value) {
                            unawaited(tts.stop());
                          } else {
                            unawaited(tts.start(reader));
                          }
                        },
                        onSettings: () => ReaderSettingsSheet.show(context),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      }),
    );
    // BACK 分层（九期重修，漫画版同款）：chrome 开时 canPop=false 拦住
    // maybePop（didPop=false 回调）只收栏，正文态放行 pop。七期误记
    // 「PopScope 被 GetX 旁路」实为 canPop 当时为 true（onPopInvoked 是
    // 事后通知拦不住 pop）；真拦截机制 = canPop 经 popDisposition 生效
    return PopScope(
      canPop: !_chromeVisible,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _chromeVisible) _setChrome(false);
      },
      child: readerTree,
    );
  }
}

/// 单章正文（滚动模式）：章引用变化（翻章）时滚回顶部并重放 200ms 渐显；
/// 首次进入按 pendingRatio 定位（布局后二次校正一次）。
/// Sliver 懒构建：段落列表只构建可视区（长章两千段首帧不掉帧）。
class _ChapterBody extends StatefulWidget {
  const _ChapterBody({
    super.key,
    required this.scroll,
    required this.content,
    required this.settings,
    required this.palette,
    required this.topInset,
    required this.footerInset,
    required this.pendingRatio,
    required this.onRatioRestored,
    required this.reader,
    this.highlights = const [],
    this.onSelectionAction,
    this.onSelectionChanged,
    this.onButtonPointer,
  });

  final ScrollController scroll;
  final NovelChapterContent content;
  final NovelReaderSettings settings;
  final ReaderPalette palette;

  /// 顶部系统栏 inset（沉浸态）
  final double topInset;

  /// 底部预留 = 下边距 + 页脚占位 + 底部手势条 inset（页脚 overlay 不盖正文）
  final double footerInset;

  final double? pendingRatio;
  final VoidCallback onRatioRestored;
  final ReaderController reader;
  final List<String> highlights;
  final void Function(String action, String text)? onSelectionAction;
  final ValueChanged<bool>? onSelectionChanged;
  final ValueChanged<int>? onButtonPointer;

  @override
  State<_ChapterBody> createState() => _ChapterBodyState();
}

class _ChapterBodyState extends State<_ChapterBody> {
  bool _visible = false;
  bool _ratioApplied = false;
  List<String> _paragraphs = const [];

  @override
  void initState() {
    super.initState();
    _splitParagraphs();
    _restoreRatioAfterLayout();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() => _visible = true);
    });
  }

  @override
  void didUpdateWidget(_ChapterBody old) {
    super.didUpdateWidget(old);
    if (old.content != widget.content) {
      // 翻章：回顶部 + 重放渐显（章节切换 200ms 渐显）
      _splitParagraphs();
      _visible = false;
      _ratioApplied = false;
      if (widget.scroll.hasClients) {
        widget.scroll.jumpTo(0);
      }
      _restoreRatioAfterLayout();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => _visible = true);
      });
    }
  }

  void _splitParagraphs() {
    _paragraphs = widget.content.content.isEmpty
        ? const <String>['（本章暂无正文）']
        : widget.content.content.split('\n');
  }

  /// maxScrollExtent 要布局后才知道：首帧校正 + 500ms 兜底校正各一次
  void _restoreRatioAfterLayout() {
    void apply() {
      if (_ratioApplied || !mounted) return;
      final ratio = widget.pendingRatio;
      if (ratio == null || !widget.scroll.hasClients) return;
      final max = widget.scroll.position.maxScrollExtent;
      if (max <= 0) return;
      widget.scroll.jumpTo(max * ratio);
      _ratioApplied = true;
      widget.onRatioRestored();
    }

    WidgetsBinding.instance.addPostFrameCallback((_) => apply());
    Future.delayed(const Duration(milliseconds: 500), apply);
  }

  TextSpan _highlightSpan(String para, TextStyle style) =>
      TextSpan(children: highlightSpans(para, style, widget.highlights));

  Widget _selectionMenu(BuildContext menuContext,
      EditableTextState editableState, String para) {
    final selection = editableState.textEditingValue.selection;
    final selected = selection.isValid && !selection.isCollapsed
        ? para.substring(
            selection.start.clamp(0, para.length),
            selection.end.clamp(0, para.length),
          )
        : '';
    void act(String action) {
      editableState.hideToolbar();
      widget.onSelectionAction?.call(action, selected);
    }

    return AdaptiveTextSelectionToolbar(
      anchors: editableState.contextMenuAnchors,
      children: [
        for (final (label, action) in const [
          ('划线', 'highlight'),
          ('笔记', 'note'),
          ('查词', 'lookup'),
          ('复制', 'copy'),
        ])
          TextButton(
            onPressed: selected.isEmpty ? null : () => act(action),
            child: Text(label),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.settings;
    final p = widget.palette;
    final bodyStyle = TextStyle(
      fontSize: s.fontSize,
      height: s.lineHeight,
      color: p.text,
      fontWeight: s.bold ? FontWeight.w600 : FontWeight.w400,
      fontFamily: s.fontFamily.isEmpty ? null : s.fontFamily,
      letterSpacing: s.letterSpacing,
    );

    // 固定章题 + 独立滚动正文（Column 结构）：章题不随滑动滚动，
    // 正文视口上边界被表头截断，沉浸态下永不穿入状态栏区域。
    return AnimatedOpacity(
      opacity: _visible ? 1 : 0,
      duration: const Duration(milliseconds: 200),
      child: Column(
        children: [
          // 固定章题：朱红左竖线 + 次要色（沉浸态含状态栏 inset，正文从其下沿起步）
          _ChapterHeader(
            title: widget.content.title,
            settings: s,
            palette: p,
            topInset: widget.topInset,
          ),
          Expanded(
            child: CustomScrollView(
              controller: widget.scroll,
              slivers: [
                SliverPadding(
                  // 底部预留页脚占位：正文/翻章按钮永不与页脚 overlay 重叠
                  padding: EdgeInsets.fromLTRB(
                    s.pageMargin,
                    8,
                    s.pageMargin,
                    widget.footerInset + 24,
                  ),
                  sliver: SliverList.builder(
                    itemCount: _paragraphs.length + 1,
                    itemBuilder: (context, i) {
                      // 末项 = 底部常驻翻章按钮（新版心内，§4.3）
                      if (i == _paragraphs.length) {
                        return Padding(
                          padding: const EdgeInsets.only(top: 32),
                          child: Listener(
                            onPointerDown: (e) =>
                                widget.onButtonPointer?.call(e.pointer),
                            child: _FlipButtons(
                              reader: widget.reader,
                              palette: p,
                            ),
                          ),
                        );
                      }
                      final para = _paragraphs[i];
                      // 正文段（版心限宽 640：桌面宽屏留白居中）；
                      // 空行占位 = 一个行高（与翻页排版同语义）
                      return Center(
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                              maxWidth: (s.dualPage &&
                                      MediaQuery.sizeOf(context).width >
                                          MediaQuery.sizeOf(context).height)
                                  ? 1100
                                  : 640,
                            ),
                          child: Container(
                            width: double.infinity,
                            padding: EdgeInsets.only(
                              bottom: s.fontSize * s.paraSpacing,
                            ),
                            child: para.trim().isEmpty
                                ? SizedBox(height: s.fontSize * s.lineHeight)
                                : LegadoContentImage.decodeLine(para) != null
                                    ? ReaderContentImage(
                                        url: LegadoContentImage
                                            .decodeLine(para)!
                                            .$1,
                                        style: LegadoContentImage
                                            .decodeLine(para)!
                                            .$2,
                                      )
                                    : SelectableText.rich(
                                    _highlightSpan(para, bodyStyle),
                                    onSelectionChanged: (selection, _) =>
                                        widget.onSelectionChanged?.call(
                                            !selection.isCollapsed),
                                    contextMenuBuilder:
                                        (menuContext, editableState) =>
                                            _selectionMenu(
                                                menuContext,
                                                editableState,
                                                para),
                                  ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 固定章题（滚动/翻页两模式共享，用户实锤补齐翻页章题）：
/// 朱红左竖线 + 次要色标题，沉浸态含状态栏 inset。
/// [heightOf] 与实际布局共用同一公式（文字显式 1.4 行高），
/// 翻页排版版心据此扣高——正文行永不藏进章题。
class _ChapterHeader extends StatelessWidget {
  const _ChapterHeader({
    required this.title,
    required this.settings,
    required this.palette,
    required this.topInset,
    this.singleLine = false,
  });

  final String title;
  final NovelReaderSettings settings;
  final ReaderPalette palette;
  final double topInset;

  /// 翻页模式单行截断（固定高精确扣版心）；滚动模式自适应最多两行
  final bool singleLine;

  /// 章题区总高（= 文字行高 + 底 padding；与 build 的 padding 严格同式）。
  /// 文字行高与 accent 竖条 14px 取大（Row 高 = max，2026-10-13 修：
  /// 小字号下竖条主导实际高度而旧公式只算文字，翻页排版版心偏大恒溢出）
  static double heightOf(NovelReaderSettings s, {bool singleLine = true}) {
    final textH = (s.fontSize - 2) * 1.4 * (singleLine ? 1 : 2);
    return (textH > 14 ? textH : 14) + 8;
  }

  @override
  Widget build(BuildContext context) {
    final s = settings;
    final p = palette;
    final media = MediaQuery.sizeOf(context);
    final maxW =
        (s.dualPage && media.width > media.height) ? 1100.0 : 640.0;
    return ColoredBox(
      color: p.background,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          s.pageMargin,
          topInset + s.vMarginTop,
          s.pageMargin,
          8,
        ),
        // 横屏章题与正文版心同宽居中，不贴左
        child: Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: maxW),
            child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Container(
              width: 3,
              height: 14,
              color: p.accent,
              margin: const EdgeInsets.only(right: 8),
            ),
            Expanded(
              child: Text(
                title,
                maxLines: singleLine ? 1 : 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: s.fontSize - 2,
                  height: 1.4,
                  color: p.subText,
                ),
              ),
            ),
          ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 底部上一章/下一章双按钮
class _FlipButtons extends StatelessWidget {
  const _FlipButtons({required this.reader, required this.palette});

  final ReaderController reader;
  final ReaderPalette palette;

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final cur = reader.chapterIndex;
      final total = reader.chapterTotal;
      return Row(
        children: [
          Expanded(
            child: OutlinedButton(
              onPressed: cur > 0 ? reader.prevChapter : null,
              style: OutlinedButton.styleFrom(
                foregroundColor: cur > 0 ? palette.accent : palette.subText,
                side: BorderSide(
                  color: cur > 0
                      ? palette.accent
                      : palette.subText.withValues(alpha: 0.4),
                ),
              ),
              child: const Text('上一章'),
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: OutlinedButton(
              onPressed: cur < total - 1 ? reader.nextChapter : null,
              style: OutlinedButton.styleFrom(
                foregroundColor: cur < total - 1
                    ? palette.accent
                    : palette.subText,
                side: BorderSide(
                  color: cur < total - 1
                      ? palette.accent
                      : palette.subText.withValues(alpha: 0.4),
                ),
              ),
              child: Text(cur < total - 1 ? '下一章' : '已是最后一章'),
            ),
          ),
        ],
      );
    });
  }
}
