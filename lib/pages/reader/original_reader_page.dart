import 'dart:async' show Timer, unawaited;
import 'dart:convert' show jsonEncode;
import 'dart:io' show File;

import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/pages/reader/reader_controller.dart'
    show NovelReaderSettings;
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:ds_player/services/media/reader_font_service.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/reader_theme.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData, MethodChannel;
import 'package:flutter_inappwebview/flutter_inappwebview.dart' as iaw;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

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

class _OriginalReaderPageState extends State<OriginalReaderPage> {
  iaw.InAppWebViewController? _web;
  late NovelReaderSettings _settings;
  late int _chapter;
  double _ratio = 0;
  String _selection = '';
  bool _ready = false;
  bool _chrome = true;
  Timer? _saveTimer;
  final FlutterTts _tts = FlutterTts();
  bool _ttsPlaying = false;
  int _ttsGeneration = 0;

  NovelShelfItem get item => widget.item;
  int get _total => item.chapterTotal;
  List<String> get _titles => NovelDownloadService.loadChapterNames(item.key);

  @override
  void initState() {
    super.initState();
    _settings = NovelReaderSettings.fromJson(
        GStorage.setting.get(SettingBoxKey.readerNovelSettings));
    _chapter = item.lastReadChapter.clamp(0, _total < 1 ? 0 : _total - 1);
    _ratio = item.lastReadRatio;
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
    unawaited(_checkMissingFont());
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    _ttsGeneration++;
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

  static String _cssColor(Color c) =>
      '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';

  /// 注入 CSS：原版排版保留，只覆盖字号/行距/边距/底字色，
  /// 选了字体时 @font-face 指向字体库文件并全章套用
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
    return '$face'
        'html{background:${_cssColor(palette.background)} !important;}'
        'body{background:${_cssColor(palette.background)} !important;'
        'color:${_cssColor(palette.text)} !important;'
        'font-size:${_settings.fontSize}px !important;'
        'line-height:${_settings.lineHeight} !important;'
        'padding:12px ${_settings.pageMargin}px 48px !important;'
        'word-break:break-word;}'
        'p{line-height:${_settings.lineHeight} !important;}'
        'img{max-width:100% !important;height:auto !important;}'
        '$fontRule';
  }

  Future<void> _applyCss() async {
    final web = _web;
    if (web == null) return;
    await web.evaluateJavascript(source: '''
      (function(){
        var old=document.getElementById('cm-reader-css');
        if(old) old.remove();
        var st=document.createElement('style');
        st.id='cm-reader-css';
        st.textContent=${jsonEncode(_injectedCss())};
        document.head.appendChild(st);
      })();
    ''');
  }

  void _loadChapter(int index, {String anchor = '', double ratio = 0}) {
    if (index < 0 || index >= _total) return;
    setState(() {
      _chapter = index;
      _ratio = ratio;
      _selection = '';
    });
    final file = NovelDownloadService.originalChapterFile(item.key, index);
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
    _saveTimer = Timer(const Duration(milliseconds: 800), () {
      NovelDownloadService.to.updateReadProgress(item.key, _chapter, _ratio);
    });
  }

  // ===== 原书字体缺失 → 下载弹窗 =====

