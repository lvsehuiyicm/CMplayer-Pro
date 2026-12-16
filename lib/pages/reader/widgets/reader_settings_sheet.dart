import 'dart:async' show unawaited;
import 'dart:ui' as ui;

import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/pages/common/focus/ds_focus_scope.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/pages/common/focus/tv_slider.dart';
import 'package:ds_player/pages/reader/reader_controller.dart';
import 'package:ds_player/pages/reader/widgets/reader_extras_sheet.dart';
import 'package:ds_player/services/media/reader_font_service.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/motion.dart' show Motion;
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/reader_theme.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:ds_player/utils/tv_keys.dart';
import 'package:flutter/services.dart' show KeyDownEvent, KeyUpEvent;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 小说阅读设置面板（升级稿 §三：四 tab 半屏抽屉 = 字体/排版/主题/其他）。
///
/// 面板结构（§3.0 + 2026-10-02 用户实锤迭代）：showAppSheetBox +
/// **SizedBox 固定高 62%**（四 tab 内容高度不一，自适应上限会让切 tab 时
/// 弹层高度跳动）+ Column[固定 tab 行 + Expanded(内滚)]。TV 焦点：
/// showAppSheetBox 路径无基座 DsFocusScope，自行包一层（§8.1）；
/// tab 行/段选「焦点移动即切换」radio 语义。
/// 阅读设置实时预览（Pro 0.0.25，xu：调滑条时设置面板盖住正文
/// 看不到效果）：面板顶部固定一段预览，按当前字体/字号/字距/
/// 行距/段距/页边距/主题/亮度渲染，滑条一动即时变样。原版与 txt
/// 两阅读器共用；原版按书字体经 [fontFamily] 传入。
class ReaderSettingsPreview extends StatelessWidget {
  const ReaderSettingsPreview({
    super.key,
    required this.settings,
    this.fontFamily,
  });

  final NovelReaderSettings settings;

  /// 覆盖字体族（原版阅读按书记忆的字体）；null 用 settings 的
  final String? fontFamily;

