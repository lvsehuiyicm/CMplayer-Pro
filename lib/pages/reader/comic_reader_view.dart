import 'dart:async' show Completer, Timer, unawaited;
import 'dart:typed_data' show Uint8List;
import 'dart:ui' as ui show instantiateImageCodec;

import 'package:dio/dio.dart' show CancelToken;

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/common/widgets/app_sheet.dart'
    show showAppSheet, sheetScrollBody;
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/pages/reader/reader_controller.dart';
import 'package:ds_player/utils/tv_keys.dart';
import 'package:ds_player/pages/reader/widgets/reader_bottom_bar.dart';
import 'package:ds_player/pages/reader/widgets/reader_chapter_sheet.dart';
import 'package:ds_player/pages/reader/widgets/comic_settings_sheet.dart';
import 'package:ds_player/pages/reader/widgets/reader_top_bar.dart';
import 'package:ds_player/plugin/player_kernel/utils/fullscreen.dart'
    show recoverSystemBarsToShellDefault;
import 'package:ds_player/utils/local_path.dart';
import 'package:ds_player/services/book/reader_tts_service.dart';
import 'package:ds_player/services/media/image_cache.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/reader_theme.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/services.dart'
    show
        Brightness,
        Clipboard,
        ClipboardData,
        Color,
        KeyEvent,
        KeyDownEvent,
        KeyRepeatEvent,
        KeyUpEvent,
        SystemUiOverlayStyle;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';
import 'package:saver_gallery/saver_gallery.dart';

/// 视口中心命中的图片序号（[spans] 为已布局项的全局纵向区间）。
///
/// 当前页必须由真实布局几何决定：快速滚动跳过的项永远不会被 ListView
/// 构建，「按累计估高反推」的页码会随跳过项数线性漂移（117 张滑到末尾仍
/// 显示 32/117 的实锤根因）。无区间命中时取最近项兜底。
int? comicPageAtCenter(
  Iterable<({int index, double top, double bottom})> spans,
  double centerY,
) {
  int? nearest;
  var nearestDist = double.infinity;
  for (final s in spans) {
    if (centerY >= s.top && centerY < s.bottom) return s.index;
    final d = centerY < s.top ? s.top - centerY : centerY - s.bottom;
    if (d < nearestDist) {
      nearestDist = d;
      nearest = s.index;
    }
  }
  return nearest;
}

/// 漫画阅读视图（docs/reader/READER-DESIGN.md §4.4 + §八 P1）：默认上下连续滚动 +
/// 方向可切（左到右/右到左 PageView）+ 双击进 InteractiveViewer 缩放 +
/// 后 N 张预取 + 页码胶囊（滚动停止 2s 淡出）。
///
/// 翻话手势（§八 P1 四向）：vertical 底部续滑进下一话 / 顶部下拉回上一话；
/// PageView 末页/首页经哨兵页继续滑翻话。无确认弹层，翻话 toast 话名。
/// 单击 = 切换 chrome、双击 = 进缩放（与小说单击语义一致）。
class ComicReaderView extends StatefulWidget {
  const ComicReaderView({super.key, this.immersive = false});

  final bool immersive;

  @override
  State<ComicReaderView> createState() => _ComicReaderViewState();
}