  /// 扫原版 CSS/章 HTML 里声明的 font-family，与字体库比对；
  /// 缺失且不是通用族时弹窗给下载入口（点下载进字体库并套用）
  Future<void> _checkMissingFont() async {
    if (_bookFont.isNotEmpty) return;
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
            final name = part.trim().replaceAll(RegExp(r'''["']'''), '');
            if (name.isNotEmpty) declared.add(name);
          }
        }
        if (declared.length > 12) break;
      }
    } catch (_) {}
    const generic = {
      'serif', 'sans-serif', 'monospace', 'cursive', 'fantasy',
      'inherit', 'initial', 'default', 'songti', 'simsun', 'fangsong',
      'kaiti', 'simkai', 'simhei', 'microsoft yahei', 'pingfang sc',
      'noto serif', 'noto sans', 'times new roman', 'georgia',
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
          '下载一款接近的字体到字体库，下载完自动套用到这本书。',
    );
  }

  // ===== 字体下载 / 选择 =====

  Future<void> _showFontDownloadSheet({
    required String title,
    required String subtitle,
  }) async {
    await showAppSheetBox<void>(
      context,
      builder: (sheetContext) => SafeArea(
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
                  return ListView(
                    shrinkWrap: true,
                    children: [
                      for (final f in ReaderFontService.fonts)
                        ListTile(
                          leading: const Icon(Icons.font_download_outlined),
                          title: Text(f.displayName),
                          subtitle: Text(
                            ReaderFontService.isDownloaded(f.family)
                                ? '已在字体库 · 点选套用'
                                : '${f.desc} · ${f.sizeLabel}',
                            style: const TextStyle(fontSize: 12),
                          ),
                          trailing: downloading == f.family
                              ? SizedBox(
                                  width: 72,
                                  child: LinearProgressIndicator(
                                      value: progress > 0 ? progress : null),
                                )
                              : Icon(
                                  ReaderFontService.isDownloaded(f.family)
                                      ? Icons.check_circle_outline
                                      : Icons.download_outlined,
                                ),
                          onTap: downloading.isNotEmpty
                              ? null
                              : () => unawaited(
                                  _downloadAndApply(f, sheetContext)),
                        ),
                    ],
                  );
                }),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                child: Text(
                  '字体下载到手机字体库（${ReaderFontService.scanDirs().first}），'
                  '以后别的书也能用。',
                  style: TextStyle(fontSize: 12, color: AppColors.text3),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _downloadAndApply(
      ReaderFontDescriptor font, BuildContext sheetContext) async {
    if (!ReaderFontService.isDownloaded(font.family)) {
      SmartDialog.showToast('正在下载${font.displayName}…');
      final err = await ReaderFontService.download(font);
      if (err != null) {
        SmartDialog.showToast(err);
        return;
      }
    }
    await NovelDownloadService.setBookFontFamily(item.key, font.family);
    if (sheetContext.mounted) Navigator.of(sheetContext).pop();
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
              _fontTile(sheetContext, '', '原版字体', '用书里自带的排版字体',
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
                    subtitle: '点一款下载，下载完自动套用到这本书。',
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
      builder: (sheetContext) => SafeArea(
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
                                      marks.removeAt(i);
                                      await NovelDownloadService
                                          .saveBookmarks(item.key, marks);
                                      if (sheetContext.mounted) {
                                        Navigator.of(sheetContext).pop();
                                      }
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
    );
  }

  Future<void> _addBookmark() async {
    final titles = _titles;
    final label = _chapter < titles.length
        ? titles[_chapter]
        : '第 ${_chapter + 1} 章';
    final marks = NovelDownloadService.loadBookmarks(item.key)
      ..add({
        'chapter': _chapter,
        'ratio': _ratio,
        'label': label,
        'time': DateTime.now().millisecondsSinceEpoch,
      });
    await NovelDownloadService.saveBookmarks(item.key, marks);
    SmartDialog.showToast('书签已添加');
  }

  // ===== 查词 / 听书 =====

  static const _dictionaryChannel = MethodChannel('dsplayer/dictionary');

  Future<void> _lookup() async {
    final text = _selection.trim();
    if (text.isEmpty) return;
    String? via;
    try {
      via = await _dictionaryChannel
          .invokeMethod<String>('lookup', {'text': text});
    } catch (_) {}
    if (via == null) {
      await Clipboard.setData(ClipboardData(text: text));
      SmartDialog.showToast('没找到词典应用，已复制选中的字');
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
      while (gen == _ttsGeneration && chapter < _total) {
        final text =
            await NovelDownloadService.readChapter(item.key, chapter) ?? '';
        final chunks = text
            .split(RegExp(r'(?<=[。！？；\n])'))
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList();
        for (final chunk in chunks) {
          if (gen != _ttsGeneration) return;
          await _tts.speak(chunk);
        }
        chapter++;
        if (chapter < _total && mounted) _loadChapter(chapter);
      }
    } catch (_) {}
    if (mounted && gen == _ttsGeneration) {
      setState(() => _ttsPlaying = false);
    }
  }

  // ===== 设置（字号/行距/边距，与纯文本阅读共用一份）=====

  void _updateSettings(NovelReaderSettings next) {
    setState(() => _settings = next);
    GStorage.setting.put(
        SettingBoxKey.readerNovelSettings, jsonEncode(next.toJson()));
    unawaited(_applyCss());
  }

  Future<void> _showSettings() async {
    await showAppSheetBox<void>(
      context,
      builder: (sheetContext) => StatefulBuilder(
        builder: (_, setSheetState) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _sliderRow('字号', _settings.fontSize, 14, 32, (v) {
                  _updateSettings(_settings.copyWith(fontSize: v));
                  setSheetState(() {});
                }),
                _sliderRow('行距', _settings.lineHeight, 1.4, 2.4, (v) {
                  _updateSettings(_settings.copyWith(lineHeight: v));
                  setSheetState(() {});
                }),
                _sliderRow('页边距', _settings.pageMargin, 8, 48, (v) {
                  _updateSettings(_settings.copyWith(pageMargin: v));
                  setSheetState(() {});
                }),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _sliderRow(String label, double value, double min, double max,
      ValueChanged<double> onChanged) {
    return Row(
      children: [
        SizedBox(width: 56, child: Text(label)),
        Expanded(
          child: Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            onChanged: onChanged,
          ),
        ),
        SizedBox(
            width: 44,
            child: Text(value.toStringAsFixed(value < 10 ? 1 : 0))),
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
      body: SafeArea(
        child: Column(
          children: [
            if (_chrome)
              SizedBox(
                height: 48,
                child: Row(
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
                      icon: const Icon(Icons.bookmark_add_outlined),
                      tooltip: '加书签',
                      onPressed: () => unawaited(_addBookmark()),
                    ),
                  ],
                ),
              ),
            Expanded(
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
                        controller.addJavaScriptHandler(
                          handlerName: 'cmSelection',
                          callback: (args) {
                            final text =
                                args.isEmpty ? '' : args.first.toString();
                            if (mounted && text != _selection) {
                              setState(() => _selection = text);
                            }
                          },
                        );
                        controller.addJavaScriptHandler(
                          handlerName: 'cmScroll',
                          callback: (args) {
                            if (args.isEmpty) return;
                            final ratio =
                                double.tryParse(args.first.toString()) ?? 0;
                            _onScrollRatio(ratio);
                          },
                        );
                        controller.addJavaScriptHandler(
                          handlerName: 'cmTap',
                          callback: (_) {
                            if (mounted) {
                              setState(() => _chrome = !_chrome);
                            }
                          },
                        );
                      },
                      onLoadStop: (controller, url) async {
                        await _applyCss();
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
                            document.addEventListener('touchend',function(e){
                              var t=e.changedTouches[0];
                              if(Date.now()-st<250 &&
                                 Math.abs(t.clientX-sx)<10 &&
                                 Math.abs(t.clientY-sy)<10 &&
                                 !window.getSelection().toString()){
                                window.flutter_inappwebview.callHandler('cmTap');
                              }
                            },{passive:true});
                          })();
                        ''');
                        if (_ratio > 0.01) {
                          await controller.evaluateJavascript(source: '''
                            (function(){
                              var h=document.documentElement;
                              h.scrollTop=(h.scrollHeight-h.clientHeight)*$_ratio;
                            })();
                          ''');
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
            if (_selection.trim().isNotEmpty)
              Material(
                color: AppColors.bgSurface,
                child: Row(
                  children: [
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.only(left: 16),
                        child: Text(
                          _selection.trim(),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13),
                        ),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () => unawaited(_lookup()),
                      icon: const Icon(Icons.menu_book_outlined, size: 18),
                      label: const Text('查词'),
                    ),
                    TextButton.icon(
                      onPressed: () async {
                        await Clipboard.setData(
                            ClipboardData(text: _selection.trim()));
                        SmartDialog.showToast('已复制');
                      },
                      icon: const Icon(Icons.copy_outlined, size: 18),
                      label: const Text('复制'),
                    ),
                  ],
                ),
              ),
            if (_chrome)
              Material(
                color: AppColors.bgSurface.withValues(alpha: 0.95),
                child: SafeArea(
                  top: false,
                  child: Row(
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
                ),
              ),
          ],
        ),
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