  @override
  Widget build(BuildContext context) {
    final palette = settings.theme == ReaderThemeMode.adaptive
        ? adaptiveReaderPalette(
            isDark: AppColors.isDark,
            accent: AppColors.primary,
            bgEnabled: false,
          )
        : kReaderPalettes[settings.theme]!;
    final family = fontFamily ?? settings.fontFamily;
    final style = TextStyle(
      fontSize: settings.fontSize,
      height: settings.lineHeight,
      letterSpacing: settings.letterSpacing,
      fontWeight: settings.bold ? FontWeight.w700 : FontWeight.normal,
      fontFamily:
          family.isEmpty || family.startsWith('__') ? null : family,
      color: palette.text,
    );
    final indent = settings.firstLineIndent ? '　　' : '';
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: palette.background,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.border),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Stack(
          children: [
            SizedBox(
              height: 96,
              child: ClipRect(
                child: OverflowBox(
                  alignment: Alignment.topCenter,
                  maxHeight: double.infinity,
                  child: Padding(
                padding: EdgeInsets.fromLTRB(
                    settings.pageMargin, 8, settings.pageMargin, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('预览',
                        style: TextStyle(
                            fontSize: 11, color: palette.subText)),
                    Text(
                      '$indent民谚有云：“富不过三代。”这话是非常有道理的，'
                      '家里纵然有金山银山，也架不住败家子孙的挥霍。',
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: style,
                    ),
                    SizedBox(
                        height:
                            settings.paraSpacing * settings.fontSize * 0.5),
                    Text(
                      '$indent到了民国年间，传到我祖父这一代就开始家道中落了。',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: style,
                    ),
                  ],
                ),
                  ),
                ),
              ),
            ),
            if (settings.dimLevel > 0)
              Positioned.fill(
                child: ColoredBox(
                  color: Colors.black.withValues(alpha: settings.dimLevel),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class ReaderSettingsSheet extends StatefulWidget {
  const ReaderSettingsSheet({super.key, this.initialTab = 0});

  /// 直达 tab（UiActions reader.tab.* 通道用）：0 字体 / 1 排版 / 2 主题 / 3 其他
  final int initialTab;

  /// 活动面板的切 tab 通道：非 null = 面板已打开。`reader.tab.*` 连发
  /// （自动化验收常态）经此切换内部 tab 而不是再叠一层 sheet（实锤：
  /// theme_next 验收中途连发 tab id，两个 showModalBottomSheet 叠出
  /// 双拖动条）
  static ValueChanged<int>? _activeTabRequest;

  static Future<void> show(BuildContext context, {int initialTab = 0}) {
    if (_activeTabRequest != null) {
      debugPrint('[DSDEBUG] readerSheet channel hit tab=$initialTab');
      _activeTabRequest!(initialTab.clamp(0, 3));
      return Future.value();
    }
    debugPrint('[DSDEBUG] readerSheet open fresh tab=$initialTab');
    // 原版阅读可能刚改过设置，先与落盘对齐再开面板
    if (Get.isRegistered<ReaderController>()) {
      Get.find<ReaderController>().reloadNovelSettingsFromStorage();
    }
    // 弹层高度 =「其他」tab 自然内容高（用户拍板：62% 固定比例导致字体/
    // 排版/主题 tab 大片留白）——高度锚在面板内部（Offstage misc 内容
    // 撑高）；外层只留 85% 上限保护横屏矮视口防溢出
    return showAppSheetBox(
      context,
      backgroundColor: AppColors.bgSurface,
      builder: (_) => SizedBox(
        // 面板只占下半屏（Pro 0.0.25，xu：面板盖住正文看不到
        // 调整效果）：固定 55% 高、内部滚动，顶部实时预览
        height: MediaQuery.sizeOf(context).height * 0.55,
        child: DsFocusScope(
          autofocus: true,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            child: ReaderSettingsSheet(initialTab: initialTab),
          ),
        ),
      ),
    );
  }

  @override
  State<ReaderSettingsSheet> createState() => _ReaderSettingsSheetState();
}

class _ReaderSettingsSheetState extends State<ReaderSettingsSheet> {
  static const _tabLabels = ['字体', '排版', '主题', '其他'];
  late int _tab = widget.initialTab.clamp(0, _tabLabels.length - 1);

  // 切 tab 通道句柄（存字段供 dispose identical 判等，防误清新面板通道）
  void _handleTabRequest(int t) {
    debugPrint('[DSDEBUG] readerSheet handle tab=$t mounted=$mounted cur=$_tab');
    if (mounted) setState(() => _tab = t.clamp(0, _tabLabels.length - 1));
  }

  late final void Function(int) _tabHandle = _handleTabRequest;

  /// 下载字体（面板下载钮与 UiActions reader.font.download 共用：
  /// id 通道取清单内第一款未下载字体，逐款补齐）
  Future<void> _downloadFont(ReaderFontDescriptor f) async {
    final err = await ReaderFontService.download(f);
    if (err != null) {
      SmartDialog.showToast(err);
      return;
    }
    SmartDialog.showToast('${f.displayName}已就绪');
    // 当前正选中该字体时通知正文重排（Rx 同实例赋值被短路）
    Get.find<ReaderController>().novelSettings.refresh();
  }

  Future<void> _downloadFontAuto() async {
    final f = ReaderFontService.fonts.firstWhere(
      (f) => !ReaderFontService.isDownloaded(f.family),
      orElse: () => ReaderFontService.fonts.first,
    );
    await _downloadFont(f);
  }

  /// 应用字体（reader.font.apply）：'' ↔ 已注册字体循环切换
  /// （内置清单已下载的 + 外部拷入的一并纳入）
  void _applyFont() {
    final reader = Get.find<ReaderController>();
    final cur = reader.novelSettings.value;
    final avail = [
      for (final f in ReaderFontService.fonts)
        if (ReaderFontService.isDownloaded(f.family)) f.family,
      // 外部拷入字体（非内置清单，scanExternal 注册成功的）
      ...ReaderFontService.externalFamilies,
    ];
    if (avail.isEmpty) {
      SmartDialog.showToast('先下载任意字体后应用');
      return;
    }
    final idx = cur.fontFamily.isEmpty ? -1 : avail.indexOf(cur.fontFamily);
    final next = idx + 1 >= avail.length ? '' : avail[idx + 1];
    reader.updateNovelSettings(cur.copyWith(fontFamily: next));
    SmartDialog.showToast(next.isEmpty
        ? '阅读字体：系统默认'
        : '阅读字体：${ReaderFontService.descriptorOf(next)?.displayName ?? next}');
  }

  @override
  void initState() {
    super.initState();
    ReaderSettingsSheet._activeTabRequest = _tabHandle;
    // 字体卡自动化 id（面板存活期有效；下载 20MB 级大文件长任务，id 驱动
    // 后轮询 ReaderFontService.progress 观察进度）
    UiActions.bindScope('readerFont', {
      'reader.font.download': () => unawaited(_downloadFontAuto()),
      'reader.font.apply': _applyFont,
      // 重扫 /sdcard/Fonts（用户拷入新字体后无需重启）
      'reader.font.rescan': () => unawaited(ReaderFontService.scanExternal()),
    });
    // 进面板即扫外部字体（新拷入的即时出现；幂等，已注册的跳过）
    unawaited(ReaderFontService.scanExternal());
  }

  @override
  void dispose() {
    UiActions.unbindOwner('readerFont');
    if (identical(ReaderSettingsSheet._activeTabRequest, _tabHandle)) {
      ReaderSettingsSheet._activeTabRequest = null;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reader = Get.find<ReaderController>();
    return Obx(() {
      final s = reader.novelSettings.value;
      // 高度锚（2026-10-02 用户拍板迭代）：以「其他」tab 内容自然高为
      // 弹层固定高——Offstage 副本参与布局撑高 Stack 但不绘制不可交互
      // （ExcludeFocus 防 TV 焦点遍历落进不可见副本）；矮 tab 留白、
      // 高 tab（如主题 13 色卡）在 Positioned.fill 内滚；横屏矮视口由
      // 外层 85% 上限收敛（misc 自身超高也走内滚）
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ReaderSettingsPreview(settings: s),
          const SizedBox(height: 8),
          _tabBar(),
          const SizedBox(height: 4),
          Expanded(
            child: SingleChildScrollView(
              physics: const ClampingScrollPhysics(),
              child: switch (_tab) {
                0 => _fontTab(reader, s),
                1 => _layoutTab(reader, s),
                2 => _themeTab(context, reader, s),
                _ => _miscTab(context, reader, s),
              },
            ),
          ),
        ],
      );
    });
  }

  // ===== tab 行（§8.1：←→ 移动焦点即切 tab，radio 语义；OK 无独立动作）=====

  Widget _tabBar() {
    return Row(
      children: [
        for (var i = 0; i < _tabLabels.length; i++)
          Expanded(
            child: DsFocusable(
              autofocus: i == _tab,
              showBadge: false,
              borderRadius: 6,
              onActivate: () => setState(() => _tab = i),
              onFocusChange: (got) {
                if (got && _tab != i) setState(() => _tab = i);
              },
              child: GestureDetector(
                // 触摸点击切 tab：DsFocusable 非 TV 形态是 child 透传
                // （onActivate 仅 OK 键触发），无手势则移动端点击完全
                // 无效（用户实锤大 bug）
                behavior: HitTestBehavior.opaque,
                onTap: () => setState(() => _tab = i),
                child: Container(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  decoration: BoxDecoration(
                    border: Border(
                      bottom: BorderSide(
                        width: _tab == i ? 2.5 : 1,
                        color:
                            _tab == i ? AppColors.text1 : AppColors.border,
                      ),
                    ),
                  ),
                  child: Center(
                    child: Text(
                      _tabLabels[i],
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight:
                            _tab == i ? FontWeight.w600 : FontWeight.w400,
                        color:
                            _tab == i ? AppColors.text1 : AppColors.text2,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  // ===== 字体 tab =====

  Widget _fontTab(ReaderController reader, NovelReaderSettings s) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _stepRow(reader, s),
        _SwitchRow(
          label: '加粗',
          value: s.bold,
          onChanged: (v) =>
              reader.updateNovelSettings(s.copyWith(bold: v)),
        ),
        const _SectionLabel('阅读字体'),
        _SystemFontCard(
          selected: s.fontFamily.isEmpty,
          onTap: () => reader.updateNovelSettings(s.copyWith(fontFamily: '')),
        ),
        // 系统通用字体族（Android serif=衬线/宋体类、sans-serif=黑体类，
        // 免下载即时生效；楷体系统无内置，走下方可下载霞鹜文楷）
        _GenericFontCard(
          reader: reader,
          s: s,
          title: '宋体（系统）',
          family: 'serif',
        ),
        _GenericFontCard(
          reader: reader,
          s: s,
          title: '黑体（系统）',
          family: 'sans-serif',
        ),
        // 可下载字体清单（楷/宋/黑，注册表驱动，追加条目自动出现）
        for (final f in ReaderFontService.fonts)
          _DownloadableFontCard(
            reader: reader,
            s: s,
            font: f,
            onDownload: () => unawaited(_downloadFont(f)),
          ),
        // 外部拷入字体（/sdcard/Fonts 里用户自放的 ttf/otf，
        // 文件名即字体名）：进面板时重扫目录，新拷入的即时出现
        if (ReaderFontService.externalFamilies.isNotEmpty) ...[
          const _SectionLabel('外部字体'),
          for (final family in ReaderFontService.externalFamilies.toList()..sort())
            _ExternalFontCard(reader: reader, s: s, family: family),
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text('拷贝 ttf/otf 到 /sdcard/Fonts 即可在此使用',
                style: TextStyle(
                    fontSize: 11,
                    color: AppColors.text2.withValues(alpha: 0.7))),
          ),
        ],
        const SizedBox(height: 8),
      ],
    );
  }

  /// 字号步进行（§3.1：− 18 +，14–32；OK 单步 / 长按连发自计时）。
  /// 布局对齐竞品（用户实锤）：label 居左，「⊖ 18 ⊕」圆形步进组紧凑靠右。
  Widget _stepRow(ReaderController reader, NovelReaderSettings s) {
    void step(double delta) {
      final cur = reader.novelSettings.value;
      final v = (cur.fontSize + delta).clamp(14.0, 48.0);
      if (v != cur.fontSize) {
        reader.updateNovelSettings(cur.copyWith(fontSize: v));
      }
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Text('字号', style: _labelStyle),
          const Spacer(),
          _HoldStepButton(
              label: '−', semantic: 'decrease', onStep: () => step(-1)),
          const SizedBox(width: 14),
          // 定宽数字：步进 14↔32 两位数不跳动
          SizedBox(
            width: 34,
            child: Text('${s.fontSize.round()}',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 20, color: AppColors.text1)),
          ),
          const SizedBox(width: 14),
          _HoldStepButton(
              label: '＋', semantic: 'increase', onStep: () => step(1)),
        ],
      ),
    );
  }

  // ===== 排版 tab =====

  Widget _layoutTab(ReaderController reader, NovelReaderSettings s) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 字距与行距同列（排版 tab，字距在行距上）：旧版字距
        // 在字体 tab、行距在排版 tab，调一个看不到另一个
        _SliderRow(
          label: '字距',
          value: s.letterSpacing,
          min: 0,
          max: 2.0,
          step: 0.1,
          display: s.letterSpacing.toStringAsFixed(1),
          onChanged: (v) =>
              update2(reader, (n) => n.copyWith(letterSpacing: v)),
        ),
        _SliderRow(
          label: '行距',
          value: s.lineHeight,
          min: 1.2,
          max: 2.6,
          step: 0.1,
          display: s.lineHeight.toStringAsFixed(1),
          onChanged: (v) =>
              update2(reader, (n) => n.copyWith(lineHeight: v)),
        ),
        _SliderRow(
          label: '段间距',
          value: s.paraSpacing,
          min: 0,
          max: 3.0,
          step: 0.1,
          display: s.paraSpacing.toStringAsFixed(1),
          onChanged: (v) =>
              update2(reader, (n) => n.copyWith(paraSpacing: v)),
        ),
        _SliderRow(
          label: '左右边距',
          value: s.pageMargin,
          min: 8,
          max: 48,
          step: 1,
          display: s.pageMargin.round().toString(),
          onChanged: (v) => update2(reader, (n) => n.copyWith(pageMargin: v)),
        ),
        _SliderRow(
          label: '上边距',
          value: s.vMarginTop,
          min: 8,
          max: 48,
          step: 1,
          display: s.vMarginTop.round().toString(),
          onChanged: (v) => update2(reader, (n) => n.copyWith(vMarginTop: v)),
        ),
        _SliderRow(
          label: '下边距',
          value: s.vMarginBottom,
          min: 8,
          max: 48,
          step: 1,
          display: s.vMarginBottom.round().toString(),
          onChanged: (v) =>
              update2(reader, (n) => n.copyWith(vMarginBottom: v)),
        ),
        const SizedBox(height: 8),
      ],
    );
  }

  // ===== 主题 tab =====

  Widget _themeTab(
      BuildContext context, ReaderController reader, NovelReaderSettings s) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 8),
        _ThemeCard(
          mode: ReaderThemeMode.adaptive,
          selected: s.theme == ReaderThemeMode.adaptive,
          onTap: () => reader
              .updateNovelSettings(s.copyWith(theme: ReaderThemeMode.adaptive)),
        ),
        const _SectionLabel('浅色'),
        _ThemeGrid(
          modes: kReaderLightThemes,
          selected: s.theme,
          onTap: (m) => reader.updateNovelSettings(s.copyWith(theme: m)),
        ),
        const _SectionLabel('深色'),
        _ThemeGrid(
          modes: kReaderDarkThemes,
          selected: s.theme,
          onTap: (m) => reader.updateNovelSettings(s.copyWith(theme: m)),
        ),
        const SizedBox(height: 8),
        _SliderRow(
          label: '阅读亮度',
          value: s.dimLevel * 100,
          min: 0,
          max: 50,
          step: 5,
          display: s.dimLevel <= 0
              ? '0%'
              : '${(s.dimLevel * 100).round()}%',
          onChanged: (v) =>
              update2(reader, (n) => n.copyWith(dimLevel: v / 100)),
        ),
        const SizedBox(height: 8),
      ],
    );
  }

  // ===== 其他 tab =====

  Widget _miscTab(
      BuildContext context, ReaderController reader, NovelReaderSettings s) {
    final scrollOnly = s.pageMode == ReaderPageMode.scroll;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _SectionLabel('翻页模式'),
        _PageModeSeg(
          value: s.pageMode,
          onChanged: (m) => update2(reader, (n) => n.copyWith(pageMode: m)),
        ),
        _SwitchRow(
          label: '详情页自动全屏',
          hint: '小说/漫画进详情直接进阅读，返回键回选集',
          value: Pref.readerAutoFullscreen,
          onChanged: (v) => setState(() => Pref.readerAutoFullscreen = v),
        ),
        _SwitchRow(
          label: '屏幕常亮',
          value: s.keepAwake,
          onChanged: (v) =>
              update2(reader, (n) => n.copyWith(keepAwake: v)),
        ),
        _SwitchRow(
          label: '显示时间',
          value: s.showClock,
          onChanged: (v) => update2(reader, (n) => n.copyWith(showClock: v)),
        ),
        _SwitchRow(
          label: '显示电量',
          value: s.showBattery,
          onChanged: (v) =>
              update2(reader, (n) => n.copyWith(showBattery: v)),
        ),
        _SwitchRow(
          label: '显示进度',
          value: s.showProgress,
          onChanged: (v) =>
              update2(reader, (n) => n.copyWith(showProgress: v)),
        ),
        _SwitchRow(
          label: '自动翻页',
          hint: scrollOnly ? '滚动模式自动滚动' : '翻页模式定时翻页',
          value: s.autoScroll,
          onChanged: (v) =>
              update2(reader, (n) => n.copyWith(autoScroll: v)),
        ),
        // 置灰仍展示（知情性）：焦点跳过（onChanged null → 不进焦点链）
        _SliderRow(
          label: '翻页速度',
          value: s.autoScrollSpeed,
          min: 1,
          max: 100,
          step: 1,
          display: s.autoScrollSpeed.round().toString(),
          onChanged: (v) =>
              update2(reader, (n) => n.copyWith(autoScrollSpeed: v)),
        ),
        _SwitchRow(
          label: '繁体转简体',
          value: s.toSimplified,
          onChanged: (v) =>
              update2(reader, (n) => n.copyWith(toSimplified: v)),
        ),
        _SwitchRow(
          label: '首行缩进',
          hint: '每段开头空两字',
          value: s.firstLineIndent,
          onChanged: (v) =>
              update2(reader, (n) => n.copyWith(firstLineIndent: v)),
        ),
        _SwitchRow(
          label: '音量键翻页',
          hint: '音量下键下一页，上键上一页（阅读时不调音量）',
          value: s.volumeKeyPage,
          onChanged: (v) =>
              update2(reader, (n) => n.copyWith(volumeKeyPage: v)),
        ),
        _SwitchRow(
          label: '横屏双页',
          hint: '原版阅读横屏双栏；txt 横屏版心放宽',
          value: s.dualPage,
          onChanged: (v) =>
              update2(reader, (n) => n.copyWith(dualPage: v)),
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.cleaning_services_outlined),
          title: const Text('净化替换'),
          subtitle: const Text('广告字/错字自己设规则换掉'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => unawaited(showReplaceRulesSheet(context)),
        ),
        // 只读行不进焦点链（TV 惯例：无动作项不抢焦点）
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(
            children: [
              Text('本次阅读时长', style: _labelStyle),
              const Spacer(),
              Obx(() => Text(
                  '${(reader.readSeconds.value / 60).round()} 分钟',
                  style: TextStyle(fontSize: 14, color: AppColors.text1))),
            ],
          ),
        ),
        Center(
          child: TextButton.icon(
            onPressed: () {
              // 重置排版参数；主题/开关/模式类用户偏好保留（§3.4）
              final cur = reader.novelSettings.value;
              reader.updateNovelSettings(cur.copyWith(
                fontSize: 20,
                bold: false,
                fontFamily: '',
                lineHeight: 1.7,
                letterSpacing: 0,
                paraSpacing: 0.6,
                pageMargin: 20,
                vMarginTop: 16,
                vMarginBottom: 16,
              ));
              SmartDialog.showToast('已恢复默认排版');
            },
            icon: Icon(Icons.restart_alt,
                size: 18, color: AppColors.text2),
            label:
                Text('恢复默认', style: TextStyle(color: AppColors.text2)),
          ),
        ),
        const SizedBox(height: 8),
      ],
    );
  }
}