class _ComicReaderViewState extends State<ComicReaderView>
    with WidgetsBindingObserver {
  ReaderController get _reader => Get.find<ReaderController>();
  bool _chromeVisible = false;

  /// BACK 收栏后等待消费的 KeyUp 尾巴（小说版同款，九期实锤根修）：
  /// Android 引擎对未被消费的 BACK KeyUp 兜底 popRoute，chrome 层
  /// KeyDown 收栏后焦点归正文，KeyUp 冒泡到 _onKey 必须消费
  bool _chromeBackSwallow = false;

  /// TV 焦点锚点（autofocus 进页即持焦点，遥控器 OK 可呼出工具栏）
  final _comicFocus = FocusNode();

  /// chrome 焦点移交种子（升级稿 §8.2，与小说版同款）：OK 唤出 chrome
  /// 时焦点落顶栏首个可见按钮，方向键自然落入 SDK 默认遍历
  final _chromeSeed = FocusNode(debugLabel: 'comicChromeSeed');

  /// chrome 顶/底栏 Focus 显式节点（五/六期）：_chromeOrderedNodes 以此
  /// 收集 chrome 子树内可焦按钮——底栏不挂显式节点则不在序列里，全屏态
  /// 「上一章/下一章」焦点不可达（六期用户实锤）
  final _chromeTopNode = FocusNode(debugLabel: 'comicChromeTop');
  final _chromeBottomNode = FocusNode(debugLabel: 'comicChromeBottom');

  /// 阅读区控制器（阅读区交给父级驱动遥控键位）：滚动模式的 ScrollController /
  /// 翻页模式的 PageController，由两个 reader 构建时经 onControllerReady 交出
  ///（章切换重建 State 时重新交）
  ScrollController? _vScrollCtrl;
  PageController? _pageCtrl;

  /// 当前可视页（comic.zoom 调试用）
  int _currentPage = 0;
  ComicChapterImages? _currentChapter;

  /// 横向翻页模式的预取令牌（按图片 URL 键控：章切换后同序号的图是不同
  /// 对象，按序号键控会误判「已在预取」而整章不预取）
  final Map<String, CancelToken> _pagePrefetch = {};

  /// 翻话冷却（四向手势共用）
  DateTime _flipCooldownUntil = DateTime.fromMillisecondsSinceEpoch(0);
  static const Duration _flipCooldown = Duration(seconds: 2);

  /// 翻话在途（单飞）：本地话豁免冷却 + 快速滚动时同一次边缘手势会连发
  /// onFlip，重复进入会用同一个旧 chapterIndex 算出同一目标 → 跳话
  bool _flipping = false;

  @override
  void initState() {
    super.initState();
    // 漫画无听书入口/控制条：进漫画停掉小说听书残留，
    // 免得看图时后台还读上一本书且无处关
    unawaited(ReaderTtsService.instance.stop());
    // 重挂（切集 resolving 原位替换）时清掉上一实例的让位信号：新实例
    // chrome 恒收起，残留 true 会让详情页 BACK 白让一次位
    _reader.previewChromeVisible = false;
    // TV 内嵌态焦点抢占（与小说版同款三段重试，四期）：autofocus 不抢占
    // 已有焦点，且单次 postFrame 会被 route scope 压回，覆盖全部挂载时序。
    // 抢占限「焦点真空」（九期实锤：切集 resolving 播放区原位替换致本
    // State 重挂，无条件抢占把焦点从选集格吞回阅读区）——primaryFocus
    // 为 null 或 route scope 空转持焦（FocusScopeNode）才接管
    void tryGrab() {
      if (!mounted || _comicFocus.hasFocus) return;
      final cur = FocusManager.instance.primaryFocus;
      if (cur != null && cur is! FocusScopeNode) return;
      _comicFocus.requestFocus();
    }

    WidgetsBinding.instance.addPostFrameCallback((_) => tryGrab());
    Future.delayed(const Duration(milliseconds: 800), tryGrab);
    Future.delayed(const Duration(milliseconds: 2000), tryGrab);
    UiActions.bindScope('comic', {
      // 显式返回（不依赖 chrome 显隐）：关全屏回详情
      'comic.back': Get.back,
      'comic.zoom': _zoomCurrent,
      'comic.chrome_toggle': () => _setChrome(!_chromeVisible),
      'comic.fullscreen': () =>
          widget.immersive ? Get.back() : Get.toNamed('/reader'),
      'comic.chapters': () => ReaderChapterSheet.show(context),
      'comic.settings': () => ComicSettingsSheet.show(context),
      'comic.prev': () => _flipTo(_reader.chapterIndex - 1, discrete: true),
      'comic.next': () => _flipTo(_reader.chapterIndex + 1, discrete: true),
    });
  }

  @override
  void dispose() {
    UiActions.unbindOwner('comic');
    for (final t in _pagePrefetch.values) {
      t.cancel();
    }
    _pagePrefetch.clear();
    _comicFocus.dispose();
    _chromeSeed.dispose();
    _chromeTopNode.dispose();
    _chromeBottomNode.dispose();
    super.dispose();
  }

  // ===== chrome 显隐 + 焦点移交（升级稿 §8.2，小说版同款）=====

  /// chrome 显隐统一入口：唤出即焦点移交顶栏首按钮；收起时焦点归位正文
  ///（防「焦点挂空」——栏移出屏幕后焦点留在上面 BACK/OK 行为错乱）
  void _setChrome(bool visible) {
    if (!mounted || _chromeVisible == visible) return;
    setState(() => _chromeVisible = visible);
    // 内嵌实例上报 chrome 显隐：详情页 PopScope 回调据此让位（BACK 只
    // 收栏不退详情页，详见 ReaderController.previewChromeVisible）
    if (!widget.immersive) _reader.previewChromeVisible = visible;
    if (visible) {
      _chromeSeed.requestFocus();
    } else if (FocusManager.instance.primaryFocus != _comicFocus) {
      // 判定必须用严格主焦点：hasFocus 是「自己或后代持焦」，而 chrome
      // 子树挂在正文 Focus 内——seed 持焦时 hasFocus 恒 true，归位永远
      // 被短路（九期真机实锤：BACK 收栏后焦点错留 chrome 按钮）
      _comicFocus.requestFocus();
    }
  }

  /// chrome 子树内可焦节点按屏幕读序排列（rect 先行后列，小说版同款
  /// 五期方案：自算序列替代 policy 黑盒——policy 内部异步移焦且会跨
  /// Group 跳出 chrome 串到详情页控件）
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

  /// chrome 内按键处理（八期内嵌焦点流重构）：
  /// - ←→ = 按钮间读序循环移动（顶栏⇄底栏跨栏相连）
  /// - ↓ 顶栏 → 显式跨底栏；↑ 底栏 → 显式回顶栏
  /// - 顶栏按 ↑ / 底栏按 ↓ = **出栏**：放行走 SDK 几何遍历，焦点落到
  ///   详情页上下相邻控件（选集板/元数据列）——内嵌态逃逸通道（用户
  ///   实锤：六期循环后焦点出不了控制栏，详情页线路/选集不可达）
  /// - BACK 收栏焦点回正文
  KeyEventResult _onChromeKey(FocusNode node, KeyEvent event) {
    // BACK 的 Down 收栏、Down/Up 全消费（小说版同款）：只消费 Down 的话
    // Up 会在焦点归位正文后无人接——引擎兜底 popRoute 退出所在路由
    if (TvKeys.isBack(event.logicalKey) && event is! KeyRepeatEvent) {
      if (event is KeyDownEvent) {
        _setChrome(false);
        _chromeBackSwallow = true;
      }
      return KeyEventResult.handled;
    }
    if (event is KeyDownEvent && _chromeVisible) {
      final key = event.logicalKey;
      final cur = FocusManager.instance.primaryFocus;
      if (cur == null) return KeyEventResult.ignored;
      final inTop =
          cur == _chromeTopNode || cur.ancestors.contains(_chromeTopNode);
      // ↑↓：顶/底栏间显式跨栏；边界出栏放行几何遍历
      if (TvKeys.isDown(key) || TvKeys.isUp(key)) {
        final goingBottom = TvKeys.isDown(key);
        final inSourceRow = goingBottom ? inTop : !inTop;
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
            // 落到与当前按钮 x 最接近者（顶底栏按钮数不同时对位自然）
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
            return KeyEventResult.handled;
          }
        }
        // 底栏按 ↓ / 顶栏按 ↑：出栏（详情页下方/上方控件）
        return KeyEventResult.ignored;
      }
      // ←→：按钮间读序循环移动
      final forward = TvKeys.isRight(key);
      final backward = TvKeys.isLeft(key);
      if (forward || backward) {
        final nodes = _chromeOrderedNodes();
        final i = nodes.indexOf(cur);
        if (i < 0) return KeyEventResult.ignored;
        final j = forward
            ? (i + 1) % nodes.length
            : (i - 1 + nodes.length) % nodes.length;
        nodes[j].requestFocus();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  /// TV 遥控键位（升级稿 §8.3 矩阵，小说版同款）：
  /// - 滚动模式（上下连续）：←→ 翻章、↑↓ 滚动一屏、OK 唤出/收起 chrome；
  /// - 翻页模式（左到右/右到左）：←→ 视觉翻页、↑↓ 同翻页、OK chrome；
  ///   RTL 下 ←→ 反转（视觉方向优先，TV 用户不看数据方向）。
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    // BACK 尾巴消费（小说版同款九期根修）：chrome 层收栏（KeyDown）后
    // 焦点已归正文，跟来的 KeyUp 在此消费——不消费会被引擎兜底
    // popRoute 退出所在路由
    if (event is KeyUpEvent && TvKeys.isBack(event.logicalKey)) {
      if (_chromeBackSwallow) {
        _chromeBackSwallow = false;
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    // 焦点在 chrome 按钮上全放行（小说版同款四期根修：_onKey 挂正文
    // Focus，chrome 子树按键冒泡至此——不放行 OK 被抢成 toggle chrome、
    // 方向键被拦成翻章，按钮的遍历/激活永远到不了）
    final focus = FocusManager.instance.primaryFocus;
    if (_chromeVisible && focus != null && focus != _comicFocus) {
      return KeyEventResult.ignored;
    }
    if (TvKeys.isOk(key)) {
      _setChrome(!_chromeVisible);
      return KeyEventResult.handled;
    }
    // chrome 开着但焦点在正文（触摸/UiActions 呼出的形态）：BACK 收栏
    if (TvKeys.isBack(key) && _chromeVisible) {
      _setChrome(false);
      _chromeBackSwallow = true;
      return KeyEventResult.handled;
    }
    // 内嵌态（六期用户实锤焦点困域的完整解）：←→ 几何出阅读区——详情页
    // 元数据列/选集板可与阅读区互相到达，翻章走 chrome 底栏；↑↓ 保持滚动
    if (!widget.immersive && (TvKeys.isLeft(key) || TvKeys.isRight(key))) {
      return KeyEventResult.ignored;
    }
    final settings = _reader.comicSettings.value;
    if (settings.direction == ComicDirection.vertical) {
      if (TvKeys.isLeft(key)) {
        _flipTo(_reader.chapterIndex - 1, discrete: true);
        return KeyEventResult.handled;
      }
      if (TvKeys.isRight(key)) {
        _flipTo(_reader.chapterIndex + 1, discrete: true);
        return KeyEventResult.handled;
      }
      if (TvKeys.isUp(key) || TvKeys.isDown(key)) {
        final c = _vScrollCtrl;
        if (c == null || !c.hasClients) return KeyEventResult.ignored;
        final m = c.position;
        c.animateTo(
          (m.pixels + (TvKeys.isDown(key) ? 1 : -1) * m.viewportDimension * 0.8)
              .clamp(0.0, m.maxScrollExtent),
          duration: const Duration(milliseconds: 240),
          curve: Curves.easeOutCubic,
        );
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    // 翻页模式：←→↑↓ 全部映射翻页（章边界由哨兵页/边界 toast 兜底）
    final rtl = settings.direction == ComicDirection.rtl;
    final forward = TvKeys.isRight(key) || TvKeys.isDown(key);
    final back = TvKeys.isLeft(key) || TvKeys.isUp(key);
    if (!forward && !back) return KeyEventResult.ignored;
    final c = _pageCtrl;
    if (c == null || !c.hasClients) return KeyEventResult.ignored;
    // RTL（reverse PageView）：视觉「下一页」是逻辑上一页
    final anim = (forward != rtl)
        ? c.nextPage(
            duration: const Duration(milliseconds: 260),
            curve: Curves.easeOutCubic,
          )
        : c.previousPage(
            duration: const Duration(milliseconds: 260),
            curve: Curves.easeOutCubic,
          );
    unawaited(anim);
    return KeyEventResult.handled;
  }

  void _zoomCurrent() {
    // 兜底当前章：单图话无滚动 onPage，_currentChapter 从未被赋值
    final chapter = _currentChapter ?? _reader.comic.value;
    if (chapter == null || chapter.images.isEmpty) return;
    _openViewer(
      chapter.images,
      _currentPage.clamp(0, chapter.images.length - 1),
      _reader.comicSettings.value.fit,
    );
  }

  /// 当前话是否本地图片（file:// 头或裸路径）：翻话解析毫秒级无网络成本，
  /// 冷却豁免；网页图片翻话要走网络请求，冷却防连滑轰炸保留
  bool get _localChapter {
    final imgs = _reader.comic.value?.images;
    return imgs != null && imgs.isNotEmpty && isLocalFileRef(imgs.first.url);
  }

  /// 翻话统一入口（话名 toast；边界由 openChapter toast 提示）。
  /// [discrete] = 离散事件（哨兵页 onPageChanged / prev·next 按钮）豁免
  /// 冷却——冷却只为 _VerticalReader 的 pointer 连续流防重入；哨兵页被
  /// 冷却静默拒绝后 _resetTo 弹回末页，表现为「卡在哨兵，往左再往右才
  /// 恢复且循环复发」（单图话源连续快翻实锤）。
  /// 本地图片话（file://）同样豁免：解析瞬时，冷却纯拖累（用户实锤）。
  ///
  /// [_flipping] 单飞守卫：翻话在途时再触发一律丢弃。本地话豁免冷却后，
  /// 同一次边缘手势可能连发 2~3 次 onFlip（reading 态到新章挂载之间的
  /// 窗口），每次都用旧的 chapterIndex±1 算目标 = 跳话（快速滚动误翻实锤）。
  Future<void> _flipTo(int index, {bool discrete = false}) async {
    debugPrint('[DSDEBUG] flipTo idx=$index discrete=$discrete');
    if (_flipping) return;
    if (!discrete && !_localChapter) {
      if (DateTime.now().isBefore(_flipCooldownUntil)) return;
      _flipCooldownUntil = DateTime.now().add(_flipCooldown);
    }
    final reader = _reader;
    final titles = reader.chapterTitles;
    final total = reader.chapterTotal;
    if (index < 0 || index >= total) {
      SmartDialog.showToast(index < 0 ? '已经是第一话了' : '已是最后一话');
      return;
    }
    SmartDialog.showToast(
      index > reader.chapterIndex
          ? '下一话：${titles[index]}'
          : '上一话：${titles[index]}',
    );
    _flipping = true;
    try {
      await reader.openChapter(index);
    } finally {
      _flipping = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    // TV 焦点锚点：进页焦点落漫画视图（autofocus），遥控 OK 呼出/收起工具栏
    //（返回/章节/设置在工具栏内，遥控器方向键可遍历激活）
    final readerTree = Focus(
      focusNode: _comicFocus,
      autofocus: true,
      onKeyEvent: _onKey,
      child: _comicBody(),
    );
    // BACK 分层（九期重修，小说版同款）：chrome 开时 canPop=false 拦住
    // maybePop（didPop=false 回调）只收栏，正文态放行 pop。七期误记
    // 「PopScope 被 GetX 旁路」实为 canPop 当时为 true（onPopInvoked 是
    // 事后通知拦不住 pop）；handlePopRoute 对 observer 正序遍历（SDK
    // binding.dart 实锤），didPopRoute 覆写永远轮不到，已删
    return PopScope(
      canPop: !_chromeVisible,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _chromeVisible) _setChrome(false);
      },
      child: readerTree,
    );
  }

  /// 阅读主体（原 build 体）：Obx 响应章/加载/设置变化
  Widget _comicBody() {
    return Obx(() {
      final reader = _reader;
      final chapter = reader.comic.value;
      final loading = reader.loading.value;
      final error = reader.error.value;
      final settings = reader.comicSettings.value;

      // 预览实例自带壳子样式声明：全屏阅读 pop 后下层不 repaint 无人
      // 重发时，预览任何重绘都会纠正图标明暗（雾兜底第二层）
      return AnnotatedRegion<SystemUiOverlayStyle>(
        value: widget.immersive
            ? const SystemUiOverlayStyle(
                statusBarColor: Color(0x00000000),
                systemNavigationBarColor: Color(0x00000000),
                systemNavigationBarDividerColor: Color(0x00000000),
                statusBarBrightness: Brightness.dark,
                statusBarIconBrightness: Brightness.light,
                systemNavigationBarIconBrightness: Brightness.light,
              )
            : SystemUiOverlayStyle(
                statusBarColor: const Color(0x00000000),
                systemNavigationBarColor: const Color(0x00000000),
                systemNavigationBarDividerColor: const Color(0x00000000),
                statusBarBrightness: AppColors.isDark
                    ? Brightness.dark
                    : Brightness.light,
                statusBarIconBrightness: AppColors.isDark
                    ? Brightness.light
                    : Brightness.dark,
              ),
        child: Scaffold(
          backgroundColor: kComicReaderBackground,
          body: Stack(
            children: [
              if (loading ||
                  error.isNotEmpty ||
                  chapter == null ||
                  // 空图片列表不能进阅读器：页码 clamp(0, -1) 会断言崩
                  chapter.images.isEmpty)
                Center(
                  child: loading
                      ? const CircularProgressIndicator()
                      : Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              error.isEmpty ? '本话暂无图片' : error,
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 14,
                              ),
                            ),
                            const SizedBox(height: 12),
                            TextButton(
                              onPressed: () =>
                                  reader.openChapter(reader.chapterIndex),
                              child: const Text(
                                '重试',
                                style: TextStyle(color: Colors.white),
                              ),
                            ),
                          ],
                        ),
                )
              else if (settings.direction == ComicDirection.vertical)
                _VerticalReader(
                  // 章引用变化即重建 State：高度表/滚动位置随章重置，入话恢复页码
                  key: ValueKey(chapter),
                  chapter: chapter,
                  // 当前话号（续滑翻话目标 = 话号±1；页码≠话号，单图话源
                  // 页码恒 0 曾致续滑永远翻到第 2 话原地踏步）
                  chapterIndex: reader.chapterIndex,
                  settings: settings,
                  immersive: widget.immersive,
                  initialPage: reader.comicPage,
                  // 遥控 ↑↓ 滚动一屏（§8.3 键位矩阵）：控制器交父级驱动
                  onControllerReady: (c) => _vScrollCtrl = c,
                  onFlip: _flipTo,
                  onPage: (p) {
                    _currentChapter = chapter;
                    _currentPage = p;
                    _reader.reportComicPage(p);
                    if (widget.immersive) _reader.comicPageSync.value = p;
                  },
                  externalPageSync: widget.immersive
                      ? null
                      : _reader.comicPageSync,
                  externalPageTick: widget.immersive
                      ? null
                      : _reader.fullscreenCloseTick,
                  onTapImage: _openViewer,
                  onLongPressImage: (img) => _showImageMenu(context, img),
                  onTapBlank: () => _setChrome(!_chromeVisible),
                )
              else
                _PageReader(
                  key: ValueKey(chapter),
                  chapter: chapter,
                  chapterIndex: reader.chapterIndex,
                  rtl: settings.direction == ComicDirection.rtl,
                  fit: settings.fit,
                  immersive: widget.immersive,
                  initialPage: reader.comicPage,
                  // 遥控 ←→↑↓ 翻页（§8.3 键位矩阵）：控制器交父级驱动
                  onControllerReady: (c) => _pageCtrl = c,
                  // 哨兵页 onPageChanged 是离散事件，豁免冷却（见 _flipTo 注）
                  onFlip: (i) => _flipTo(i, discrete: true),
                  onPage: (i) {
                    _currentChapter = chapter;
                    _currentPage = i;
                    reader.reportComicPage(i);
                    _prefetchAfter(chapter, i, settings.preloadCount);
                  },
                  onTapImage: _openViewer,
                  onLongPressImage: (img) => _showImageMenu(context, img),
                  onTapBlank: () => _setChrome(!_chromeVisible),
                ),
              // chrome：顶栏（Focus 拦 BACK/方向——焦点在 chrome 内时返回
              // 只收栏、方向读序移动按钮，小说版同款 §8.2 分层）。
              // FocusTraversalGroup 限定读序遍历边界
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
                      title: '第 ${reader.chapterIndex + 1} 话',
                      immersive: widget.immersive,
                      seedNode: _chromeSeed,
                      onBack: Get.back,
                      onChapters: () => ReaderChapterSheet.show(context),
                      onSettings: () => ComicSettingsSheet.show(context),
                      onFullscreen: widget.immersive
                          ? null
                          : () => Get.toNamed('/reader'),
                    ),
                  ),
                ),
              ),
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
                      child: ReaderBottomBar(controller: reader),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    });
  }

  void _openViewer(List<ComicImage> images, int index, ComicFit fit) {
    Navigator.of(context, rootNavigator: true).push(
      PageRouteBuilder(
        opaque: false,
        pageBuilder: (_, _, _) => _ImageViewer(
          images: images,
          initialIndex: index,
          fit: fit,
          onLongPressImage: (img) =>
              _showImageMenu(context, img, includeZoom: false),
        ),
        transitionsBuilder: (_, anim, _, child) =>
            FadeTransition(opacity: anim, child: child),
      ),
    );
  }

  /// 长按图片操作面板：复制链接/保存到相册/查看信息/放大查看。
  /// context 由调用方给——放大查看是 rootNavigator 独立路由，须用 viewer
  /// 自己的 context 弹层才能盖在其上
  void _showImageMenu(
    BuildContext context,
    ComicImage img, {
    bool includeZoom = true,
  }) {
    showAppSheet<bool>(
      context,
      title: '图片操作',
      heightFactor: 0.34,
      child: Builder(
        builder: (sheetContext) => sheetScrollBody(
          sheetContext,
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.link_rounded),
                title: const Text('复制图片链接'),
                onTap: () {
                  Navigator.pop(sheetContext);
                  Clipboard.setData(ClipboardData(text: img.url));
                  SmartDialog.showToast('图片链接已复制');
                },
              ),
              ListTile(
                leading: const Icon(Icons.save_alt_rounded),
                title: const Text('保存到相册'),
                onTap: () {
                  Navigator.pop(sheetContext);
                  unawaited(_saveImageToGallery(img));
                },
              ),
              ListTile(
                leading: const Icon(Icons.info_outline_rounded),
                title: const Text('查看图片信息'),
                onTap: () {
                  Navigator.pop(sheetContext);
                  unawaited(_showImageInfo(img));
                },
              ),
              if (includeZoom)
                ListTile(
                  leading: const Icon(Icons.zoom_in_rounded),
                  title: const Text('放大查看'),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    _openViewer([img], 0, _reader.comicSettings.value.fit);
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _saveImageToGallery(ComicImage img) async {
    // saver_gallery 仅移动端；桌面无相册设施
    if (!PlatformUtils.isMobile) {
      SmartDialog.showToast('保存到相册仅支持移动端');
      return;
    }
    SmartDialog.showLoading(msg: '正在保存图片');
    try {
      final bytes = await T4ImageCache.fetch(img.url, img.headers);
      if (bytes == null) throw '图片未加载';
      final res = await SaverGallery.saveImage(
        bytes,
        fileName:
            'dsplayer_img_${DateTime.now().millisecondsSinceEpoch}.${_extOf(img.url)}',
        albumPath: 'DsPlayer',
        skipIfExists: false,
      );
      SmartDialog.showToast(res.isSuccess ? '已保存到相册' : '保存失败');
    } catch (e) {
      SmartDialog.showToast('保存失败：$e');
    } finally {
      SmartDialog.dismiss(status: SmartStatus.loading);
    }
  }

  /// 图片信息：分辨率 + 体积（解码头部拿真实宽高，占位态也等得到）
  Future<void> _showImageInfo(ComicImage img) async {
    SmartDialog.showLoading(msg: '读取图片信息');
    try {
      final bytes = await T4ImageCache.fetch(img.url, img.headers);
      if (bytes == null) throw '图片未加载';
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      final size = bytes.length >= 1024 * 1024
          ? '${(bytes.length / 1024 / 1024).toStringAsFixed(1)} MB'
          : '${(bytes.length / 1024).toStringAsFixed(0)} KB';
      final info = '${frame.image.width}×${frame.image.height} · $size';
      frame.image.dispose();
      codec.dispose();
      SmartDialog.dismiss(status: SmartStatus.loading);
      SmartDialog.showToast(info);
    } catch (e) {
      SmartDialog.dismiss(status: SmartStatus.loading);
      SmartDialog.showToast('读取失败：$e');
    }
  }

  static String _extOf(String url) {
    final clean = url.split('?').first;
    final dot = clean.lastIndexOf('.');
    if (dot < 0 || dot < clean.lastIndexOf('/')) return 'jpg';
    final e = clean.substring(dot + 1).toLowerCase();
    return e.length <= 5 ? e : 'jpg';
  }

  /// 预取后 N 张（横向翻页模式）：窗口跟随当前页，退窗即取消
  ///（连滑翻页时旧窗口的下载不该继续占槽位）
  void _prefetchAfter(ComicChapterImages chapter, int page, int count) {
    final want = <String>{
      for (var i = page + 1; i <= page + count && i < chapter.images.length; i++)
        chapter.images[i].url,
    };
    for (final url in _pagePrefetch.keys.toList()) {
      if (want.contains(url)) continue;
      _pagePrefetch.remove(url)?.cancel();
    }
    for (var i = page + 1; i <= page + count && i < chapter.images.length; i++) {
      final img = chapter.images[i];
      if (_pagePrefetch.containsKey(img.url)) continue;
      final token = CancelToken();
      _pagePrefetch[img.url] = token;
      unawaited(
        T4ImageCache.fetch(
          img.url,
          img.headers,
          priority: false,
          cancel: token,
        ).whenComplete(() {
          if (identical(_pagePrefetch[img.url], token)) {
            _pagePrefetch.remove(img.url);
          }
        }),
      );
    }
  }
}

/// 页码胶囊（滚动/翻页后显示，停止 2s 淡出）。
/// 父层经 GlobalKey 直调 [reveal]——滚动每帧 setState 会整棵重建列表，
/// 胶囊自己重排即可（父级只在文本变化时 setState）。
/// 纵向阅读器另传 [listenable]：页码由 ValueNotifier 驱动，滚动帧连
/// 胶囊外层的父 build 都免掉（长话快速滑动时 setState 会重建全部在树项）。
class _PageCapsule extends StatefulWidget {
  const _PageCapsule({super.key, this.text, this.listenable});

  final String? text;
  final ValueListenable<String>? listenable;

  @override
  State<_PageCapsule> createState() => _PageCapsuleState();
}

class _PageCapsuleState extends State<_PageCapsule> {
  bool _visible = false;
  Timer? _hideTimer;

  /// 重新显示并重置 2s 淡出计时
  void reveal() => _reveal();

  @override
  void initState() {
    super.initState();
    widget.listenable?.addListener(_onTextChanged);
    _reveal();
  }

  @override
  void didUpdateWidget(_PageCapsule old) {
    super.didUpdateWidget(old);
    if (old.listenable != widget.listenable) {
      old.listenable?.removeListener(_onTextChanged);
      widget.listenable?.addListener(_onTextChanged);
    }
    if (old.text != widget.text) {
      _reveal();
    }
  }

  /// 页码变化即重置淡出计时（滚动中胶囊常显，停 2s 才淡出）
  void _onTextChanged() => _reveal();

  void _reveal() {
    _hideTimer?.cancel();
    if (!_visible && mounted) setState(() => _visible = true);
    _hideTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _visible = false);
    });
  }

  @override
  void dispose() {
    widget.listenable?.removeListener(_onTextChanged);
    _hideTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final listenable = widget.listenable;
    return IgnorePointer(
      child: AnimatedOpacity(
        opacity: _visible ? 1 : 0,
        duration: const Duration(milliseconds: 300),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            color: Colors.black54,
            borderRadius: BorderRadius.circular(14),
          ),
          child: listenable == null
              ? Text(
                  widget.text ?? '',
                  style: const TextStyle(color: Colors.white, fontSize: 12),
                )
              : ValueListenableBuilder<String>(
                  valueListenable: listenable,
                  builder: (context, text, _) => Text(
                    text,
                    style: const TextStyle(color: Colors.white, fontSize: 12),
                  ),
                ),
        ),
      ),
    );
  }
}

