import 'dart:async' show Timer, unawaited;
import 'dart:convert' show jsonEncode;
import 'dart:io' show File;

import 'package:battery_plus/battery_plus.dart';
import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/pages/reader/reader_pager_js.dart';
import 'package:ds_player/pages/reader/reader_controller.dart';
import 'package:ds_player/pages/reader/widgets/reader_extras_sheet.dart';
import 'package:ds_player/pages/reader/widgets/reader_settings_sheet.dart'
    show ReaderSettingsPreview;
import 'package:ds_player/services/book/reader_extras_service.dart';
import 'package:ds_player/services/book/reader_tts_service.dart';
import 'package:ds_player/services/book/volume_key_service.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:ds_player/services/media/reader_font_service.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/reader_theme.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_inappwebview/flutter_inappwebview.dart' as iaw;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

/// 原版排版阅读页（Pro 0.0.22，xu：四种格式都做成原版）：
/// epub/mobi 章节原 HTML/CSS 在 WebView 渲染（标题样式/图片/
/// 原书字体保留），目录层级可点跳章；字体可换手机字体库并
/// 按书记忆；长按选字查词（欧路/系统词典）；听书读纯文本章；
/// 进度（章+滚动比例）与书签落盘。txt/pdf 不走本页。
class OriginalReaderPage extends StatefulWidget {
  const OriginalReaderPage({super.key, required this.item});

  final NovelShelfItem item;

  @override
  State<OriginalReaderPage> createState() => _OriginalReaderPageState();
}