// ---------- 面板内的公共小件 ----------

/// 滑条行（label + TvSlider + 值）。置灰（enabled=false）时禁值且不进
/// TV 焦点链（知情性灰显，§3.4）。
class _SliderRow extends StatelessWidget {
  const _SliderRow({
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.step,
    required this.display,
    required this.onChanged,
  });

  final String label;
  final double value;
  final double min;
  final double max;
  final double step;
  final String display;
  final ValueChanged<double> onChanged;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          SizedBox(
            width: 62,
            child: Text(label,
                style: TextStyle(
                    color:
                        AppColors.text2,
                    fontSize: 13)),
          ),
          Expanded(
            child: SliderTheme(
              data: SliderThemeData(
                overlayShape: SliderComponentShape.noOverlay,
                trackHeight: 3,
              ),
              child: TvSlider(
                value: value.clamp(min, max),
                min: min,
                max: max,
                divisions: ((max - min) / step).round(),
                label: display,
                activeColor: AppColors.primary,
                onChanged: (v) {
                        // 步进对齐 + 浮点尾清理（0.1 步进的二进制误差）
                        final snapped =
                            min + ((v - min) / step).round() * step;
                        onChanged(double.parse(snapped.toStringAsFixed(2)));
                      },
              ),
            ),
          ),
          SizedBox(
            width: 46,
            child: Text(display,
                textAlign: TextAlign.end,
                style: TextStyle(
                    color: AppColors.text1,
                    fontSize: 13)),
          ),
        ],
      ),
    );
  }
}