/// 上下连续滚动：入话按页码恢复位置（估高 + 布局后二次校正），
/// 底部续滑进下一话 / 顶部下拉回上一话（§八 P1 四向）。
/// 页码 = 视口中心所在项。
class _VerticalReader extends StatefulWidget {
  const _VerticalReader({
    super.key,
    required this.chapter,
    required this.chapterIndex,
    required this.settings,
    required this.immersive,
    required this.initialPage,
    required this.onFlip,
    required this.onPage,
    required this.onTapImage,
    required this.onLongPressImage,
    required this.onTapBlank,
    this.externalPageSync,
    this.externalPageTick,
    this.onControllerReady,
  });

  final ComicChapterImages chapter;

  /// 当前话号（续滑翻话目标 = 话号 ± 1；勿用章内页码顶替）
  final int chapterIndex;

  /// 非空 = 预览实例：监听 [externalPageTick]（全屏关闭事件），触发时读
  /// [externalPageSync] 页码做**一次性**对齐——勿改逐页实时跟随（两实例
  /// 经共享 controller 互相激荡，视口无限跳动实锤）
  final RxInt? externalPageSync;
  final RxInt? externalPageTick;
  final ComicReaderSettings settings;
  final bool immersive;
  final int initialPage;
  final Future<void> Function(int index) onFlip;
  final void Function(int page) onPage;
  final void Function(List<ComicImage>, int, ComicFit) onTapImage;
  final void Function(ComicImage image) onLongPressImage;
  final VoidCallback onTapBlank;