class _OriginalReaderPageState extends State<OriginalReaderPage>
    with WidgetsBindingObserver {
  iaw.InAppWebViewController? _web;
  late NovelReaderSettings _settings;
  late int _chapter;
  double _ratio = 0;
  String _selection = '';
  bool _ready = false;
  bool _chrome = false;
  int _page = 1;
  int _pageTotal = 1;
  String _pendingAnchor = '';
  Timer? _clockTimer;
  int _batteryLevel = -1;
  List<String> _embeddedFonts = const [];
  String _embeddedFontCss = '';
  Timer? _saveTimer;
  Timer? _autoTimer;
  int? _dragChapter;
  bool _chapterLoading = true; // 首章加载中
  int _chapterLoadSeq = 0;
  Timer? _chapterLoadTimer;
  final FlutterTts _tts = FlutterTts();
  bool _ttsPlaying = false;
  int _ttsGeneration = 0;

  NovelShelfItem get item => widget.item;
  int get _total => item.chapterTotal;
  List<String> get _titles => NovelDownloadService.loadChapterNames(item.key);

  @override
  void initState() {
    super.initState();
    // 原版听书是本页自己的引擎：停掉 txt 听书残留防双声
    unawaited(ReaderTtsService.instance.stop());
    WidgetsBinding.instance.addObserver(this);
    _settings = NovelReaderSettings.fromJson(
        GStorage.setting.get(SettingBoxKey.readerNovelSettings));
    _chapter = item.lastReadChapter.clamp(0, _total < 1 ? 0 : _total - 1);
    _ratio = item.lastReadRatio;
    VolumeKeyService.register(_onVolumeKey,
        enabled: _settings.volumeKeyPage);
    _clockTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() {});
      unawaited(_pollBattery());
    });
    unawaited(_pollBattery());
    unawaited(_scanEmbeddedFonts());
    _syncKeepAwake();
    unawaited(_prepare());
  }

  Future<void> _prepare() async {
    await ReaderFontService.ensureLoaded();
    final ok = await NovelDownloadService.to.ensureOriginal(item);
    if (!mounted) return;
    if (!ok) {
      SmartDialog.showToast('这本书还没有原版排版数据，请重新导入一次');
      Get.back<void>();
      return;
    }
    setState(() => _ready = true);
    // 首章 onLoadStop 不来时的兜底（同 _loadChapter）
    final seq = _chapterLoadSeq;
    _chapterLoadTimer?.cancel();
    _chapterLoadTimer = Timer(const Duration(seconds: 8), () {
      if (mounted && seq == _chapterLoadSeq) _chapterLoading = false;
    });
    _syncAutoPage();
    unawaited(_checkMissingFont());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _saveTimer?.cancel();
      NovelDownloadService.to
          .updateReadProgress(item.key, _chapter, _ratio);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _saveTimer?.cancel();
    _autoTimer?.cancel();
    _chapterLoadTimer?.cancel();
    _clockTimer?.cancel();
    _ttsGeneration++;
    VolumeKeyService.unregister(_onVolumeKey);
    unawaited(WakelockPlus.disable());
    unawaited(_tts.stop());
    NovelDownloadService.to.updateReadProgress(item.key, _chapter, _ratio);
    super.dispose();
  }

  ReaderPalette get _palette {
    final theme = _settings.theme;
    if (theme == ReaderThemeMode.adaptive) {
      return adaptiveReaderPalette(
        isDark: AppColors.isDark,
        accent: AppColors.primary,
        bgEnabled: false,
      );
    }
    return kReaderPalettes[theme]!;
  }

  String get _bookFont => NovelDownloadService.bookFontFamily(item.key);

  Future<void> _pollBattery() async {
    try {
      final level = await Battery().batteryLevel;
      if (mounted && level != _batteryLevel) {
        setState(() => _batteryLevel = level);
      }
    } catch (_) {}
  }

  /// 原书内嵌字体（Pro 0.0.27，xu：和 Moon+ 一样用书自带字体）：
  /// 扫 original/ 里抽出的字体文件 + CSS/章 HTML 的 @font-face
  /// 声明，按文件名配对后注入绝对 file:// 的 @font-face——原书
  /// CSS 里的相对 url 写错/对不上时也能加载。默认字体选择=
  /// 原书字体（不注入 font-family 覆盖，保留原书字体栈）；只有
  /// 用户明确选手机字体库字体才覆盖（_injectedCss 的 fontRule）。
  Future<void> _scanEmbeddedFonts() async {
    final dir = NovelDownloadService.originalDir(item.key);
    final fontFiles = <String, String>{};
    final faces = <({String family, String file})>[];
    try {
      for (final e in dir.listSync(recursive: true)) {
        if (e is! File) continue;
        final lower = e.path.toLowerCase();
        final base = e.path.split('/').last.toLowerCase();
        if (lower.endsWith('.ttf') ||
            lower.endsWith('.otf') ||
            lower.endsWith('.woff') ||
            lower.endsWith('.woff2')) {
          fontFiles[base] = e.path;
        } else if ((lower.endsWith('.css') ||
                lower.endsWith('.html')) &&
            e.lengthSync() < 512 * 1024) {
          final text = await e.readAsString();
          for (final m in RegExp(r'@font-face\s*\{([^}]*)\}')
              .allMatches(text)) {
            final block = m.group(1)!;
            final fam = RegExp(r'''font-family\s*:\s*["']?([^;"'}]+)''')
                .firstMatch(block)
                ?.group(1)
                ?.trim();
            final src = RegExp(r'''url\(\s*["']?([^)"']+)''')
                .firstMatch(block)
                ?.group(1)
                ?.trim();
            if (fam == null || fam.isEmpty || src == null) continue;
            final file = src.split('#').first.split('/').last.toLowerCase();
            faces.add((family: fam, file: Uri.decodeComponent(file)));
          }
        }
      }
    } catch (_) {}
    final names = <String>[];
    final css = StringBuffer();
    for (final face in faces) {
      final path = fontFiles[face.file];
      if (path == null) continue;
      if (!names.contains(face.family)) names.add(face.family);
      css.write("@font-face{font-family:'${face.family}';"
          "src:url('file://$path');}");
    }
    // 有字体文件但没声明配对：也记名（选择器展示用）
    if (names.isEmpty && fontFiles.isNotEmpty) {
      names.addAll(fontFiles.keys);
    }
    if (!mounted) return;
    setState(() {
      _embeddedFonts = names;
      _embeddedFontCss = css.toString();
    });
    if (_embeddedFontCss.isNotEmpty) unawaited(_applyCss());
  }

  static String _cssColor(Color c) =>
      '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';

  /// 注入 CSS：原版排版保留，只覆盖字号/字距/行距/边距/底字色，
  /// 选了字体时 @font-face 指向字体库文件并全章套用
  /// 纸纹背景（自绘 CSS 渐变，无外部素材）：护眼主题带细纹，
  /// 跟随/纯色主题不加
  String get _paperTexture {
    switch (_settings.theme) {
      case ReaderThemeMode.parchment:
        return 'background-image:'
            'repeating-linear-gradient(0deg,rgba(120,90,40,.045) 0 1px,'
            'transparent 1px 3px),'
            'repeating-linear-gradient(90deg,rgba(120,90,40,.035) 0 1px,'
            'transparent 1px 4px),'
            'radial-gradient(ellipse at 50% 40%,rgba(255,250,230,.5),'
            'rgba(160,120,60,.18));';
      case ReaderThemeMode.paper:
      case ReaderThemeMode.cream:
        return 'background-image:'
            'repeating-linear-gradient(0deg,rgba(120,100,70,.03) 0 1px,'
            'transparent 1px 3px),'
            'radial-gradient(ellipse at 50% 40%,rgba(255,255,250,.45),'
            'rgba(180,160,120,.12));';
      case ReaderThemeMode.green:
      case ReaderThemeMode.mint:
        return 'background-image:'
            'repeating-linear-gradient(0deg,rgba(40,90,60,.035) 0 1px,'
            'transparent 1px 3px),'
            'radial-gradient(ellipse at 50% 40%,rgba(255,255,255,.35),'
            'rgba(60,120,80,.12));';
      case ReaderThemeMode.night:
      case ReaderThemeMode.inkGreen:
      case ReaderThemeMode.deepBlue:
      case ReaderThemeMode.pureBlack:
        return 'background-image:'
            'radial-gradient(ellipse at 50% 40%,rgba(255,255,255,.05),'
            'rgba(0,0,0,.25));';
      default:
        return '';
    }
  }

  String _injectedCss() {
    final palette = _palette;
    final family = _bookFont;
    final fontPath = ReaderFontService.fontPaths[family];
    final face = (family.isNotEmpty && fontPath != null)
        ? "@font-face{font-family:'CmBookFont';"
            "src:url('file://$fontPath');}"
        : '';
    const genericCss = {
      '__serif': 'serif',
      '__kaiti': 'KaiTi,STKaiti,serif',
      '__sans': 'sans-serif',
    };
    final fontRule = family.isEmpty
        ? ''
        : genericCss.containsKey(family)
            ? 'body,body *{font-family:${genericCss[family]} !important;}'
            : "body,body *{font-family:'CmBookFont',"
                "'${family.replaceAll("'", '')}',serif !important;}";
    final paged = _settings.pageMode == ReaderPageMode.horizontal ||
        _settings.pageMode == ReaderPageMode.simul ||
        _settings.pageMode == ReaderPageMode.cover;
    // 离散分页（Pro 0.0.27，xu 录屏左右滑仍重叠）：弃 CSS
    // columns——栏几何由 WebView 内部决定、真机对不上。改 JS
    // 把章节切成恰好一屏的 .cm-page 离散页（reader_pager_js），
    // flex 轨道首尾相接 + overflow 封口，物理上不可能重叠；
    // 仿真=同页滑入动画，横屏双页=页宽减半一步两页。
    final margin = _settings.pageMargin;
    final pagedCss = paged
        ? 'html.cm-paged,html.cm-paged body{height:100% !important;'
            'overflow:hidden !important;}'
            'html.cm-paged #cm-page-wrap{display:none !important;}'
            '#cm-pages{position:fixed;inset:0;overflow:hidden;'
            'touch-action:none;}'
            '#cm-track{display:flex;height:100%;will-change:transform;'
            'transform:translate3d(0,0,0);backface-visibility:hidden;}'
            '.cm-page{flex:0 0 auto;width:100vw;height:100%;'
            'position:relative;box-sizing:border-box;overflow:hidden;'
            'contain:layout paint style;backface-visibility:hidden;'
            'padding:14px ${margin}px 42px;'
            'background:${_cssColor(palette.background)};$_paperTexture}'
            'html.cm-dual .cm-page{width:50vw;}'
            '#cm-measure{position:fixed;left:0;top:0;'
            'visibility:hidden;z-index:-1;}'
            '.cm-page-inner{height:100%;overflow:hidden;position:relative;}'
            '.cm-page *{max-width:100% !important;'
            'box-sizing:border-box !important;}'
            '.cm-page div,.cm-page section,.cm-page article,'
            '.cm-page main{float:none !important;'
            'position:static !important;}'
            '.cm-page img,.cm-page svg,.cm-page video{'
            'max-height:calc(100vh - 64px) !important;'
            'width:auto !important;height:auto !important;}'
            '.cm-page table{max-width:100% !important;}'
            '.cm-page pre{white-space:pre-wrap !important;'
            'word-break:break-all !important;}'
        : '';
    // 字号必须压过原书 CSS（Pro 0.0.24 修：只压 body 时书里
    // p/div/span 自带 px/pt 字号盖过继承，滑到 32 仍显小）：
    // html 根字号 + 正文元素 1em 全 !important，标题按比例放大；
    // -webkit-text-size-adjust 关掉 WebView 自动缩放字号
    final fs = _settings.fontSize;
    // 字距（与 txt 阅读共用 letterSpacing，0–2.0px）：为 0 时
    // 整条不注入，保留原书自带字距、现有排版不变；大于 0 才
    // !important 压过原书 CSS（body 继承 + 正文元素/标题直压，
    // 同字号/行距的覆盖面）。分页测量走真实布局，自动跟随重排
    final lsRule = _settings.letterSpacing > 0
        ? 'letter-spacing:'
            '${_settings.letterSpacing.toStringAsFixed(2)}px !important;'
        : '';
    return '$_embeddedFontCss$face'
        'html{background:${_cssColor(palette.background)} !important;'
        'font-size:${fs}px !important;'
        '-webkit-text-size-adjust:none !important;'
        'text-size-adjust:none !important;'
        'margin:0 !important;padding:0 !important;'
        '}'
        'body{background:${_cssColor(palette.background)} !important;$_paperTexture'
        'color:${_cssColor(palette.text)} !important;'
        'font-size:${fs}px !important;'
        '-webkit-text-size-adjust:none !important;'
        'line-height:${_settings.lineHeight} !important;$lsRule'
        'margin:0 !important;padding:0 !important;'
        'box-sizing:border-box !important;'
        'word-break:break-word;}'
        '#cm-page-wrap{box-sizing:border-box !important;'
        'background:${_cssColor(palette.background)} !important;'
        'color:${_cssColor(palette.text)} !important;'
        'padding:12px ${margin}px 48px !important;'
        'word-break:break-word;}'
        '$pagedCss'
        'body p,body div,body span,body li,body td,body th,'
        'body blockquote,body section,body article,body a,'
        'body font{font-size:1em !important;'
        'line-height:${_settings.lineHeight} !important;$lsRule}'
        'body h1{font-size:1.7em !important;$lsRule}'
        'body h2{font-size:1.45em !important;$lsRule}'
        'body h3{font-size:1.25em !important;$lsRule}'
        'body h4,body h5,body h6{font-size:1.1em !important;$lsRule}'
        'mark.cm-hl{background:#ffe58a;color:inherit;'
        'border-radius:2px;padding:0 1px;}'
        'p{margin-bottom:${_settings.paraSpacing}em !important;'
        '${_settings.firstLineIndent ? 'text-indent:2em !important;' : 'text-indent:0 !important;'}}'
        'img{max-width:100% !important;height:auto !important;}'
        '$fontRule';
  }

  bool get _paged => _settings.pageMode != ReaderPageMode.scroll;

  /// 把当前设置交给离散分页引擎重排（保持近似位置/锚点）
  Future<void> _setupPager() async {
    final web = _web;
    if (web == null) return;
    final cfg = jsonEncode({
      'mode': _paged ? 'paged' : 'scroll',
      // 覆盖 chip 旧版传 simul=true，实际跑的是仿真时长；
      // 两模式分开传，覆盖走离场页钉住的真覆盖
      'simul': _settings.pageMode == ReaderPageMode.simul,
      'cover': _settings.pageMode == ReaderPageMode.cover,
      'dual': _settings.dualPage,
      'margin': _settings.pageMargin,
      'ratio': _ratio,
      'anchor': _pendingAnchor,
    });
    if (_paged) _pendingAnchor = '';
    await web.evaluateJavascript(
        source: 'window.__cmSetup && window.__cmSetup($cfg);');
  }

  Future<void> _applyCss({bool setup = true}) async {
    final web = _web;
    if (web == null) return;
    await web.evaluateJavascript(source: '''
      (function(){
        var vp=document.querySelector('meta[name=viewport]');
        if(!vp){vp=document.createElement('meta');vp.name='viewport';
          document.head.appendChild(vp);}
        vp.content='width=device-width,initial-scale=1,'
          +'maximum-scale=1,user-scalable=no';
        var wrap=document.getElementById('cm-page-wrap');
        if(!wrap){
          wrap=document.createElement('div');
          wrap.id='cm-page-wrap';
          while(document.body.firstChild){
            wrap.appendChild(document.body.firstChild);
          }
          document.body.appendChild(wrap);
        }
        var old=document.getElementById('cm-reader-css');
        if(old) old.remove();
        var st=document.createElement('style');
        st.id='cm-reader-css';
        st.textContent=${jsonEncode(_injectedCss())};
        document.head.appendChild(st);
      })();
    ''');
    await web.evaluateJavascript(source: kReaderPagerJs);
    if (setup) await _setupPager();
  }

  void _loadChapter(int index, {String anchor = '', double ratio = 0}) {
    if (index < 0 || index >= _total) return;
    final file = NovelDownloadService.originalChapterFile(item.key, index);
    if (!file.existsSync()) {
      // 跳转目标章文件不见了：留在当前章，不切过去看空白
      SmartDialog.showToast('这一章文件不见了');
      return;
    }
    final seq = ++_chapterLoadSeq;
    _chapterLoading = true;
    // 兜底：onLoadStop 不来（加载失败/WebView 异常）时旧版
    // _chapterLoading 永真，自动翻页从此死掉。超时只清本
    // 次加载的标记，不误清更新一次翻章
    _chapterLoadTimer?.cancel();
    _chapterLoadTimer = Timer(const Duration(seconds: 8), () {
      if (mounted && seq == _chapterLoadSeq) _chapterLoading = false;
    });
    setState(() {
      _chapter = index;
      _ratio = ratio;
      _selection = '';
      _page = 1;
      _pageTotal = 1;
    });
    _pendingAnchor = anchor;
    unawaited(_web?.loadUrl(
      urlRequest: iaw.URLRequest(
        url: iaw.WebUri('file://${file.path}'
            '${anchor.isEmpty ? '' : '#$anchor'}'),
      ),
    ));
    NovelDownloadService.to.updateReadProgress(item.key, index, ratio);
  }

  void _onScrollRatio(double ratio) {
    _ratio = ratio;
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 300), () {
      NovelDownloadService.to.updateReadProgress(item.key, _chapter, _ratio);
    });
  }

  // ===== 原书字体缺失 → 下载弹窗 =====

  /// 扫原版 CSS/章 HTML 里声明的 font-family，与字体库比对；
  /// 缺失且不是通用族时弹窗给下载入口（点下载进字体库并套用）
  Future<void> _checkMissingFont() async {
    if (_bookFont.isNotEmpty) return;
    // 书自带内嵌字体就用原书字体，不弹窗推下载（Moon+ 同行为）
    await _scanEmbeddedFonts();
    if (_embeddedFonts.isNotEmpty) return;
    final declared = <String>{};
    final dir = NovelDownloadService.originalDir(item.key);
    try {
      for (final e in dir.listSync(recursive: true)) {
        if (e is! File) continue;
        final lower = e.path.toLowerCase();
        if (!lower.endsWith('.css') && !lower.endsWith('.html')) continue;
        if (e.lengthSync() > 512 * 1024) continue;
        final text = await e.readAsString();
        for (final m in RegExp(r'font-family\s*:\s*([^;}]+)')
            .allMatches(text)) {
          for (final part in m.group(1)!.split(',')) {
            // CSS 转义解码（\5B8B\4F53 → 宋体，Pro 0.0.30）
            final name = ReaderFontService.decodeCssFontName(
                part.trim().replaceAll(RegExp(r'''["']'''), ''));
            if (name.isNotEmpty) declared.add(name);
          }
        }
        if (declared.length > 12) break;
      }
    } catch (_) {}
    // 只跳过通用族；宋体/黑体/楷体等真字体名要匹配直下款
    // （Pro 0.0.30，xu：你自己搜出来我直接下载）
    const generic = {
      'serif', 'sans-serif', 'monospace', 'cursive', 'fantasy',
      'inherit', 'initial', 'default', 'system-ui', '-apple-system',
    };
    final known = <String>{
      for (final f in ReaderFontService.fonts) f.family.toLowerCase(),
      for (final f in ReaderFontService.externalFamilies) f.toLowerCase(),
      for (final f in ReaderFontService.downloaded) f.toLowerCase(),
    };
    final missing = declared
        .where((n) =>
            !generic.contains(n.toLowerCase()) &&
            !known.contains(n.toLowerCase()))
        .toList();
    if (missing.isEmpty || !mounted) return;
    await _showFontDownloadSheet(
      title: '这本书用的字体不在字体库',
      subtitle: '原书字体：${missing.take(3).join('、')}。'
          '下面排最前的是最接近的，点「下载」直接下到字体库'
          '，下完点「套用」用上。',
      matched: ReaderFontService.matchBookFonts(missing),
    );
  }

  // ===== 字体下载 / 选择 =====

  Future<void> _showFontDownloadSheet({
    required String title,
    required String subtitle,
    List<ReaderFontDescriptor> matched = const [],
  }) async {
    var appliedFamily = _bookFont;
    await showAppSheetBox<void>(
      context,
      builder: (sheetContext) => StatefulBuilder(
        builder: (_, setSheetState) => SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.75,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
                  child: Text(title,
                      style: const TextStyle(
                          fontSize: 16, fontWeight: FontWeight.w600)),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Text(subtitle,
                      style:
                          TextStyle(fontSize: 13, color: AppColors.text2)),
                ),
                Flexible(
                  child: Obx(() {
                    final downloading =
                        ReaderFontService.downloadingFamily.value;
                    final progress = ReaderFontService.progress.value;
                    // 读 RxSet 使下载完成当场刷新成「套用」
                    final downloaded = ReaderFontService.downloaded.toSet();
                    // 与原书字体接近的排最前（Pro 0.0.30）
                    final ordered = [
                      ...matched,
                      for (final f in ReaderFontService.fonts)
                        if (!matched.contains(f)) f,
                    ];
                    return ListView(
                      shrinkWrap: true,
                      children: [
                        for (final f in ordered)
                          ListTile(
                            leading:
                                const Icon(Icons.font_download_outlined),
                            title: Text(f.displayName),
                            subtitle: Text(
                              appliedFamily == f.family
                                  ? '正在用这款（这本书）'
                                  : downloaded.contains(f.family)
                                      ? '已下载 · 点「套用」用上'
                                      : '${matched.contains(f) ? '与原书字体接近 · ' : ''}'
                                          '${f.desc} · ${f.sizeLabel}',
                              style: const TextStyle(fontSize: 12),
                            ),
                            trailing: downloading == f.family
                                ? SizedBox(
                                    width: 72,
                                    child: LinearProgressIndicator(
                                        value:
                                            progress > 0 ? progress : null),
                                  )
                                : downloaded.contains(f.family)
                                    ? TextButton(
                                        onPressed: downloading.isNotEmpty
                                            ? null
                                            : () => unawaited(_applyFont(
                                                f, () => setSheetState(() =>
                                                    appliedFamily =
                                                        f.family))),
                                        child: Text(appliedFamily == f.family
                                            ? '已套用'
                                            : '套用'),
                                      )
                                    : TextButton(
                                        onPressed: downloading.isNotEmpty
                                            ? null
                                            : () => unawaited(
                                                _downloadFont(f)),
                                        child: const Text('下载'),
                                      ),
                            onTap: downloading.isNotEmpty
                                ? null
                                : downloaded.contains(f.family)
                                    ? () => unawaited(_applyFont(
                                        f,
                                        () => setSheetState(() =>
                                            appliedFamily = f.family)))
                                    : () => unawaited(_downloadFont(f)),
                          ),
                        const Divider(),
                        ListTile(
                          leading: const Icon(Icons.open_in_browser_outlined),
                          title: const Text('去网页下载字体（备用）'),
                          subtitle: const Text(
                              '上面没有想要的再去网页挑，下载后把 ttf/otf '
                              '放到 /sdcard/Fonts，再回来选'),
                          onTap: () => unawaited(launchUrl(
                            Uri.parse('https://fonts.google.com'),
                            mode: LaunchMode.externalApplication,
                          )),
                        ),
                      ],
                    );
                  }),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                  child: Text(
                    '字体下载到手机字体库（${ReaderFontService.scanDirs().first}），'
                    '以后别的书也能用。下载完不会自动退出，可继续下别的。',
                    style: TextStyle(fontSize: 12, color: AppColors.text3),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 只下载不退出（Pro 0.0.28，xu：下载完一个字体不要自动
  /// 退出）：下完留在面板里，行变成「套用」按钮自己点。
  Future<void> _downloadFont(ReaderFontDescriptor font) async {
    SmartDialog.showToast('正在下载${font.displayName}…');
    final err = await ReaderFontService.download(font);
    SmartDialog.showToast(err ?? '已下载${font.displayName}，点「套用」用上');
  }

  Future<void> _applyFont(
      ReaderFontDescriptor font, void Function() onApplied) async {
    await NovelDownloadService.setBookFontFamily(item.key, font.family);
    onApplied();
    if (!mounted) return;
    setState(() {});
    await _applyCss();
    SmartDialog.showToast('已套用${font.displayName}（这本书记住）');
  }

  Future<void> _showFontPicker() async {
    await ReaderFontService.scanExternal();
    if (!mounted) return;
    final current = _bookFont;
    await showAppSheetBox<void>(
      context,
      builder: (sheetContext) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.8,
          ),
          child: ListView(
            shrinkWrap: true,
            children: [
              const ListTile(
                title: Text('阅读字体（这本书）',
                    style: TextStyle(fontWeight: FontWeight.w600)),
                subtitle: Text('手机字体库里的字体都在这，不同书可换不同字体'),
              ),
              _fontTile(
                  sheetContext,
                  '',
                  '原书字体',
                  _embeddedFonts.isEmpty
                      ? '用书里自带的排版字体（默认）'
                      : '内嵌：${_embeddedFonts.take(3).join('、')}（默认）',
                  current.isEmpty),
              _fontTile(sheetContext, '__serif', '宋体', '系统宋体族',
                  current == '__serif'),
              _fontTile(sheetContext, '__kaiti', '楷体', '系统楷体族',
                  current == '__kaiti'),
              _fontTile(sheetContext, '__sans', '黑体', '系统黑体族',
                  current == '__sans'),
              for (final family in ReaderFontService.downloaded.toList()
                ..sort())
                _fontTile(
                  sheetContext,
                  family,
                  ReaderFontService.descriptorOf(family)?.displayName ??
                      family,
                  '字体库',
                  current == family,
                ),
              const Divider(),
              ListTile(
                leading: const Icon(Icons.download_outlined),
                title: const Text('下载字体'),
                subtitle: const Text('宋体/楷体/黑体/书法体，下载进字体库'),
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  unawaited(_showFontDownloadSheet(
                    title: '下载字体到字体库',
                    subtitle: '点一款下载，下载完点「套用」用上。',
                  ));
                },
              ),
              ListTile(
                leading: const Icon(Icons.folder_open_outlined),
                title: const Text('选择字体库文件夹'),
                subtitle: Text(Pref.readerFontFolder.isEmpty
                    ? '你的字体库在别处时选它，里面的 ttf/otf 都会进来'
                    : Pref.readerFontFolder),
                onTap: () => unawaited(_pickFontFolder(sheetContext)),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _fontTile(BuildContext sheetContext, String family, String name,
      String desc, bool selected) {
    return ListTile(
      leading: Icon(selected
          ? Icons.radio_button_checked
          : Icons.radio_button_unchecked),
      title: Text(name,
          style: TextStyle(
              fontFamily: family.startsWith('__') || family.isEmpty
                  ? null
                  : family)),
      subtitle: Text(desc, style: const TextStyle(fontSize: 12)),
      onTap: () async {
        await NovelDownloadService.setBookFontFamily(item.key, family);
        if (sheetContext.mounted) Navigator.of(sheetContext).pop();
        if (!mounted) return;
        setState(() {});
        await _applyCss();
      },
    );
  }

  Future<void> _pickFontFolder(BuildContext sheetContext) async {
    final path = await FilePicker.getDirectoryPath();
    if (path == null || path.isEmpty) return;
    Pref.setReaderFontFolder(path);
    await ReaderFontService.scanExternal();
    if (sheetContext.mounted) Navigator.of(sheetContext).pop();
    SmartDialog.showToast('字体库已扫描，重新点字体选择');
  }

  /// 翻一页（离散页引擎）；到章界自动进上一/下一章
  Future<void> _turnPage(int dir) async {
    final result =
        await _web?.evaluateJavascript(source: 'window.__cmGo($dir);');
    final state = result?.toString() ?? '';
    if (state.contains('end') && _chapter < _total - 1) {
      _loadChapter(_chapter + 1);
    } else if (state.contains('start') && _chapter > 0) {
      _loadChapter(_chapter - 1, ratio: 1);
    }
  }

  /// 点按分区：分页模式 JS 已处理左右翻页/链接/图片，只把
  /// 中间点按报回来开关上下栏；上下滚任意处开关
  void _onTapZone(double _) {
    if (mounted) setState(() => _chrome = !_chrome);
  }

  /// 章内链接（目录页等）：按链接文字对目录标题跳章，带锚点；
  /// 对不上时按 N.html 章序兜底
  void _onLink(String href, String text) {
    final fragment =
        href.contains('#') ? href.split('#').last : '';
    final file = href.split('#').first.split('/').last;
    final numMatch = RegExp(r'^(\d+)\.html?$').firstMatch(file);
    if (numMatch != null) {
      final index = int.parse(numMatch.group(1)!);
      if (index >= 0 && index < _total) {
        _loadChapter(index, anchor: fragment);
        return;
      }
    }
    var toc = NovelDownloadService.loadToc(item.key);
    if (toc.isEmpty) {
      final titles = _titles;
      toc = [
        for (var i = 0; i < titles.length; i++)
          (title: titles[i], chapterIndex: i, level: 0, anchor: ''),
      ];
    }
    final needle = text.replaceAll(RegExp(r'\s+'), '');
    if (needle.isNotEmpty) {
      for (final e in toc) {
        final title = e.title.replaceAll(RegExp(r'\s+'), '');
        if (title == needle ||
            title.contains(needle) ||
            needle.contains(title)) {
          _loadChapter(e.chapterIndex,
              anchor: fragment.isNotEmpty ? fragment : e.anchor);
          return;
        }
      }
    }
    SmartDialog.showToast('这个链接跳不过去');
  }

  // ===== 目录 / 书签 =====

  Future<void> _showToc() async {
    var toc = NovelDownloadService.loadToc(item.key);
    if (toc.isEmpty) {
      final titles = _titles;
      toc = [
        for (var i = 0; i < titles.length; i++)
          (title: titles[i], chapterIndex: i, level: 0, anchor: ''),
      ];
    }
    final marks = NovelDownloadService.loadBookmarks(item.key);
    if (!mounted) return;
    await showAppSheetBox<void>(
      context,
      builder: (sheetContext) => StatefulBuilder(
        builder: (_, setSheetState) => SafeArea(
        child: SizedBox(
          height: MediaQuery.sizeOf(sheetContext).height * 0.8,
          child: DefaultTabController(
            length: 2,
            child: Column(
              children: [
                const TabBar(tabs: [Tab(text: '目录'), Tab(text: '书签')]),
                Expanded(
                  child: TabBarView(
                    children: [
                      ListView.builder(
                        itemCount: toc.length,
                        itemBuilder: (_, i) {
                          final e = toc[i];
                          final current = e.chapterIndex == _chapter;
                          return ListTile(
                            dense: true,
                            contentPadding: EdgeInsets.only(
                                left: 16 + e.level * 20.0, right: 16),
                            title: Text(
                              e.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 14,
                                color: current ? AppColors.primary : null,
                                fontWeight: current
                                    ? FontWeight.w600
                                    : FontWeight.normal,
                              ),
                            ),
                            onTap: () {
                              Navigator.of(sheetContext).pop();
                              _loadChapter(e.chapterIndex,
                                  anchor: e.anchor);
                            },
                          );
                        },
                      ),
                      marks.isEmpty
                          ? const Center(child: Text('还没有书签，底栏点书签添加'))
                          : ListView.builder(
                              itemCount: marks.length,
                              itemBuilder: (_, i) {
                                final mark = marks[i];
                                final chapter =
                                    (mark['chapter'] as num?)?.toInt() ?? 0;
                                final ratio =
                                    (mark['ratio'] as num?)?.toDouble() ?? 0;
                                return ListTile(
                                  leading: const Icon(Icons.bookmark_outline),
                                  title: Text(
                                      mark['label']?.toString() ?? '书签'),
                                  subtitle: Text(
                                      '第 ${chapter + 1} 章 · ${(ratio * 100).round()}%'),
                                  trailing: IconButton(
                                    icon: const Icon(Icons.delete_outline),
                                    onPressed: () async {
                                      final removed = marks.removeAt(i);
                                      await NovelDownloadService
                                          .removeBookmark(item.key, removed);
                                      setSheetState(() {});
                                    },
                                  ),
                                  onTap: () {
                                    Navigator.of(sheetContext).pop();
                                    _loadChapter(chapter, ratio: ratio);
                                  },
                                );
                              },
                            ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        ),
      ),
    );
  }

  Future<void> _addBookmark() async {
    final titles = _titles;
    final label = _chapter < titles.length
        ? titles[_chapter]
        : '第 ${_chapter + 1} 章';
    final added = await NovelDownloadService.addBookmark(item.key, {
      'chapter': _chapter,
      'ratio': _ratio,
      'label': label,
      'time': DateTime.now().millisecondsSinceEpoch,
    });
    SmartDialog.showToast(added ? '书签已添加' : '这里已有书签');
  }

  // ===== 查词 / 听书 =====

  Future<void> _lookup() async {
    final ok = await ReaderExtras.lookupWord(_selection);
    if (!ok) SmartDialog.showToast('没找到词典应用，已复制选中的字');
  }

  // ===== 划线 / 笔记 / 搜索（Pro 0.0.23）=====

  Future<void> _highlightSelection({String note = ''}) async {
    final quote = _selection.trim();
    if (quote.isEmpty) return;
    await ReaderExtras.addAnnotation(item.key,
        chapter: _chapter, quote: quote, note: note);
    await _web?.evaluateJavascript(source: '''
      (function(){
        var sel=window.getSelection();
        if(!sel.rangeCount) return;
        var range=sel.getRangeAt(0);
        var mark=document.createElement('mark');
        mark.className='cm-hl';
        try{ range.surroundContents(mark); }
        catch(e){
          mark.appendChild(range.extractContents());
          range.insertNode(mark);
        }
        sel.removeAllRanges();
      })();
    ''');
    if (mounted) setState(() => _selection = '');
    SmartDialog.showToast(note.isEmpty ? '已划线' : '笔记已保存');
  }

  Future<void> _noteSelection() async {
    final note = await showNoteInputDialog(context);
    if (note == null) return;
    await _highlightSelection(note: note);
  }

  void _showAnnotations() {
    unawaited(showAnnotationsSheet(
      context,
      bookKey: item.key,
      bookTitle: item.vodName,
      chapterTitles: _titles,
      onJump: (chapter, quote) => unawaited(() async {
        final raw =
            await NovelDownloadService.readChapter(item.key, chapter);
        var ratio = 0.0;
        if (raw != null && raw.isNotEmpty && quote.trim().isNotEmpty) {
          // quote 是变换后（净化/繁转简）显示文本里选的，
          // 定位前同样变换原文，否则繁体原文找不到简体 quote
          final text = ReaderExtras.transform(raw,
              simplified: _settings.toSimplified);
          final at = text.indexOf(quote.trim());
          if (at >= 0) ratio = (at / text.length).clamp(0.0, 1.0);
        }
        if (mounted) _loadChapter(chapter, ratio: ratio);
      }()),
    ));
  }

  void _showBookSearch() {
    unawaited(showBookSearchSheet(
      context,
      bookKey: item.key,
      chapterTotal: _total,
      onJump: (chapter, ratio) => _loadChapter(chapter, ratio: ratio),
    ));
  }

  /// 章加载后：净化/繁转简变换文本节点 + 重画本章划线
  Future<void> _applyExtrasJs() async {
    final web = _web;
    if (web == null) return;
    final payload = jsonEncode(ReaderExtras.transformPayload(
        simplified: _settings.toSimplified));
    final quotes = jsonEncode([
      for (final a in ReaderExtras.loadAnnotations(item.key))
        if (a.chapter == _chapter) a.quote,
    ]);
    await web.evaluateJavascript(source: '''
      (function(){
        var data=$payload;
        if(data.rules.length || data.t2s){
          var walker=document.createTreeWalker(
              (document.getElementById('cm-page-wrap')||document.body), NodeFilter.SHOW_TEXT);
          var nodes=[];
          while(walker.nextNode()) nodes.push(walker.currentNode);
          nodes.forEach(function(n){
            var t=n.nodeValue;
            data.rules.forEach(function(r){
              t=t.split(r[0]).join(r[1]);
            });
            if(data.t2s){
              t=t.split('').map(function(c){
                return data.t2s[c]||c;
              }).join('');
            }
            n.nodeValue=t;
          });
        }
        var quotes=$quotes;
        // 跨文本节点划线：quote 常被原书标签切成多段，旧版只在
        // 单节点里找、重排/换章回来就消失。拼全文定位再映射回
        // 节点区间，逐段 surround（去空白匹配兜底）
        function textNodes(){
          var walker=document.createTreeWalker(
              (document.getElementById('cm-page-wrap')||document.body),
              NodeFilter.SHOW_TEXT);
          var nodes=[]; var node;
          while(node=walker.nextNode()){
            if(node.parentElement &&
               node.parentElement.closest('mark.cm-hl')) continue;
            nodes.push(node);
          }
          return nodes;
        }
        quotes.forEach(function(q){
          if(!q) return;
          var nodes=textNodes();
          var full=''; var starts=[];
          nodes.forEach(function(n){ starts.push(full.length); full+=n.nodeValue; });
          var at=full.indexOf(q);
          var end=at+q.length;
          if(at<0){
            var stripped=''; var map=[];
            for(var i=0;i<full.length;i++){
              if(!/\\s/.test(full[i])){ stripped+=full[i]; map.push(i); }
            }
            var q2=q.replace(/\\s+/g,'');
            var at2=stripped.indexOf(q2);
            if(at2<0 || !q2) return;
            at=map[at2]; end=map[at2+q2.length-1]+1;
          }
          // 从后往前逐段包，避免偏移失效
          for(var k=nodes.length-1;k>=0;k--){
            var ns=starts[k], ne=ns+nodes[k].nodeValue.length;
            var a=Math.max(at,ns), b=Math.min(end,ne);
            if(a>=b) continue;
            var range=document.createRange();
            range.setStart(nodes[k],a-ns);
            range.setEnd(nodes[k],b-ns);
            var mark=document.createElement('mark');
            mark.className='cm-hl';
            try{ range.surroundContents(mark); }catch(e){}
          }
        });
      })();
    ''');
  }

  // ===== 自动翻页（Pro 0.0.23）=====

  void _syncAutoPage() {
    _autoTimer?.cancel();
    _autoTimer = null;
    if (!_settings.autoScroll) return;
    final seconds = (14 - _settings.autoScrollSpeed / 10).clamp(3.0, 14.0);
    _autoTimer = Timer.periodic(
      Duration(milliseconds: (seconds * 1000).round()),
      (_) => unawaited(_autoPageTick()),
    );
  }

  Future<void> _autoPageTick() async {
    final web = _web;
    // 章加载中不翻：旧章末尾状态会让每个 tick 都再跳一章
    if (web == null || !mounted || _chapterLoading) return;
    if (_paged) {
      final result =
          await web.evaluateJavascript(source: 'window.__cmGo(1);');
      if (result?.toString().contains('end') == true) {
        if (_chapter < _total - 1) {
          _loadChapter(_chapter + 1);
        } else {
          _updateSettings(_settings.copyWith(autoScroll: false));
          SmartDialog.showToast('已是最后一章');
        }
      }
      return;
    }
    final result = await web.evaluateJavascript(source: '''
      (function(){
        var h=document.documentElement;
        var max=h.scrollHeight-h.clientHeight;
        if(h.scrollTop>=max-4) return 'end';
        h.scrollBy({top:h.clientHeight*0.9,behavior:'smooth'});
        return 'ok';
      })();
    ''');
    if (result?.toString().contains('end') == true) {
      if (_chapter < _total - 1) {
        _loadChapter(_chapter + 1);
      } else {
        _updateSettings(_settings.copyWith(autoScroll: false));
        SmartDialog.showToast('已是最后一章');
      }
    }
  }

  void _syncKeepAwake() {
    unawaited(_settings.keepAwake
        ? WakelockPlus.enable()
        : WakelockPlus.disable());
  }

  /// 音量键翻页：下键下一页/上键上一页（滚动模式滚一屏）
  void _onVolumeKey(int dir) {
    if (!mounted) return;
    if (_settings.pageMode == ReaderPageMode.scroll) {
      unawaited(_web?.evaluateJavascript(source: '''
        (function(){
          var h=document.documentElement;
          h.scrollBy({top:$dir*h.clientHeight*0.9,behavior:'smooth'});
        })();
      '''));
    } else {
      unawaited(_turnPage(dir));
    }
  }

  Future<void> _toggleTts() async {
    if (_ttsPlaying) {
      _ttsGeneration++;
      await _tts.stop();
      if (mounted) setState(() => _ttsPlaying = false);
      return;
    }
    final gen = ++_ttsGeneration;
    setState(() => _ttsPlaying = true);
    try {
      await _tts.awaitSpeakCompletion(true);
      await _tts.setLanguage('zh-CN');
      var chapter = _chapter;
      var emptyStreak = 0;
      while (gen == _ttsGeneration && chapter < _total) {
        // 朗读中用户手动翻章：跟随当前章，不按旧位置跳章
        if (_chapter != chapter) chapter = _chapter;
        final text =
            await NovelDownloadService.readChapter(item.key, chapter) ?? '';
        final titles = _titles;
        final chunks = ReaderTtsService.chunkText(
          chapter < titles.length ? titles[chapter] : '',
          text,
        );
        if (chunks.isEmpty) {
          // 空章连跳 3 章就停，不瞬间翻完整本书
          emptyStreak++;
          if (emptyStreak >= 3 || chapter >= _total - 1) break;
          await Future<void>.delayed(
              const Duration(milliseconds: 600));
          if (gen != _ttsGeneration) return;
          chapter++;
          if (mounted) _loadChapter(chapter);
          continue;
        }
        emptyStreak = 0;
        var interrupted = false;
        for (final chunk in chunks) {
          if (gen != _ttsGeneration) return;
          if (_chapter != chapter) {
            interrupted = true;
            break;
          }
          await _tts.speak(chunk);
        }
        if (interrupted) continue; // 循环头跟随新章
        chapter++;
        if (chapter < _total && mounted) _loadChapter(chapter);
      }
    } catch (_) {}
    if (mounted && gen == _ttsGeneration) {
      setState(() => _ttsPlaying = false);
    }
  }

  // ===== 设置（字号/字距/行距/边距，与纯文本阅读共用一份）=====

  void _updateSettings(NovelReaderSettings next) {
    setState(() => _settings = next);
    GStorage.setting.put(
        SettingBoxKey.readerNovelSettings, jsonEncode(next.toJson()));
    // 同步 txt 阅读控制器内存快照，防它下次整份盖回旧设置
    if (Get.isRegistered<ReaderController>()) {
      Get.find<ReaderController>().novelSettings.value = next;
    }
    unawaited(_applyCss());
    _syncAutoPage();
    _syncKeepAwake();
    VolumeKeyService.setEnabled(next.volumeKeyPage);
  }

  Future<void> _showSettings() async {
    await showAppSheetBox<void>(
      context,
      backgroundColor: AppColors.bgSurface,
      builder: (sheetContext) => StatefulBuilder(
        builder: (_, setSheetState) {
          void update(NovelReaderSettings next) {
            _updateSettings(next);
            setSheetState(() {});
          }

          // 面板只占下半屏 + 顶部实时预览（Pro 0.0.25，xu：面板
          // 盖住正文看不到调整效果；滚动时行重叠——shrinkWrap
          // ListView 在限高弹层里高度随内容变、拖动滚动互相打架，
          // 改固定 55% 高 + 预览钉顶 + 列表独立滚动）
          return SafeArea(
            child: SizedBox(
              height: MediaQuery.sizeOf(sheetContext).height * 0.55,
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                    child: ReaderSettingsPreview(
                      settings: _settings,
                      fontFamily: _bookFont,
                    ),
                  ),
                  Expanded(
                    child: ListView(
                      physics: const ClampingScrollPhysics(),
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
                      children: [
                        const Text('阅读设置',
                            style: TextStyle(
                                fontSize: 16, fontWeight: FontWeight.w600)),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.text_fields_outlined),
                    title: const Text('字体选择'),
                    subtitle: Text(_bookFont.isEmpty
                        ? '原版字体 · 手机字体库 /sdcard/Fonts'
                        : '当前：${ReaderFontService.descriptorOf(_bookFont)?.displayName ?? _bookFont}'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.of(sheetContext).pop();
                      unawaited(_showFontPicker());
                    },
                  ),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.download_outlined),
                    title: const Text('下载字体'),
                    subtitle: const Text('下到手机字体库，下载完点套用'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.of(sheetContext).pop();
                      unawaited(_showFontDownloadSheet(
                        title: '下载字体到字体库',
                        subtitle: '点一款下载，下载完点「套用」用上。',
                      ));
                    },
                  ),
                  const Divider(),
                  _sliderRow('字号', _settings.fontSize, 14, 48,
                      (v) => update(_settings.copyWith(fontSize: v))),
                  // 字距放字号下、行距上：0–2.0px 步进 0.1
                  // （_sliderRow 范围≤3 自动 0.1 步进），默认 0；
                  // update 即持久化 + 重注入 CSS + 预览跟变
                  _sliderRow('字距', _settings.letterSpacing, 0, 2,
                      (v) => update(_settings.copyWith(letterSpacing: v))),
                  _sliderRow('行距', _settings.lineHeight, 1.2, 2.6,
                      (v) => update(_settings.copyWith(lineHeight: v))),
                  _sliderRow('段距', _settings.paraSpacing, 0, 3,
                      (v) => update(_settings.copyWith(paraSpacing: v))),
                  _sliderRow('页边距', _settings.pageMargin, 8, 48,
                      (v) => update(_settings.copyWith(pageMargin: v))),
                  _sliderRow('亮度', _settings.dimLevel * 100, 0, 50,
                      (v) => update(_settings.copyWith(dimLevel: v / 100))),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('首行缩进'),
                    subtitle: const Text('每段开头空两字'),
                    value: _settings.firstLineIndent,
                    onChanged: (v) =>
                        update(_settings.copyWith(firstLineIndent: v)),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('屏幕常亮'),
                    value: _settings.keepAwake,
                    onChanged: (v) =>
                        update(_settings.copyWith(keepAwake: v)),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('音量键翻页'),
                    subtitle: const Text('音量下键下一页，上键上一页'),
                    value: _settings.volumeKeyPage,
                    onChanged: (v) =>
                        update(_settings.copyWith(volumeKeyPage: v)),
                  ),
                  const Divider(),
                  const Text('翻页方式',
                      style: TextStyle(fontWeight: FontWeight.w600)),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final (mode, label) in const [
                        (ReaderPageMode.scroll, '上下滚'),
                        (ReaderPageMode.horizontal, '左右滑'),
                        (ReaderPageMode.cover, '覆盖'),
                        (ReaderPageMode.simul, '仿真翻页'),
                      ])
                        ChoiceChip(
                          label: Text(label),
                          selected: _settings.pageMode == mode,
                          onSelected: (_) =>
                              update(_settings.copyWith(pageMode: mode)),
                        ),
                    ],
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('自动翻页'),
                    subtitle: const Text('按速度自动翻，章尾自动下一章'),
                    value: _settings.autoScroll,
                    onChanged: (v) =>
                        update(_settings.copyWith(autoScroll: v)),
                  ),
                  _sliderRow('翻页速度', _settings.autoScrollSpeed, 1, 100,
                      (v) =>
                          update(_settings.copyWith(autoScrollSpeed: v))),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('繁体转简体'),
                    value: _settings.toSimplified,
                    onChanged: (v) {
                      update(_settings.copyWith(toSimplified: v));
                      _loadChapter(_chapter, ratio: _ratio);
                    },
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('横屏双页'),
                    subtitle: const Text('横屏时像摊开一本书两栏'),
                    value: _settings.dualPage,
                    onChanged: (v) =>
                        update(_settings.copyWith(dualPage: v)),
                  ),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.cleaning_services_outlined),
                    title: const Text('净化替换'),
                    subtitle: const Text('广告字/错字自己设规则换掉'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => unawaited(showReplaceRulesSheet(
                      sheetContext,
                      onChanged: () => _loadChapter(_chapter, ratio: _ratio),
                    )),
                  ),
                  const Divider(),
                  const Text('护眼主题',
                      style: TextStyle(fontWeight: FontWeight.w600)),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final (mode, label) in const [
                        (ReaderThemeMode.adaptive, '跟随'),
                        (ReaderThemeMode.paper, '纸白'),
                        (ReaderThemeMode.parchment, '羊皮'),
                        (ReaderThemeMode.green, '护眼绿'),
                        (ReaderThemeMode.night, '夜间'),
                      ])
                        ChoiceChip(
                          label: Text(label),
                          selected: _settings.theme == mode,
                          onSelected: (_) =>
                              update(_settings.copyWith(theme: mode)),
                        ),
                    ],
                  ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /// 滑条行：步进吸附（字号/边距 1、行距/段距 0.1、亮度 5、
  /// 速度 1），滑块位置/显示数字/实际生效值三者一致
  /// （Pro 0.0.24 修：原连续滑条显示取整、生效是小数）
  Widget _sliderRow(String label, double value, double min, double max,
      ValueChanged<double> onChanged) {
    final step = max - min <= 3 ? 0.1 : (label == '亮度' ? 5.0 : 1.0);
    final snapped =
        (min + ((value.clamp(min, max) - min) / step).round() * step)
            .clamp(min, max);
    return Row(
      children: [
        SizedBox(width: 56, child: Text(label)),
        Expanded(
          child: Slider(
            value: snapped.toDouble(),
            min: min,
            max: max,
            divisions: ((max - min) / step).round(),
            onChanged: (v) =>
                onChanged(double.parse(v.toStringAsFixed(2))),
          ),
        ),
        SizedBox(
            width: 44,
            child: Text(label == '亮度'
                ? '${snapped.round()}%'
                : snapped.toStringAsFixed(step < 1 ? 1 : 0))),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = _palette;
    final titles = _titles;
    final chapterTitle =
        _chapter < titles.length ? titles[_chapter] : '第 ${_chapter + 1} 章';
    return Scaffold(
      backgroundColor: palette.background,
      body: Stack(
        children: [
          // 上下栏浮层（Pro 0.0.30，xu：点击全屏屏幕会闪）：
          // WebView 尺寸恒定不随栏显隐变化，不重排不重绘，
          // 栏只做滑入淡出，和静读天下一样不闪
          Positioned.fill(
            child: Padding(
              padding: EdgeInsets.only(
                top: MediaQuery.viewPaddingOf(context).top,
                bottom: 24,
              ),
              child: !_ready
                  ? const Center(child: CircularProgressIndicator())
                  : iaw.InAppWebView(
                      initialUrlRequest: iaw.URLRequest(
                        url: iaw.WebUri(
                            'file://${NovelDownloadService.originalChapterFile(item.key, _chapter).path}'),
                      ),
                      initialSettings: iaw.InAppWebViewSettings(
                        javaScriptEnabled: true,
                        supportZoom: false,
                        transparentBackground: true,
                        allowFileAccess: true,
                        allowFileAccessFromFileURLs: true,
                        allowUniversalAccessFromFileURLs: true,
                      ),
                      onWebViewCreated: (controller) {
                        _web = controller;
                        controller..addJavaScriptHandler(
                          handlerName: 'cmSelection',
                          callback: (args) {
                            final text =
                                args.isEmpty ? '' : args.first.toString();
                            if (mounted && text != _selection) {
                              setState(() => _selection = text);
                            }
                          },
                        )
                        ..addJavaScriptHandler(
                          handlerName: 'cmScroll',
                          callback: (args) {
                            if (args.isEmpty) return;
                            final ratio =
                                double.tryParse(args.first.toString()) ?? 0;
                            _onScrollRatio(ratio);
                          },
                        )
                        ..addJavaScriptHandler(
                          handlerName: 'cmTap',
                          callback: (args) {
                            final x = args.isEmpty
                                ? 0.5
                                : double.tryParse(args.first.toString()) ??
                                    0.5;
                            _onTapZone(x);
                          },
                        )
                        ..addJavaScriptHandler(
                          handlerName: 'cmPage',
                          callback: (args) {
                            if (args.length < 3 || !mounted) return;
                            final page =
                                int.tryParse(args[0].toString()) ?? 1;
                            final total =
                                int.tryParse(args[1].toString()) ?? 1;
                            final ratio =
                                double.tryParse(args[2].toString()) ?? 0;
                            if (page != _page || total != _pageTotal) {
                              setState(() {
                                _page = page;
                                _pageTotal = total;
                              });
                            }
                            _onScrollRatio(ratio);
                          },
                        )
                        ..addJavaScriptHandler(
                          handlerName: 'cmEdge',
                          callback: (args) {
                            // 章加载/setup 中边缘事件是旧章状态，不翻
                            if (_chapterLoading) return;
                            final dir = args.isEmpty
                                ? 1
                                : int.tryParse(args.first.toString()) ??
                                    1;
                            if (dir > 0 && _chapter < _total - 1) {
                              _loadChapter(_chapter + 1);
                            } else if (dir < 0 && _chapter > 0) {
                              _loadChapter(_chapter - 1, ratio: 1);
                            }
                          },
                        )
                        ..addJavaScriptHandler(
                          handlerName: 'cmLink',
                          callback: (args) {
                            if (args.isEmpty) return;
                            _onLink(
                              args.first.toString(),
                              args.length > 1
                                  ? args[1].toString()
                                  : '',
                            );
                          },
                        )
                        ..addJavaScriptHandler(
                          handlerName: 'cmImage',
                          callback: (args) {
                            if (args.isEmpty || !mounted) return;
                            unawaited(showReaderImageViewer(
                                context, args.first.toString()));
                          },
                        );
                      },
                      onLoadStop: (controller, url) async {
                        // 加载标记等 CSS/划线/分页 setup 全做完才清：
                        // 旧版一进 onLoadStop 就清，自动翻页/边缘
                        // 翻章在 setup 期拿旧章分页状态误判跳章。
                        // seq 防旧章回调误清新章的标记
                        final seq = _chapterLoadSeq;
                        await _applyCss(setup: false);
                        if (seq != _chapterLoadSeq) return;
                        await _applyExtrasJs();
                        if (seq != _chapterLoadSeq) return;
                        await controller.evaluateJavascript(source: '''
                          (function(){
                            if(window.__cmHooked) return;
                            window.__cmHooked=true;
                            document.addEventListener('selectionchange',function(){
                              var t=window.getSelection().toString();
                              window.flutter_inappwebview.callHandler('cmSelection',t);
                            });
                            var ticking=false;
                            window.addEventListener('scroll',function(){
                              if(window.__cmPaged) return;
                              if(ticking) return; ticking=true;
                              setTimeout(function(){
                                ticking=false;
                                var h=document.documentElement;
                                var max=h.scrollHeight-h.clientHeight;
                                var r=max>0?(h.scrollTop/max):0;
                                window.flutter_inappwebview.callHandler('cmScroll',r.toFixed(4));
                              },250);
                            });
                            var sx=0,sy=0,st=0;
                            document.addEventListener('touchstart',function(e){
                              sx=e.touches[0].clientX;sy=e.touches[0].clientY;st=Date.now();
                            },{passive:true});
                            document.addEventListener('click',function(e){
                              if(!window.__cmPaged && e.target &&
                                 e.target.tagName==='IMG' && e.target.src){
                                window.flutter_inappwebview.callHandler(
                                    'cmImage', e.target.src);
                              }
                            });
                            document.addEventListener('touchend',function(e){
                              if(window.__cmPaged) return;
                              var t=e.changedTouches[0];
                              if(Date.now()-st<400 &&
                                 Math.abs(t.clientX-sx)<24 &&
                                 Math.abs(t.clientY-sy)<24 &&
                                 !window.getSelection().toString() &&
                                 !(e.target && e.target.tagName==='IMG') &&
                                 !(e.target && e.target.closest &&
                                   e.target.closest('a'))){
                                window.flutter_inappwebview.callHandler(
                                    'cmTap',
                                    (t.clientX/window.innerWidth).toFixed(3));
                              }
                            },{passive:true});
                          })();
                        ''');
                        await _setupPager();
                        if (seq != _chapterLoadSeq) return;
                        if (!_paged && _pendingAnchor.isNotEmpty) {
                          await controller.evaluateJavascript(
                            source: 'window.__cmGotoAnchor && '
                                'window.__cmGotoAnchor('
                                '${jsonEncode(_pendingAnchor)});',
                          );
                          _pendingAnchor = '';
                        } else if (!_paged && _ratio > 0.01) {
                          await controller.evaluateJavascript(source: '''
                            (function(){
                              var h=document.documentElement;
                              h.scrollTop=
                                  (h.scrollHeight-h.clientHeight)*$_ratio;
                            })();
                          ''');
                        }
                        if (seq == _chapterLoadSeq) {
                          _chapterLoading = false;
                          _chapterLoadTimer?.cancel();
                        }
                      },
                      shouldOverrideUrlLoading: (controller, action) async {
                        final url = action.request.url?.toString() ?? '';
                        // 章内锚点/本地文件放行，外链不跳出阅读
                        if (url.startsWith('file://')) {
                          return iaw.NavigationActionPolicy.ALLOW;
                        }
                        return iaw.NavigationActionPolicy.CANCEL;
                      },
                    ),
            ),
          ),
          if (_settings.dimLevel > 0)
            Positioned.fill(
              child: IgnorePointer(
                child: ColoredBox(
                  color:
                      Colors.black.withValues(alpha: _settings.dimLevel),
                ),
              ),
            ),
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: IgnorePointer(
              ignoring: !_chrome,
              child: AnimatedSlide(
                offset: _chrome ? Offset.zero : const Offset(0, -1),
                duration: const Duration(milliseconds: 180),
                curve: Curves.easeOut,
                child: AnimatedOpacity(
                  opacity: _chrome ? 1 : 0,
                  duration: const Duration(milliseconds: 180),
                  child: Material(
                    color: palette.background.withValues(alpha: 0.95),
                    child: SafeArea(
                      bottom: false,
                      child: SizedBox(height: 48, child: Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.arrow_back),
                      onPressed: Get.back,
                    ),
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(item.vodName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  fontSize: 14, fontWeight: FontWeight.w600)),
                          Text(chapterTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: 12, color: palette.subText)),
                        ],
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.search_outlined),
                      tooltip: '全书搜索',
                      onPressed: _showBookSearch,
                    ),
                    IconButton(
                      icon: const Icon(Icons.bookmark_add_outlined),
                      tooltip: '加书签',
                      onPressed: () => unawaited(_addBookmark()),
                    ),
                    IconButton(
                      icon: const Icon(Icons.sticky_note_2_outlined),
                      tooltip: '划线笔记',
                      onPressed: _showAnnotations,
                    ),
                  ],
                ),),
                    ),
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            bottom: 0,
            left: 0,
            right: 0,
            child: IgnorePointer(
              ignoring: !_chrome,
              child: AnimatedSlide(
                offset: _chrome ? Offset.zero : const Offset(0, 1),
                duration: const Duration(milliseconds: 180),
                curve: Curves.easeOut,
                child: AnimatedOpacity(
                  opacity: _chrome ? 1 : 0,
                  duration: const Duration(milliseconds: 180),
                  child: Material(
                color: AppColors.bgSurface.withValues(alpha: 0.95),
                child: SafeArea(
                  top: false,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(left: 16),
                            child: Text(
                              '${(_dragChapter ?? _chapter) + 1}/$_total',
                              style: TextStyle(
                                  fontSize: 12, color: AppColors.text2),
                            ),
                          ),
                          Expanded(
                            child: Slider(
                              value: _total <= 1
                                  ? 0
                                  : (_dragChapter ?? _chapter) /
                                      (_total - 1),
                              // 拖动只更新显示，松手才跳章
                              onChanged: _total <= 1
                                  ? null
                                  : (v) => setState(() =>
                                      _dragChapter =
                                          (v * (_total - 1)).round()),
                              onChangeEnd: _total <= 1
                                  ? null
                                  : (v) {
                                      final target =
                                          (v * (_total - 1)).round();
                                      setState(
                                          () => _dragChapter = null);
                                      if (target != _chapter) {
                                        _loadChapter(target);
                                      }
                                    },
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.only(right: 16),
                            child: Text(
                              '${(_ratio * 100).round()}%',
                              style: TextStyle(
                                  fontSize: 12, color: AppColors.text2),
                            ),
                          ),
                        ],
                      ),
                      Row(
                    mainAxisAlignment: MainAxisAlignment.spaceAround,
                    children: [
                      _barButton(Icons.list_alt_outlined, '目录',
                          () => unawaited(_showToc())),
                      _barButton(
                          Icons.chevron_left,
                          '上一章',
                          _chapter > 0
                              ? () => _loadChapter(_chapter - 1)
                              : null),
                      _barButton(
                          Icons.chevron_right,
                          '下一章',
                          _chapter < _total - 1
                              ? () => _loadChapter(_chapter + 1)
                              : null),
                      _barButton(Icons.text_fields_outlined, '字体',
                          () => unawaited(_showFontPicker())),
                      _barButton(
                          _ttsPlaying
                              ? Icons.stop_circle_outlined
                              : Icons.headphones_outlined,
                          _ttsPlaying ? '停止' : '听书',
                          () => unawaited(_toggleTts())),
                      _barButton(Icons.tune_outlined, '设置',
                          () => unawaited(_showSettings())),
                      ],
                      ),
                    ],
                  ),
                ),
                ),
              ),
            ),
            ),
          ),
          if (_selection.trim().isNotEmpty)
            Positioned(
              left: 0,
              right: 0,
              bottom: _chrome ? 118 : 24,
              child: SelectionActionBar(
                selection: _selection,
                onHighlight: () => unawaited(_highlightSelection()),
                onNote: () => unawaited(_noteSelection()),
                onLookup: () => unawaited(_lookup()),
                onCopy: () async {
                  await Clipboard.setData(
                      ClipboardData(text: _selection.trim()));
                  SmartDialog.showToast('已复制');
                },
              ),
            ),
          Positioned(
            left: 14,
            right: 14,
            bottom: 8,
            child: AnimatedOpacity(
              opacity: _chrome ? 0 : 1,
              duration: const Duration(milliseconds: 180),
              child: IgnorePointer(
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        chapterTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 11, color: palette.subText),
                      ),
                    ),
                    Text(
                      _paged
                          ? '$_page/$_pageTotal 页 · '
                              '${(_ratio * 100).round()}%'
                          : '${(_ratio * 100).round()}%',
                      style:
                          TextStyle(fontSize: 11, color: palette.subText),
                    ),
                    const SizedBox(width: 10),
                    Text(
                      '${DateTime.now().hour.toString().padLeft(2, '0')}:'
                      '${DateTime.now().minute.toString().padLeft(2, '0')}'
                      '${_batteryLevel >= 0 ? ' · $_batteryLevel%' : ''}',
                      style:
                          TextStyle(fontSize: 11, color: palette.subText),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _barButton(IconData icon, String label, VoidCallback? onTap) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon,
                size: 22,
                color: onTap == null ? AppColors.text3 : AppColors.text1),
            Text(label,
                style: TextStyle(
                    fontSize: 11,
                    color:
                        onTap == null ? AppColors.text3 : AppColors.text2)),
          ],
        ),
      ),
    );
  }
}