/// 步进按钮（−/＋）：OK/触摸单击单步；长按连发自计时（按下 400ms 进
/// 连续、每 200ms 步进——KeyRepeatEvent 盒子碎片化不可靠，§8.1）。
/// ⚠️ 不走 DsFocusable：其 Focus 会把注入节点的 onKeyEvent 覆盖为 null
/// （onMenu/长按语义非空才挂自己的 handler），OK 连发处理必须直挂节点，
/// 焦点视觉自绘（focusRing 描边）。
class _HoldStepButton extends StatefulWidget {
  const _HoldStepButton({
    required this.label,
    required this.semantic,
    required this.onStep,
  });

  final String label;
  final String semantic;
  final VoidCallback onStep;

  @override
  State<_HoldStepButton> createState() => _HoldStepButtonState();
}

class _HoldStepButtonState extends State<_HoldStepButton> {
  late final FocusNode _node = FocusNode(debugLabel: 'readerStep${widget.semantic}', onKeyEvent: _onKey);
  // late 初始化可安全引用实例方法（field initializer 不行）
  late final TvLongPressStepper _stepper =
      TvLongPressStepper(onRepeat: widget.onStep);
  bool _focused = false;

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (!TvKeys.isOk(event.logicalKey)) return KeyEventResult.ignored;
    if (event is KeyDownEvent) {
      widget.onStep(); // 立即单步
      _stepper.onKeyDown(); // 400ms 后进连发
      return KeyEventResult.handled;
    }
    if (event is KeyUpEvent) {
      _stepper.onKeyUp();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  void dispose() {
    _stepper.cancel();
    _node.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tv = PlatformUtils.tvLike;
    Widget btn = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) {
        widget.onStep();
        _stepper.onKeyDown();
      },
      onTapUp: (_) => _stepper.onKeyUp(),
      onTapCancel: () => _stepper.cancel(),
      // 圆形描边步进钮（对齐竞品步进组视觉）
      child: Container(
        width: 38,
        height: 38,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: AppColors.text1.withValues(alpha: 0.7)),
        ),
        child: Text(widget.label,
            style: TextStyle(fontSize: 20, color: AppColors.text1)),
      ),
    );
    if (!tv) return btn;
    return Focus(
      focusNode: _node,
      onFocusChange: (v) => setState(() => _focused = v),
      child: AnimatedContainer(
        duration: Motion.fast,
        foregroundDecoration: BoxDecoration(
          shape: BoxShape.circle,
          border: _focused
              ? Border.all(color: AppColors.focusRing, width: 2)
              : null,
        ),
        child: btn,
      ),
    );
  }
}