  /// 构建后交出 ScrollController（TV 遥控 ↑↓ 滚动一屏由父级驱动，§8.3）
  final ValueChanged<ScrollController>? onControllerReady;

  @override
  State<_VerticalReader> createState() => _VerticalReaderState();
}

class _VerticalReaderState extends State<_VerticalReader> {
  static int _vInstSeq = 0;

  /// 取证实例 id（预览/全屏双实例日志混流归因）
  late final int _vInst = _vInstSeq++;
  final ScrollController _scroll = ScrollController();
  Worker? _pageSyncWorker;

  /// 本地图片高宽比预热完成前不渲染列表：渲染开始后 item 高度全部精准
  /// 恒定——否则预热陆续填充 aspect 使 item 高度反复缩放 → maxScrollExtent
  /// 伸缩 → offset 被 clamp，视口无限弹跳（364 张连看用力 fling 实锤）
  bool _aspectReady = false;

  /// 已布局项实际高度（恢复定位的估高数据源；未布局项按宽×1.4 估计）
  final Map<int, double> _heights = {};

  /// 项 → GlobalKey：**页码判定唯一可信来源**。ListView 只构建视口内
  /// （+cacheExtent）的项，快速滚动跳过的项永不构建——按累计估高反推
  /// 页码会随跳过项数线性漂移（117 张滑到底仍显示 32/117 的实锤根因）。
  /// 只用来读取已挂载项的 RenderBox 几何；未挂载项的 key 不保留 Element。
  final Map<int, GlobalKey> _itemKeys = {};

  /// 页码文本独立通知（滚动帧不再 setState 整棵列表，避免快速滑动时
  /// 每页重建全部已构建项）
  late final ValueNotifier<String> _pageText;

  /// 预取令牌（页码 ± 窗口）：翻页时取消窗口外预取，快速滑动不把下载
  /// 队列灌满把新可视项饿死
  final Map<int, CancelToken> _prefetching = {};

  /// 预取防抖计时（fling 收尾后统一开窗，见 _schedulePrefetch）
  Timer? _prefetchDebounce;

  /// 当前页（续滑翻话基准；初值取入话页码，防首滑未过 _computePage 时越界）
  int _lastReported = 0;
  bool _restored = false;

  /// 恢复定位轮询在途（多触发链去重）
  bool _restorePolling = false;

  /// 跳转中（_jumpToPage 迭代校正期间不对外报页码：否则历史会被写成
  /// 途中掠过的中间页）。[Value] 非 0 = 有跳转在跑。
  int _jumpGen = 0;
  int _activeJump = 0;

  /// 布局后补算页码的单次调度标记
  bool _recomputeScheduled = false;

  /// 续滑翻话：边缘累计位移 + 冷却
  double _overscrollDy = 0;
  static const double _flipThreshold = 72;

  /// 边缘提示显隐（只在跨过阈值时 setState，pointer 连续流不逐帧重建列表）
  bool _showOverscrollHint = false;

  /// 章节共享高宽比：本题材每页比例基本一致，首张落地后用它替代 1.4 的
  /// 盲估——未构建项占位与真实高度同量级，ListView 尾部的
  /// maxScrollExtent 估算才不会严重偏小（偏小=假底部=误翻话）。
  double? _chapterAspect;

  final _capsuleKey = GlobalKey<_PageCapsuleState>();