/// 面板开关行：整行 DsFocusable（OK 切换）+ 触摸点行同效；无动作项
/// （enabled=false）不进焦点链（DsFocusable onActivate=null 仍可聚焦，
/// 这里直接不包 DsFocusable——TV 惯例无动作项跳焦）。
class _SwitchRow extends StatelessWidget {
  const _SwitchRow({
    required this.label,
    required this.value,
    required this.onChanged,
    this.hint,
  });

  final String label;
  final bool value;

  /// null = 置灰（不进焦点链不响应）
  final ValueChanged<bool>? onChanged;
  final String? hint;

  @override
  Widget build(BuildContext context) {
    final enabled = onChanged != null;
    Widget row = Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label,
                    style: TextStyle(
                        color: enabled
                            ? AppColors.text1
                            : AppColors.text1.withValues(alpha: 0.45),
                        fontSize: 14)),
                if (hint != null)
                  Text(hint!,
                      style: TextStyle(
                          color: AppColors.text2.withValues(alpha: 0.6),
                          fontSize: 11)),
              ],
            ),
          ),
          _MiniSwitch(value: value, enabled: enabled),
        ],
      ),
    );
    if (!enabled) return row;
    return DsFocusable(
      showBadge: false,
      borderRadius: 8,
      onActivate: () => onChanged!(!value),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => onChanged!(!value),
        child: row,
      ),
    );
  }
}

/// 迷你开关胶囊（自绘）：Switch(onChanged: null) 会整枚置灰误导
/// （值是用户数据非禁用态），色态自绘两行解决。
class _MiniSwitch extends StatelessWidget {
  const _MiniSwitch({required this.value, required this.enabled});

  final bool value;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final on = value && enabled;
    return AnimatedContainer(
      duration: Motion.fast,
      width: 40,
      height: 22,
      curve: Curves.easeOut,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(11),
        color: on
            ? AppColors.primary
            : AppColors.border.withValues(alpha: enabled ? 1 : 0.4),
      ),
      child: Align(
        alignment: value ? Alignment.centerRight : Alignment.centerLeft,
        child: Container(
          margin: const EdgeInsets.symmetric(horizontal: 2),
          width: 18,
          height: 18,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: enabled ? Colors.white : Colors.white.withValues(alpha: 0.6),
          ),
        ),
      ),
    );
  }
}

/// 系统默认字体卡
class _SystemFontCard extends StatelessWidget {
  const _SystemFontCard({required this.selected, required this.onTap});

  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return _FontCardShell(
      selected: selected,
      onTap: onTap,
      title: '系统默认',
      selectedMark: selected,
      sampleStyle: const TextStyle(fontSize: 13),
    );
  }
}

/// 系统通用字体族卡（serif/sans-serif，免下载）
class _GenericFontCard extends StatelessWidget {
  const _GenericFontCard({
    required this.reader,
    required this.s,
    required this.title,
    required this.family,
  });

  final ReaderController reader;
  final NovelReaderSettings s;
  final String title;
  final String family;

  @override
  Widget build(BuildContext context) {
    final selected = s.fontFamily == family;
    return _FontCardShell(
      selected: selected,
      onTap: () => reader.updateNovelSettings(s.copyWith(fontFamily: family)),
      title: title,
      selectedMark: selected,
      sampleStyle: TextStyle(fontSize: 13, fontFamily: family),
    );
  }
}

/// 可下载字体卡（注册表驱动）：未下载 = 下载钮 + 大小微标 + 灰样张；
/// 下载中 = 进度圈；已下载 = ✓ + 目标字体样张（FontLoader 注册后即时生效）。
class _DownloadableFontCard extends StatelessWidget {
  const _DownloadableFontCard({
    required this.reader,
    required this.s,
    required this.font,
    required this.onDownload,
  });

  final ReaderController reader;
  final NovelReaderSettings s;
  final ReaderFontDescriptor font;

  /// 下载动作（面板 State._downloadFont 传入，与 UiActions reader.font.download 同源）
  final VoidCallback onDownload;

  @override
  Widget build(BuildContext context) {
    final selected = s.fontFamily == font.family;
    return Obx(() {
      final downloaded = ReaderFontService.downloaded.contains(font.family);
      final downloading = ReaderFontService.downloadingFamily.value == font.family;
      final progress = ReaderFontService.progress.value;
      return _FontCardShell(
        selected: selected,
        onTap: () {
          if (!downloaded) {
            SmartDialog.showToast('先下载字体后应用');
            return;
          }
          reader.updateNovelSettings(s.copyWith(fontFamily: font.family));
        },
        title: font.displayName,
        selectedMark: selected && downloaded,
        badge: downloaded ? null : font.sizeLabel,
        desc: downloaded ? null : font.desc,
        sampleStyle: TextStyle(
          fontSize: 13,
          // 已下载生效，未下载用系统字体灰显（§3.1）
          fontFamily: downloaded ? font.family : null,
          color: AppColors.text2.withValues(alpha: downloaded ? 1 : 0.6),
        ),
        trailing: downloading
            ? SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(
                    value: progress > 0 ? progress : null, strokeWidth: 2))
            : downloaded
                ? null
                : GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: onDownload,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 4),
                      decoration: BoxDecoration(
                        color: AppColors.primary.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text('下载',
                          style: TextStyle(
                              fontSize: 12, color: AppColors.primary)),
                    ),
                  ),
      );
    });
  }
}

/// 外部拷入字体卡（/sdcard/Fonts 用户自放文件，文件名即字体名）：
/// 必然已注册可用（scanExternal 注册成功才进集合），无下载钮——用户自行
/// 管理文件（目录里删掉即消失，重启/重扫后不再出现）。
class _ExternalFontCard extends StatelessWidget {
  const _ExternalFontCard({
    required this.reader,
    required this.s,
    required this.family,
  });

  final ReaderController reader;
  final NovelReaderSettings s;
  final String family;

  @override
  Widget build(BuildContext context) {
    final selected = s.fontFamily == family;
    return _FontCardShell(
      selected: selected,
      onTap: () => reader.updateNovelSettings(s.copyWith(fontFamily: family)),
      title: family,
      selectedMark: selected,
      sampleStyle: TextStyle(fontSize: 13, fontFamily: family),
    );
  }
}