  @override
  void initState() {
    super.initState();
    _lastReported = widget.initialPage.clamp(
      0,
      widget.chapter.images.length - 1,
    );
    _pageText = ValueNotifier(
      '${_lastReported + 1} / ${widget.chapter.images.length}',
    );
    _scroll.addListener(_onScroll);
    // 控制器移交（TV 遥控滚动；dispose 时父级引用随本 State 失效，
    // 章重建后新 State 重新交）
    widget.onControllerReady?.call(_scroll);
    // 入话恢复：估高 → 首帧定位 + 500ms 兜底校正（与小说 ratio 恢复同构）
    WidgetsBinding.instance.addPostFrameCallback((_) => _restorePosition());
    Future.delayed(const Duration(milliseconds: 500), _restorePosition);
    debugPrint(
      '[DSDEBUG] vreader#$_vInst init initialPage=${widget.initialPage} '
      'imgs=${widget.chapter.images.length}',
    );
    // 本地图高宽比预热：完成后才渲染列表（见 _aspectReady 注）。2s 兜底
    // 强制放行防 IO 异常挂死；网络图源预热空转立即 ready 不受影响
    unawaited(
      T4ImageCache.warmUpFileAspects(
        widget.chapter.images.map((e) => e.url),
      ).then((_) {
        if (mounted) {
          setState(() => _aspectReady = true);
          // 门控期间列表未挂载，initState 的两次 restore 调度双双空过——
          // ready 后重调度，否则历史位置恢复失效
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => _restorePosition(),
          );
          Future.delayed(const Duration(milliseconds: 500), _restorePosition);
        }
      }),
    );
    Future.delayed(const Duration(seconds: 2), () {
      if (mounted && !_aspectReady) {
        setState(() => _aspectReady = true);
        WidgetsBinding.instance.addPostFrameCallback((_) => _restorePosition());
        Future.delayed(const Duration(milliseconds: 500), _restorePosition);
      }
    });
    // 预览实例：跟随全屏阅读的页码（worker 必须随 State dispose 取消，
    // controller 常驻单例——残留 worker 打到 disposed State 实锤坑）
    final tick = widget.externalPageTick;
    if (tick != null && widget.externalPageSync != null) {
      _pageSyncWorker = ever<int>(tick, (_) {
        _jumpToExternalPage(widget.externalPageSync!.value);
      });
    }
  }

  @override
  void dispose() {
    debugPrint('[DSDEBUG] vreader#$_vInst dispose');
    _pageSyncWorker?.dispose();
    _prefetchDebounce?.cancel();
    for (final t in _prefetching.values) {
      t.cancel();
    }
    _prefetching.clear();
    _pageText.dispose();
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    super.dispose();
  }

  /// 全屏阅读退出后对齐页码（估高粗跳 + 真实几何迭代校正）
  void _jumpToExternalPage(int page) {
    debugPrint(
      '[DSDEBUG] vreader#$_vInst extJump page=$page '
      'restored=$_restored',
    );
    if (!mounted || !_scroll.hasClients || !_restored) return;
    if (page < 0 || page >= widget.chapter.images.length) return;
    if (page == _lastReported) return;
    unawaited(_jumpToPage(page));
  }

  /// 未布局项的估高：优先用测量值，其次预解码高宽比，最后按宽×1.4。
  /// fit=height 时每张图恒为一屏（见 _ComicImageItem.build），估高必须
  /// 跟着屏高走，按图高宽比会差出数页。
  double _estimateHeight(int index, double viewportWidth) {
    final measured = _heights[index];
    if (measured != null) return measured;
    if (widget.settings.fit == ComicFit.height) {
      return MediaQuery.sizeOf(context).height;
    }
    final aspect = T4ImageCache.aspectOf(widget.chapter.images[index].url);
    return viewportWidth * (aspect ?? _chapterAspect ?? 1.4);
  }

  double _offsetOfPage(int page, double viewportWidth) {
    var acc = 0.0;
    for (var i = 0; i < page && i < widget.chapter.images.length; i++) {
      acc += _estimateHeight(i, viewportWidth);
    }
    return acc;
  }

  /// 等下一帧布局完成（scheduleFrame 兜底：在 postFrame 阶段调用
  /// `endOfFrame` 时不会自动排帧，可能永远不返回）
  Future<void> _nextFrame() {
    final done = Completer<void>();
    WidgetsBinding.instance.addPostFrameCallback((_) => done.complete());
    WidgetsBinding.instance.scheduleFrame();
    return done.future;
  }

  /// 滚到目标页：估高粗定位 → 按落地后的真实几何逐轮修正。
  /// 网络图首次进入时高宽比全未知，单次估高跳转可差出数页（历史页码
  /// 恢复不准）；每轮落地项高度写入 _heights，误差快速收敛。
  Future<void> _jumpToPage(int page) async {
    if (!mounted || !_scroll.hasClients) return;
    final target = page.clamp(0, widget.chapter.images.length - 1);
    // ListView 顶部有沉浸留白 padding：绝对定位要计入，否则目标页顶
    // 差出一小截（相对页码差不受影响）
    final topInset = widget.immersive
        ? MediaQuery.paddingOf(context).top + 12
        : 0.0;
    var offset =
        topInset + _offsetOfPage(target, MediaQuery.sizeOf(context).width);
    final gen = ++_jumpGen;
    _activeJump = gen;
    try {
      for (var round = 0; round < 10; round++) {
        // 用户中途接管滚动（pointer down 使 gen 前进）：放弃本轮跳转
        if (gen != _jumpGen) return;
        if (!mounted || !_scroll.hasClients) return;
        final pos = _scroll.position;
        if (pos.maxScrollExtent <= 0) {
          // 列表尚未完成布局（滚动范围还不可知）：等一帧再看
          await _nextFrame();
          continue;
        }
        final next = offset.clamp(0.0, pos.maxScrollExtent);
        if ((pos.pixels - next).abs() > 0.5) {
          _scroll.jumpTo(next);
          await _nextFrame();
          if (!mounted || !_scroll.hasClients) return;
        }
        final cur = _pageFromLayout();
        if (cur == null || cur == target) break;
        // 短图（多分格图/竖长条）一屏能盖住好几张，中心未必落在目标项上；
        // 目标项已完整出现在视口内就算到位，避免来回微调
        if (_isItemOnScreen(target)) break;
        final width = MediaQuery.sizeOf(context).width;
        final delta = _offsetOfPage(target, width) - _offsetOfPage(cur, width);
        if (delta.abs() < 1) break;
        offset = _scroll.position.pixels + delta;
      }
    } finally {
      if (_activeJump == gen) _activeJump = 0;
    }
    _computePage();
  }

  /// 目标项是否已进视口（用真实几何，不信估高）
  bool _isItemOnScreen(int index) {
    if (!_scroll.hasClients) return false;
    final item = _renderBoxOf(_itemKeys[index]);
    final vp = _renderBoxOfContext(_scroll.position.context.storageContext);
    if (item == null || vp == null) return false;
    final top = item.localToGlobal(Offset.zero).dy;
    final vpTop = vp.localToGlobal(Offset.zero).dy;
    return top < vpTop + vp.size.height && top + item.size.height > vpTop;
  }

  void _restorePosition({int tries = 0}) {
    if (_restored || !mounted) return;
    final page = widget.initialPage.clamp(0, widget.chapter.images.length - 1);
    final notReady = !_scroll.hasClients ||
        (page > 0 && _scroll.position.maxScrollExtent <= 0);
    if (notReady) {
      // 列表还没挂载/完成布局（aspect 门控期、首帧前）：短轮询，
      // 20 轮仍不就绪就放弃本轮（aspectReady 后还有一次重调度）。
      // _restorePolling 防多条触发链（postFrame/500ms/aspectReady）各起一条轮询
      if (tries < 20 && !_restorePolling) {
        _restorePolling = true;
        Future.delayed(const Duration(milliseconds: 100), () {
          _restorePolling = false;
          _restorePosition(tries: tries + 1);
        });
        return;
      }
      debugPrint('[DSDEBUG] vreader#$_vInst restore giveup tries=$tries');
      return;
    }
    _restored = true;
    if (page > 0) {
      unawaited(_jumpToPage(page));
      // 直接按目标页开预取窗口（_jumpToPage 结束时的 _computePage 可能在
      // 页码未变时提前返回，带走预取触发）
      _prefetchAround(page);
    } else {
      _computePage();
      _prefetchAround(_lastReported);
    }
  }

  void _onScroll() {
    _computePage();
    // 滚动通知先于本帧布局：立即判定读到的是上一帧几何，补一帧再校准
    // （fling 收尾恰好跨页时，否则页码停在旧值）
    _recomputeAfterLayout();
    // 滚动帧只重置胶囊计时，不 setState 整棵列表
    _capsuleKey.currentState?.reveal();
  }

  /// 补一帧按落地布局校准页码（单次调度，防滚动帧风暴下重复排队）
  void _recomputeAfterLayout() {
    if (_recomputeScheduled) return;
    _recomputeScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _recomputeScheduled = false;
      if (mounted) _computePage();
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  /// 当前页 = 视口中心命中的**已构建项**（真实布局几何，唯一可信来源）。
  /// 估算高度只服务跳转定位（_offsetOfPage），不参与页码判定。
  int? _pageFromLayout() {
    if (!mounted || !_scroll.hasClients) return null;
    double centerY;
    final vp = _renderBoxOfContext(
      _scroll.position.context.storageContext,
    );
    if (vp != null) {
      centerY = vp.localToGlobal(Offset.zero).dy + vp.size.height / 2;
    } else {
      centerY = MediaQuery.sizeOf(context).height / 2;
    }
    final spans = <({int index, double top, double bottom})>[];
    for (final e in _itemKeys.entries) {
      final ro = _renderBoxOf(e.value);
      if (ro == null) continue;
      final top = ro.localToGlobal(Offset.zero).dy;
      spans.add((index: e.key, top: top, bottom: top + ro.size.height));
    }
    return comicPageAtCenter(spans, centerY);
  }

  /// 读已挂载控件的 RenderBox；未挂载/正在卸载（deactivated）一律 null。
  /// findRenderObject 对非 active Element 会直接抛（debug 断言），滚动帧
  /// 恰逢 sliver 卸载旧项时不能让它打断整个滚动。
  static RenderBox? _renderBoxOf(GlobalKey? key) =>
      _renderBoxOfContext(key?.currentContext);

  static RenderBox? _renderBoxOfContext(BuildContext? ctx) {
    if (ctx == null) return null;
    try {
      final ro = ctx.findRenderObject();
      if (ro is! RenderBox || !ro.hasSize || !ro.attached) return null;
      return ro;
    } catch (_) {
      return null;
    }
  }

  void _computePage() {
    if (!mounted || !_scroll.hasClients) return;
    if (_activeJump != 0) return; // 跳转途中不报页码（见 _activeJump 注）
    final page = _pageFromLayout();
    if (page == null || page == _lastReported) return;
    _lastReported = page;
    widget.onPage(page);
    _pageText.value =
        '${page + 1} / ${widget.chapter.images.length}';
    _schedulePrefetch();
    // 长话连读后 key 表里全是已卸载项：只清理远离当前位置的，近处保留
    // （回滚时同一 key 复用，不重建 Element）
    if (_itemKeys.length > 160) {
      _itemKeys.removeWhere(
        (i, k) => (i - page).abs() > 80 && k.currentContext == null,
      );
    }
  }

  /// 预取防抖：fling 期间页码每帧都变，逐页起停预取等于把下载队列当
  /// 跑步机（新任务刚排队就被下一页取消，真正可视的图排在后面转圈）。
  /// 滚动停下 180ms 后再按当时页码开窗。
  void _schedulePrefetch() {
    _prefetchDebounce?.cancel();
    _prefetchDebounce = Timer(const Duration(milliseconds: 180), () {
      if (mounted) _prefetchAround(_lastReported);
    });
  }

  /// 预取后 N 张（翻页窗口驱动，不再按「每个构建项」触发——快速滚动
  /// 时那等于每个经过项都追加 N 个下载，队列瞬间灌满把可视项饿死）。
  /// 走 bytes 通道与可视项共享同 URL 在途任务（image_cache 引用计数：
  /// 退窗口取消只减自己的引用，不误杀可视项那份下载）。
  void _prefetchAround(int page) {
    final total = widget.chapter.images.length;
    final want = <int>{
      for (var k = 1; k <= widget.settings.preloadCount; k++)
        if (page + k < total) page + k,
    };
    for (final i in _prefetching.keys.toList()) {
      if (want.contains(i)) continue;
      _prefetching.remove(i)?.cancel();
    }
    for (final i in want) {
      if (_prefetching.containsKey(i)) continue;
      final img = widget.chapter.images[i];
      final token = CancelToken();
      _prefetching[i] = token;
      unawaited(
        T4ImageCache.fetch(
          img.url,
          img.headers,
          priority: false,
          cancel: token,
        ).whenComplete(() {
          if (identical(_prefetching[i], token)) _prefetching.remove(i);
        }),
      );
    }
  }

  /// 边缘续滑翻话（novel 同构）：到底继续上滑 → 下一话；到顶继续下拉 → 上一话。
  ///
  /// 防误翻：底部翻话要求**末图已真实构建**——ListView 的
  /// maxScrollExtent 在尾部未构建时只是均值估算，估小了就出现「假底」
  /// （快速滚动时尤其常见），此时翻话等于直接穿页跳过剩下几十张。
  /// 手势起手位置只用于清累计值：一次连续手势从中途滑到边缘后继续，
  /// 照常可翻（不改成「必须松手重滑」，否则像手势失灵）。
  void _onPointerMove(PointerMoveEvent event) {
    if (!_scroll.hasClients) return;
    final m = _scroll.position;
    final dy = event.delta.dy;
    if (m.pixels >= m.maxScrollExtent - 1 && dy < 0) {
      if (!_lastItemBuilt) {
        _setOverscroll(0);
        return;
      }
      _setOverscroll(_overscrollDy - dy);
      if (_overscrollDy >= _flipThreshold) {
        _setOverscroll(0);
        widget.onFlip(widget.chapterIndex + 1);
      }
    } else if (m.pixels <= 1 && dy > 0) {
      _setOverscroll(_overscrollDy + dy);
      if (_overscrollDy >= _flipThreshold) {
        _setOverscroll(0);
        widget.onFlip(widget.chapterIndex - 1);
      }
    } else {
      _setOverscroll(0);
    }
  }

  /// 累计边缘位移 + 提示显隐（仅跨阈值时 setState）
  void _setOverscroll(double v) {
    _overscrollDy = v;
    final show = v > 8;
    if (show != _showOverscrollHint && mounted) {
      setState(() => _showOverscrollHint = show);
    }
  }

  /// 末项是否已真实布局（= 已滚到真底，而非估算出来的假底）。
  /// 用 RenderBox 是否可取判定（currentContext 在卸载竞态下仍可能非空）
  bool get _lastItemBuilt =>
      _renderBoxOf(_itemKeys[widget.chapter.images.length - 1]) != null;
  @override
  Widget build(BuildContext context) {
    final fit = widget.settings.fit;
    // 沉浸态图片与状态栏留 12px 呼吸（不顶格，避免画面文字与状态栏
    // 时间/电量挤在一起——微信读书式「色带+留白」和谐化）
    final topInset = widget.immersive
        ? MediaQuery.paddingOf(context).top + 12
        : 0.0;
    if (!_aspectReady) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }
    return Stack(
      children: [
        NotificationListener<ScrollUpdateNotification>(
          onNotification: (_) => false,
          child: Listener(
            onPointerDown: (e) {
              _setOverscroll(0);
              // 用户接管：正在跑的恢复性跳转立即让位
              _jumpGen++;
              _activeJump = 0;
            },
            onPointerMove: _onPointerMove,
            // 单图话（一选集一图）：仍走 ListView（内容恰好一屏、图居中）——
            // 纯 Center 会摘掉滚动容器，_scroll 无 client 续滑翻话手势整个
            // 失效（实锤）；ListView 下 pixels/max 恒 0 双边缘条件天然成立，
            // 上滑进下一话/下拉回上一话照常
            child: widget.chapter.images.length == 1
                ? LayoutBuilder(
                    builder: (context, cons) => ListView(
                      controller: _scroll,
                      padding: EdgeInsets.only(top: topInset),
                      children: [
                        SizedBox(
                          height: (cons.biggest.height - topInset).clamp(
                            0.0,
                            double.infinity,
                          ),
                          child: Center(
                            child: _ComicImageItem(
                              // 单图话同样登记 key：续滑翻话的
                              // 「末图已构建」守卫依赖它（否则永远翻不出去）
                              key: _itemKeys.putIfAbsent(0, GlobalKey.new),
                              image: widget.chapter.images.first,
                              fit: fit,
                              viewportWidth: MediaQuery.sizeOf(context).width,
                              onDoubleTap: () => widget.onTapImage(
                                widget.chapter.images,
                                0,
                                fit,
                              ),
                              onLongPress: () => widget.onLongPressImage(
                                widget.chapter.images.first,
                              ),
                              onTap: widget.onTapBlank,
                            ),
                          ),
                        ),
                      ],
                    ),
                  )
                : ListView.builder(
                    controller: _scroll,
                    padding: EdgeInsets.only(top: topInset),
                    // 视口上下各多预建一屏：fling 时图片在入视口前就已构建
                    // （否则快速滑动会先看到空白占位再被替换，观感即「卡住」）；
                    // 离屏项销毁时会取消下载，不浪费槽位
                    scrollCacheExtent: const ScrollCacheExtent.viewport(1),
                    itemCount: widget.chapter.images.length,
                    itemBuilder: (context, i) {
                      final img = widget.chapter.images[i];
                      return _ComicImageItem(
                        // 稳定 key：_pageFromLayout 靠它读真实布局几何
                        key: _itemKeys.putIfAbsent(i, GlobalKey.new),
                        image: img,
                        fit: fit,
                        viewportWidth: MediaQuery.sizeOf(context).width,
                        fallbackAspect: _chapterAspect,
                        onHeight: (h) {
                          final old = _heights[i];
                          if (old != null && (old - h).abs() < 0.5) return;
                          _heights[i] = h;
                          // 首张真实高度 → 学出本话典型高宽比（后续未构建项
                          // 占位用它，maxScrollExtent 估算才不偏小）
                          if (fit == ComicFit.width &&
                              _chapterAspect == null &&
                              h > 0) {
                            _chapterAspect = (h / MediaQuery.sizeOf(context).width)
                                .clamp(0.2, 10.0);
                            // 已构建但未加载的项按新比例重排（一次性；
                            // 本回调运行在 postFrame，setState 合法）
                            if (mounted) setState(() {});
                          }
                          // 图片加载/占位切换会改变项高：视口未滚动也可能
                          // 换页（页码按真实几何判定），补一次
                          _computePage();
                        },
                        onDoubleTap: () =>
                            widget.onTapImage(widget.chapter.images, i, fit),
                        onLongPress: () => widget.onLongPressImage(img),
                        onTap: widget.onTapBlank,
                      );
                    },
                  ),
          ),
        ),
        // 状态栏渐变 scrim（2026-09-12 静默阅读和谐化，B 站漫画同款）：
        // 系统状态栏图标浮其上清晰可读，漫画画面与状态栏柔和过渡不拥挤
        if (widget.immersive)
          Positioned(
            left: 0,
            right: 0,
            top: 0,
            child: IgnorePointer(
              child: Container(
                height: topInset + 28,
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Colors.black38, Colors.transparent],
                  ),
                ),
              ),
            ),
          ),
        // 边缘续滑提示
        if (_showOverscrollHint)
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
                    _scroll.hasClients &&
                            _scroll.position.pixels >=
                                _scroll.position.maxScrollExtent - 1
                        ? '继续上滑翻到下一话'
                        : '继续下拉回到上一话',
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.9),
                      fontSize: 12,
                    ),
                  ),
                ),
              ),
            ),
          ),
        // 页码胶囊（停止 2s 淡出）
        Positioned(
          right: 12,
          bottom: 12,
          child: _PageCapsule(
            key: _capsuleKey,
            listenable: _pageText,
          ),
        ),
      ],
    );
  }
}