/// 字体卡壳（§3.1：标题行 + 样张一行「永远相信美好的事情即将发生」）
class _FontCardShell extends StatelessWidget {
  const _FontCardShell({
    required this.selected,
    required this.onTap,
    required this.title,
    required this.sampleStyle,
    this.selectedMark = false,
    this.badge,
    this.desc,
    this.trailing,
  });

  final bool selected;
  final VoidCallback onTap;
  final String title;
  final bool selectedMark;
  final String? badge;
  final String? desc;
  final TextStyle sampleStyle;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return DsFocusable(
      showBadge: false,
      borderRadius: 10,
      onActivate: onTap,
      autofocus: false,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          width: double.infinity,
          margin: const EdgeInsets.symmetric(vertical: 4),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: AppColors.bgHover,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              width: selected ? 2 : 1,
              color: selected ? AppColors.primary : AppColors.border,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text(title,
                      style: TextStyle(
                          fontSize: 14,
                          color: AppColors.text1,
                          fontWeight: FontWeight.w600)),
                  if (badge != null) ...[
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 1),
                      decoration: BoxDecoration(
                        color: AppColors.bgSurface,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(badge!,
                          style: TextStyle(
                              fontSize: 10, color: AppColors.text2)),
                    ),
                  ],
                  const Spacer(),
                  ?trailing,
                  if (selectedMark) ...[
                    const SizedBox(width: 6),
                    Icon(Icons.check,
                        size: 16, color: AppColors.primary),
                  ],
                ],
              ),
              if (desc != null) ...[
                const SizedBox(height: 2),
                Text(desc!,
                    style: TextStyle(
                        fontSize: 11, color: AppColors.text2)),
              ],
              const SizedBox(height: 4),
              Text('永远相信美好的事情即将发生', style: sampleStyle),
            ],
          ),
        ),
      ),
    );
  }
}

/// 主题色卡网格（每行 4 张，2D 几何遍历走 SDK 免费能力）
class _ThemeGrid extends StatelessWidget {
  const _ThemeGrid({
    required this.modes,
    required this.selected,
    required this.onTap,
  });

  final List<ReaderThemeMode> modes;
  final ReaderThemeMode selected;
  final ValueChanged<ReaderThemeMode> onTap;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, cons) {
      final cardW = (cons.maxWidth - 3 * 8) / 4;
      return Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final m in modes)
            SizedBox(
              width: cardW,
              child: _ThemeCard(mode: m, selected: selected == m, onTap: () => onTap(m)),
            ),
        ],
      );
    });
  }
}

/// 单张主题色卡（§3.3：底色填充 + Aa 样字 + 名称，选中态主色描边）
class _ThemeCard extends StatelessWidget {
  const _ThemeCard({
    required this.mode,
    required this.selected,
    required this.onTap,
  });

  final ReaderThemeMode mode;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final adaptive = mode == ReaderThemeMode.adaptive;
    final bg = adaptive
        ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.12)
        : kReaderPalettes[mode]!.background;
    final fg = adaptive
        ? Theme.of(context).colorScheme.primary
        : kReaderPalettes[mode]!.text;
    return DsFocusable(
      showBadge: false,
      borderRadius: 10,
      onActivate: onTap,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          height: 64,
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              width: selected ? 2 : 1,
              color: selected ? AppColors.primary : AppColors.border,
            ),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text('Aa',
                  style: TextStyle(
                      fontSize: 15, fontWeight: FontWeight.w600, color: fg)),
              const SizedBox(height: 2),
              Text(readerThemeLabel(mode),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 10, color: fg)),
            ],
          ),
        ),
      ),
    );
  }
}

/// 翻页模式段选（§3.4：滚动/左右滑动/覆盖 + 仿真 Pro 预留）。
/// TV ←→ 移动焦点即切换（radio 语义）；仿真 = 置灰 + 右上角橙色 PRO
/// 角标 + 点击 toast（不进焦点链）——实现已裁撤（2026-10-02 拍板），
/// 枚举口子保留在 ReaderPageMode.simul，落盘值按 cover 回落。
class _PageModeSeg extends StatelessWidget {
  const _PageModeSeg({required this.value, required this.onChanged});

  final ReaderPageMode value;
  final ValueChanged<ReaderPageMode> onChanged;

  @override
  Widget build(BuildContext context) {
    Widget seg(Widget child, {required bool on}) => Container(
          margin: const EdgeInsets.symmetric(horizontal: 3),
          padding: const EdgeInsets.symmetric(vertical: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              width: on ? 2 : 1,
              color: on ? AppColors.primary : AppColors.border,
            ),
          ),
          child: child,
        );

    Widget opt(ReaderPageMode mode, _PageModeIconKind icon, String label) {
      // txt 没有真仿真（simul 落盘值按覆盖渲染），不挂仿真
      // 标签误导；原版设的仿真在这里显示为覆盖选中
      final on = value == mode ||
          (mode == ReaderPageMode.cover &&
              value == ReaderPageMode.simul);
      return Expanded(
        child: DsFocusable(
          showBadge: false,
          borderRadius: 8,
          onActivate: () => onChanged(mode),
          onFocusChange: (got) {
            if (got) onChanged(mode); // 焦点移动即生效
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => onChanged(mode),
            child: seg(
              Column(
                children: [
                  _PageModeIcon(
                      kind: icon,
                      color: on ? AppColors.text1 : AppColors.text2),
                  const SizedBox(height: 3),
                  Text(label,
                      maxLines: 1,
                      style: TextStyle(
                          fontSize: 11,
                          color: on ? AppColors.text1 : AppColors.text2)),
                ],
              ),
              on: on,
            ),
          ),
        ),
      );
    }

    return Row(
      children: [
        opt(ReaderPageMode.scroll, _PageModeIconKind.scroll, '滚动'),
        opt(ReaderPageMode.horizontal, _PageModeIconKind.swipe, '左右滑动'),
        opt(ReaderPageMode.cover, _PageModeIconKind.cover, '覆盖'),
      ],
    );
  }
}

/// 翻页模式线性图标（竞品对齐，CustomPaint 自绘，弃 emoji）：
/// scroll = 横线组+上箭头（弹性滚动）/ swipe = 竖屏框+左右双向箭头 /
/// cover = 双卡错位叠放 / book = 摊开书本（仿真 Pro）。
class _PageModeIcon extends StatelessWidget {
  const _PageModeIcon({required this.kind, required this.color});

  final _PageModeIconKind kind;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: const Size(22, 20),
      painter: _PageModeIconPainter(
          kind: kind, color: color, bgColor: AppColors.bgSurface),
    );
  }
}

enum _PageModeIconKind { scroll, swipe, cover, book }

class _PageModeIconPainter extends CustomPainter {
  _PageModeIconPainter({
    required this.kind,
    required this.color,
    required this.bgColor,
  });

  final _PageModeIconKind kind;
  final Color color;

  /// cover 前卡填充色（面板背景）——实底盖住后卡边缘才有「覆盖」语义
  final Color bgColor;

  @override
  void paint(ui.Canvas canvas, ui.Size size) {
    final paint = ui.Paint()
      ..style = ui.PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..strokeCap = ui.StrokeCap.round
      ..strokeJoin = ui.StrokeJoin.round
      ..color = color;
    final w = size.width;

    ui.RRect rrect(double l, double t, double ww, double hh, double r) =>
        ui.RRect.fromRectAndRadius(
            ui.Rect.fromLTWH(l, t, ww, hh), ui.Radius.circular(r));

    switch (kind) {
      case _PageModeIconKind.scroll:
        // 竞品：三条横线（渐短）+ 右侧向上箭头
        canvas
          ..drawLine(const ui.Offset(3, 4.5), const ui.Offset(14, 4.5), paint)
          ..drawLine(const ui.Offset(3, 10), const ui.Offset(12, 10), paint)
          ..drawLine(const ui.Offset(3, 15.5), const ui.Offset(10, 15.5), paint)
          ..drawPath(
              ui.Path()
                ..moveTo(18.5, 16)
                ..lineTo(18.5, 5)
                ..moveTo(15.6, 7.9)
                ..lineTo(18.5, 5)
                ..lineTo(21.4, 7.9),
              paint);
      case _PageModeIconKind.swipe:
        // 竞品：竖屏圆角框 + 内部左右双向箭头
        canvas
          ..drawRRect(rrect(5, 1.5, 12, 17, 2.5), paint)
          ..drawPath(
              ui.Path()
                ..moveTo(8.2, 10)
                ..lineTo(13.8, 10)
                ..moveTo(9.9, 8.3)
                ..lineTo(8.2, 10)
                ..lineTo(9.9, 11.7)
                ..moveTo(12.1, 8.3)
                ..lineTo(13.8, 10)
                ..lineTo(12.1, 11.7),
              paint);
      case _PageModeIconKind.cover:
        // 竞品：双卡错位叠放（后卡露一角，前卡实底覆盖）
        final front = rrect(9.5, 3.5, 10, 11, 1.5);
        canvas
          ..drawRRect(rrect(2.5, 5.5, 10, 11, 1.5), paint)
          ..drawRRect(
              front,
              ui.Paint()
                ..style = ui.PaintingStyle.fill
                ..color = bgColor
                ..isAntiAlias = true)
          ..drawRRect(front, paint);
      case _PageModeIconKind.book:
        // 竞品：摊开的书（左右两页 + 中缝）
        canvas
          ..drawPath(
              ui.Path()
                ..moveTo(w / 2, 4)
                ..cubicTo(w / 2 - 3, 2.6, 2.6, 2.6, 1.6, 3.8)
                ..lineTo(1.6, 14.2)
                ..cubicTo(2.6, 13.2, w / 2 - 3, 13.2, w / 2, 15)
                ..cubicTo(w / 2 + 3, 13.2, w - 2.6, 13.2, w - 1.6, 14.2)
                ..lineTo(w - 1.6, 3.8)
                ..cubicTo(w - 2.6, 2.6, w / 2 + 3, 2.6, w / 2, 4),
              paint)
          ..drawLine(ui.Offset(w / 2, 4), ui.Offset(w / 2, 15), paint);
    }
  }

  @override
  bool shouldRepaint(_PageModeIconPainter old) =>
      old.kind != kind || old.color != color;
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 10, bottom: 4),
      child: Text(text,
          style: TextStyle(
              fontSize: 12,
              color: AppColors.text2,
              fontWeight: FontWeight.w600)),
    );
  }
}

// AppColors 令牌全非 const（设计令牌纪律），本样式不可 const
final TextStyle _labelStyle = TextStyle(fontSize: 13, color: AppColors.text2);

/// 设置写入口（面板各控件统一走这里保证「读最新值再写」——面板 Obx 的
/// s 闭包在连点时可能滞后一拍）
void update2(ReaderController reader, NovelReaderSettings Function(NovelReaderSettings) pick) {
  reader.updateNovelSettings(pick(reader.novelSettings.value));
}