/// 横向翻页（PageView）：RTL 即 reverse: true；首/末哨兵页承载四向翻话
/// （滑进哨兵即翻话），页码 onPageChanged 精确，页码胶囊停止 2s 淡出
class _PageReader extends StatefulWidget {
  const _PageReader({
    super.key,
    required this.chapter,
    required this.chapterIndex,
    required this.rtl,
    required this.fit,
    required this.immersive,
    required this.initialPage,
    required this.onFlip,
    required this.onPage,
    required this.onTapImage,
    required this.onLongPressImage,
    required this.onTapBlank,
    this.onControllerReady,
  });

  final ComicChapterImages chapter;

  /// 当前话号（哨兵页翻话目标 = 话号 ± 1；勿用图片数顶替）
  final int chapterIndex;
  final bool rtl;
  final ComicFit fit;
  final bool immersive;
  final int initialPage;
  final Future<void> Function(int index) onFlip;
  final void Function(int page) onPage;
  final void Function(List<ComicImage>, int, ComicFit) onTapImage;
  final void Function(ComicImage image) onLongPressImage;
  final VoidCallback onTapBlank;

  /// 构建后交出 PageController（TV 遥控 ←→↑↓ 翻页由父级驱动，§8.3）
  final ValueChanged<PageController>? onControllerReady;

  @override
  State<_PageReader> createState() => _PageReaderState();
}

class _PageReaderState extends State<_PageReader> {
  late final PageController _controller = PageController(
    // +1：第 0 页是「上一话」哨兵，正文从 1 起
    initialPage:
        widget.initialPage.clamp(0, widget.chapter.images.length - 1) + 1,
  );
  late int _current = widget.initialPage.clamp(
    0,
    widget.chapter.images.length - 1,
  );
  final _capsuleKey = GlobalKey<_PageCapsuleState>();

  @override
  void initState() {
    super.initState();
    // 控制器移交（TV 遥控翻页；章重建后新 State 重新交）
    widget.onControllerReady?.call(_controller);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _onChanged(int idx) {
    final n = widget.chapter.images.length;
    if (idx == 0) {
      widget.onFlip(widget.chapterIndex - 1); // 边界由 onFlip 内 toast 并拒绝
      _resetTo(1);
      return;
    }
    if (idx == n + 1) {
      widget.onFlip(widget.chapterIndex + 1);
      _resetTo(n);
      return;
    }
    _current = idx - 1;
    widget.onPage(_current);
    _capsuleKey.currentState?.reveal();
    if (mounted) setState(() {}); // 页码文本变化
  }

  /// 翻话失败/边界时弹回哨兵邻页（openChapter 边界只 toast 不切章）
  void _resetTo(int imageIndex) {
    if (!mounted || !_controller.hasClients) return;
    _controller.jumpToPage(imageIndex + 1);
  }

  @override
  Widget build(BuildContext context) {
    // 沉浸态图片与状态栏留 12px 呼吸（不顶格，避免画面文字与状态栏
    // 时间/电量挤在一起——微信读书式「色带+留白」和谐化）
    final topInset = widget.immersive
        ? MediaQuery.paddingOf(context).top + 12
        : 0.0;
    return Stack(
      children: [
        Padding(
          padding: EdgeInsets.only(top: topInset),
          child: PageView.builder(
            reverse: widget.rtl,
            controller: _controller,
            itemCount: widget.chapter.images.length + 2,
            onPageChanged: _onChanged,
            itemBuilder: (context, i) {
              if (i == 0 || i == widget.chapter.images.length + 1) {
                return GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: widget.onTapBlank,
                  child: Center(
                    child: Text(
                      i == 0 ? '继续滑动：返回上一话' : '继续滑动：进入下一话',
                      style: const TextStyle(
                        color: Colors.white38,
                        fontSize: 14,
                      ),
                    ),
                  ),
                );
              }
              final img = widget.chapter.images[i - 1];
              return _ComicImageItem(
                image: img,
                fit: widget.fit,
                fillViewport: true,
                viewportWidth: MediaQuery.sizeOf(context).width,
                onDoubleTap: () =>
                    widget.onTapImage(widget.chapter.images, i - 1, widget.fit),
                onLongPress: () => widget.onLongPressImage(img),
                onTap: widget.onTapBlank,
              );
            },
          ),
        ),
        // 状态栏渐变 scrim（静默阅读和谐化，B 站漫画同款）：状态栏图标
        // 浮其上清晰可读，画面与状态栏柔和过渡
        if (widget.immersive)
          Positioned(
            left: 0,
            right: 0,
            top: 0,
            child: IgnorePointer(
              child: Container(
                height: topInset + 28,
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Colors.black38, Colors.transparent],
                  ),
                ),
              ),
            ),
          ),
        Positioned(
          right: 12,
          bottom: 12,
          child: _PageCapsule(
            key: _capsuleKey,
            text: '${_current + 1} / ${widget.chapter.images.length}',
          ),
        ),
      ],
    );
  }
}

/// 单图：T4ImageCache 加载 + 渐显 + 失败重试 + 高度上报 + 预取触发。
/// fit=width 时按预解码高宽比预留占位高度，消灭加载完成后的高度跳变。
class _ComicImageItem extends StatefulWidget {
  const _ComicImageItem({
    super.key,
    required this.image,
    required this.fit,
    required this.viewportWidth,
    required this.onDoubleTap,
    required this.onTap,
    this.onHeight,
    this.onLongPress,
    this.fillViewport = false,
    this.fallbackAspect,
  });

  final ComicImage image;
  final ComicFit fit;
  final double viewportWidth;
  final VoidCallback onDoubleTap;
  final VoidCallback onTap;

  /// 本话典型高宽比（首张真实图学得）：单图自身 aspect 未知时的占领依据
  final double? fallbackAspect;

  /// 长按 → 图片操作面板（复制链接/保存相册/信息/放大）
  final VoidCallback? onLongPress;
  final void Function(double height)? onHeight;
  final bool fillViewport;

  @override
  State<_ComicImageItem> createState() => _ComicImageItemState();
}

class _ComicImageItemState extends State<_ComicImageItem> {
  Uint8List? _bytes;
  bool _failed = false;
  CancelToken? _cancel;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(_ComicImageItem oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 换章后同 index 复用 State：地址/头变了清旧图重拉，
    // 不再第一张还显示上一章的图（审计项）
    if (oldWidget.image.url != widget.image.url ||
        oldWidget.image.headers.toString() !=
            widget.image.headers.toString()) {
      _bytes = null;
      _failed = false;
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    // 离屏项取消在途下载（快速滑动时沿途几十项全部构建又销毁，
    // 不取消就让它们占满下载槽位，真正要看的那张永远排在队尾转圈）
    _cancel?.cancel();
    super.dispose();
  }

  /// [force] 用户手动点重试：先清掉该 URL 的负面记忆（403/404 毒化或
  /// 上一次空结果），否则重试按钮永远命中缓存直接再判失败（实锤）。
  Future<void> _load({bool force = false}) async {
    final token = CancelToken();
    _cancel?.cancel();
    _cancel = token;
    if (force) T4ImageCache.invalidate(widget.image.url);
    if (_failed) setState(() => _failed = false);
    debugPrint('[DSDEBUG] comic img load: ${widget.image.url}');
    // 瞬时失败自动回试（断流/超时/图床限流）：快速滚动下一次性失败就
    // 永久「加载失败」或占位转圈，只能手点重试——回试 2 次足够覆盖抖动
    for (var attempt = 0; attempt < 3; attempt++) {
      final bytes = await T4ImageCache.fetch(
        widget.image.url,
        widget.image.headers,
        // 可视项插队：预取/其它离屏任务一律普通档（image_cache 队列按
        // priority 先出队，且等待超 2s 的普通任务会自动升级防饿死）
        priority: true,
        cancel: token,
      );
      if (!mounted || token.isCancelled) return;
      if (bytes != null) {
        setState(() => _bytes = bytes);
        return;
      }
      if (attempt < 2) {
        await Future<void>.delayed(
          Duration(milliseconds: 300 * (attempt + 1)),
        );
        if (!mounted || token.isCancelled) return;
      }
    }
    if (mounted) setState(() => _failed = true);
  }

  /// 加载中的占位高度：宽适配按高宽比预留（无记录回退 160）；
  /// 高适配恒一屏（fit=height 的成品就是屏高，占位用它才不跳）
  double? get _placeholderHeight {
    if (widget.fillViewport) return null;
    if (widget.fit == ComicFit.height) {
      return MediaQuery.sizeOf(context).height;
    }
    if (widget.fit != ComicFit.width) return null;
    final aspect =
        T4ImageCache.aspectOf(widget.image.url) ?? widget.fallbackAspect;
    if (aspect == null) return null;
    return widget.viewportWidth * aspect;
  }

  /// 解码目标尺寸按显示尺寸下采样：漫画页常见 1080×3000，全尺寸解码
  /// 每张约 13MB；快速滑动时十几张并行解码 → 内存暴涨 + 解码队列堵塞，
  /// 表现就是「后面的图怎么也加载不出来」。ResizeImage 默认不放大，
  /// 小图不受影响。
  Image _memoryImage(Uint8List bytes) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final w = (widget.viewportWidth * dpr).round();
    final h = (MediaQuery.sizeOf(context).height * dpr).round();
    return switch (widget.fit) {
      ComicFit.width => Image.memory(
          bytes,
          fit: BoxFit.fitWidth,
          cacheWidth: w,
          gaplessPlayback: true,
        ),
      ComicFit.height => Image.memory(
          bytes,
          fit: BoxFit.fitHeight,
          cacheHeight: h,
          gaplessPlayback: true,
        ),
      ComicFit.original => Image.memory(bytes, gaplessPlayback: true),
    };
  }

  @override
  Widget build(BuildContext context) {
    if (widget.fillViewport) {
      // 翻页模式（fillViewport）：占位/失败态也撑满整页（原实现固定 160
      // 高度会把占位块顶到页面偏上），fit 语义与纵向模式一致
      final Widget content;
      if (_bytes != null) {
        content = _memoryImage(_bytes!);
      } else if (_failed) {
        content = TextButton.icon(
          onPressed: () => unawaited(_load(force: true)),
          icon: const Icon(Icons.refresh, color: Colors.white70),
          label: const Text(
            '加载失败，点击重试',
            style: TextStyle(color: Colors.white70),
          ),
        );
      } else {
        content = const Icon(
          Icons.image_outlined,
          size: 28,
          color: Colors.white12,
        );
      }
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        onDoubleTap: widget.onDoubleTap,
        onLongPress: widget.onLongPress,
        child: SizedBox.expand(child: Center(child: content)),
      );
    }
    Widget child;
    if (_failed) {
      child = SizedBox(
        // 按已知高宽比占位（最低 160 保证重试按钮可点）：失败项若骤缩，
        // 整列表高度突变会把用户正在看的位置弹走
        height: (_placeholderHeight ?? 160).clamp(160, double.infinity),
        child: Center(
          child: TextButton.icon(
            onPressed: () => unawaited(_load(force: true)),
            icon: const Icon(Icons.refresh, color: Colors.white70),
            label: const Text(
              '加载失败，点击重试',
              style: TextStyle(color: Colors.white70),
            ),
          ),
        ),
      );
    } else if (_bytes == null) {
      final ph = _placeholderHeight;
      child = SizedBox(
        height: ph ?? widget.viewportWidth * (widget.fallbackAspect ?? 1.4),
        // 静态占位（不用 CircularProgressIndicator）：快速滑动时几十项
        // 同时在树，几十个无限动画一起 tick 会拖慢整帧，观感就是「卡住」。
        // 已加载项的相邻图基本能被预取命中，静态块一闪而过几乎不可见。
        child: const Center(
          child: Icon(
            Icons.image_outlined,
            size: 28,
            color: Colors.white12,
          ),
        ),
      );
    } else {
      // 宽适配按纵横比自然高度、高适配撑满视口、原始 1:1
      // 宽适配按纵横比自然高度、高适配撑满视口、原始 1:1
      final image = _memoryImage(_bytes!);
      final fixedHeight = widget.fit == ComicFit.height
          ? MediaQuery.sizeOf(context).height
          : null;
      child = GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        onDoubleTap: widget.onDoubleTap,
        onLongPress: widget.onLongPress,
        child: fixedHeight != null
            ? SizedBox(
                height: fixedHeight,
                width: double.infinity,
                child: image,
              )
            : image,
      );
      // 布局后上报实际高度（页码估算）
      if (widget.onHeight != null) {
        child = _HeightReporter(
          onHeight: widget.onHeight!,
          child: child,
        );
      }
      return child;
    }
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: widget.onTap,
      onDoubleTap: widget.onDoubleTap,
      onLongPress: widget.onLongPress,
      child: child,
    );
  }
}

/// 布局高度上报（页码估算数据源）
class _HeightReporter extends StatelessWidget {
  const _HeightReporter({required this.onHeight, required this.child});

  final void Function(double height) onHeight;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          // 回调执行时 element 可能已被回收（快速滚动 rebuild 风暴），
          // DEFUNCT 上 findRenderObject 直接抛 FLUTTER-FATAL
          if (!context.mounted) return;
          final box = context.findRenderObject() as RenderBox?;
          if (box?.hasSize ?? false) onHeight(box!.size.height);
        });
        return child;
      },
    );
  }
}

/// InteractiveViewer 全屏查看（黑底、双击 2x↔1x、捏合/平移、单击退出）。
/// 双击缩放围绕双击点精确定位：子坐标 p 保持原屏位 ⇔ 平移 t = (1-s)·p
/// （与子项在视口内的偏移无关，纯子坐标系推导）。
class _ImageViewer extends StatefulWidget {
  const _ImageViewer({
    required this.images,
    required this.initialIndex,
    required this.fit,
    this.onLongPressImage,
  });

  final List<ComicImage> images;
  final int initialIndex;
  final ComicFit fit;

  /// 长按 → 图片操作面板（viewer 是 rootNavigator 独立路由，菜单由内部
  /// 用自己的 context 弹才能盖在本路由上）
  final void Function(ComicImage image)? onLongPressImage;

  @override
  State<_ImageViewer> createState() => _ImageViewerState();
}

class _ImageViewerState extends State<_ImageViewer> {
  int _index = 0;
  final TransformationController _transform = TransformationController();

  @override
  void initState() {
    super.initState();
    _index = widget.initialIndex.clamp(0, widget.images.length - 1);
  }

  @override
  void dispose() {
    _transform.dispose();
    // 盖层退出强制恢复壳子标准系统栏：本路由 opaque:false 盖住详情页，
    // 下层不 paint、AnnotatedRegion 不重发，系统栏残留蒙雾（实锤，退
    // 详情页重进才恢复）
    unawaited(recoverSystemBarsToShellDefault());
    super.dispose();
  }

  void _doubleTap(TapDownDetails details) {
    final zoomed = _transform.value.getMaxScaleOnAxis() > 1.2;
    if (zoomed) {
      _transform.value = Matrix4.identity();
      return;
    }
    const s = 2.0;
    final p = details.localPosition;
    _transform.value = Matrix4.identity()
      ..translateByDouble((1 - s) * p.dx, (1 - s) * p.dy, 0, 1)
      ..scaleByDouble(s, s, 1, 1);
  }

  // ===== TV 遥控键位（与封面查看器同范式，三期）=====

  /// ←→ 翻图（边界静默，页码胶囊自更新）
  void _step(int d) {
    final next = (_index + d).clamp(0, widget.images.length - 1);
    if (next != _index) setState(() => _index = next);
  }

  /// ↑↓ 切 1x ↔ 2x（围绕视口中心；触摸双击缩放保留不冲突）
  void _toggleZoom() {
    final zoomed = _transform.value.getMaxScaleOnAxis() > 1.2;
    if (zoomed) {
      _transform.value = Matrix4.identity();
      return;
    }
    const s = 2.0;
    final mq = MediaQuery.sizeOf(context);
    // 平移 t = (1-s)·中心点（与 _doubleTap 同推导）
    _transform.value = Matrix4.identity()
      ..translateByDouble((1 - s) * mq.width / 2, (1 - s) * mq.height / 2, 0, 1)
      ..scaleByDouble(s, s, 1, 1);
  }

  /// 方向键拦截：←→ 翻图、↑↓ 缩放（全消费，不落入默认遍历——全屏
  /// 查看器无其他焦点目标）
  bool? _onDirection(TraversalDirection d) {
    switch (d) {
      case TraversalDirection.left:
        _step(-1);
      case TraversalDirection.right:
        _step(1);
      case TraversalDirection.up:
      case TraversalDirection.down:
        _toggleZoom();
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final img = widget.images[_index];
    // 黑底查看器自带状态栏声明（浅色图标），否则沿用下层残留样式——
    // 深色图标浮黑底不可见，退出后还留蒙雾
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: const SystemUiOverlayStyle(
        statusBarColor: Color(0x00000000),
        systemNavigationBarColor: Color(0x00000000),
        systemNavigationBarDividerColor: Color(0x00000000),
        statusBarBrightness: Brightness.dark,
        statusBarIconBrightness: Brightness.light,
        systemNavigationBarIconBrightness: Brightness.light,
      ),
      child: Scaffold(
        backgroundColor: Colors.black,
        // TV：OK 关闭 + 菜单键图片菜单 + ←→ 翻图 + ↑↓ 缩放（与封面查看
        // 器同范式，三期）；触摸四手势原样保留
        body: DsFocusable(
          autofocus: true,
          showBadge: false,
          onActivate: () => Navigator.of(context).pop(),
          onMenu: widget.onLongPressImage == null
              ? null
              : () => widget.onLongPressImage!(img),
          onDirection: _onDirection,
          child: Stack(
            children: [
              Positioned.fill(
                child: GestureDetector(
                  onTap: () => Navigator.of(context).pop(),
                  child: InteractiveViewer(
                    transformationController: _transform,
                    maxScale: 4,
                    boundaryMargin: const EdgeInsets.all(32),
                    child: GestureDetector(
                      onDoubleTapDown: _doubleTap,
                      onDoubleTap: () {},
                      onLongPress: widget.onLongPressImage == null
                          ? null
                          : () => widget.onLongPressImage!(img),
                      child: _ViewerImage(image: img),
                    ),
                  ),
                ),
              ),
              Positioned(
                right: 16,
                bottom: 24,
                child: _PageCapsule(
                  text: '${_index + 1} / ${widget.images.length}',
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ViewerImage extends StatefulWidget {
  const _ViewerImage({required this.image});

  final ComicImage image;

  @override
  State<_ViewerImage> createState() => _ViewerImageState();
}

class _ViewerImageState extends State<_ViewerImage> {
  Uint8List? _bytes;

  @override
  void initState() {
    super.initState();
    T4ImageCache.fetch(widget.image.url, widget.image.headers).then((b) {
      if (mounted && b != null) setState(() => _bytes = b);
    });
  }

  @override
  Widget build(BuildContext context) {
    final bytes = _bytes;
    return Center(
      child: bytes == null
          ? const SizedBox(
              width: 32,
              height: 32,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Image.memory(bytes, fit: BoxFit.contain),
    );
  }
}
