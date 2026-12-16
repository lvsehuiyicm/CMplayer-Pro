import 'dart:async' show Timer, unawaited;
import 'dart:convert' show latin1;
import 'dart:io' show File;

import 'package:ds_player/pages/reader/widgets/reader_extras_sheet.dart';
import 'package:ds_player/services/book/reader_extras_service.dart';
import 'package:ds_player/services/book/reader_tts_service.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:ds_player/utils/app_colors.dart';

import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdfx/pdfx.dart';

/// PDF 阅读页（Pro 本地导入）：pdfx 逐页渲染（扫描版 PDF 即图片页，
/// 同样可读），左右滑动翻页 + 双指缩放，顶栏页码指示，进度
/// （当前页/总页数）落书架条目，下次打开续读到上次页。
class PdfReaderPage extends StatefulWidget {
  const PdfReaderPage({super.key, required this.item});

  final NovelShelfItem item;

  @override
  State<PdfReaderPage> createState() => _PdfReaderPageState();
}

class _PdfReaderPageState extends State<PdfReaderPage> {
  PdfControllerPinch? _controller;
  int _page = 1; // 1 起
  int _totalPages = 0;
  String _error = '';

  /// PDF 书签目录（尽力解析 /Outlines；压缩对象流的 PDF 解析不到，
  /// 目录里只剩跳页——如实不装有）
  List<({String title, int page})> _outline = const [];
  Timer? _autoTimer;
  int? _dragPage;
  bool _autoPage = false;
  double _autoSpeed = 50;

  @override
  void initState() {
    super.initState();
    // PDF 无听书控制条：停掉小说听书残留
    unawaited(ReaderTtsService.instance.stop());
    _page = widget.item.lastReadChapter + 1;
    _totalPages = widget.item.chapterTotal;
    unawaited(_open());
  }

  Future<void> _open() async {
    final path = NovelDownloadService.pdfFilePath(widget.item.key);
    if (!File(path).existsSync()) {
      setState(() => _error = 'PDF 文件不见了，请删除后重新导入');
      return;
    }
    try {
      final document = await PdfDocument.openFile(path);
      if (!mounted) {
        await document.close();
        return;
      }
      final total = document.pagesCount;
      final startPage = _page.clamp(1, total < 1 ? 1 : total);
      setState(() {
        _totalPages = total;
        _page = startPage;
        _controller = PdfControllerPinch(
          document: Future.value(document),
          initialPage: startPage,
        );
      });
      NovelDownloadService.to
          .updatePdfProgress(widget.item.key, startPage - 1, total);
      unawaited(_loadOutline(path, total));
    } catch (e) {
      if (mounted) setState(() => _error = 'PDF 打开失败：$e');
    }
  }

  @override
  void dispose() {
    _autoTimer?.cancel();
    _controller?.dispose();
    super.dispose();
  }

  /// 尽力解析 PDF 书签：未压缩对象里的 /Title + /Dest 页引用，
  /// 页引用按 /Type /Page 对象出现顺序映射页码
  Future<void> _loadOutline(String path, int total) async {
    try {
      final bytes = await File(path).readAsBytes();
      final text = latin1.decode(bytes, allowInvalid: true);
      if (!text.contains('/Outlines') && !text.contains('/Title')) return;
      final pageRefs = <String, int>{};
      var pageIndex = 0;
      for (final m in RegExp(r'(\d+)\s+\d+\s+obj\b[^>]*?/Type\s*/Page\b(?!s)',
              dotAll: true)
          .allMatches(text)) {
        pageRefs[m.group(1)!] = pageIndex++;
      }
      if (pageRefs.isEmpty) return;
      final entries = <({String title, int page})>[];
      final titleRe = RegExp(
          r'/Title\s*(?:\(([^)]*)\)|<([0-9A-Fa-f\s]+)>)[^>]*?/(?:Dest\s*\[\s*(\d+)\s+\d+\s+R|A\s*<<[^>]*?/D\s*\[\s*(\d+)\s+\d+\s+R)',
          dotAll: true);
      for (final m in titleRe.allMatches(text)) {
        var title = m.group(1) ?? '';
        if (title.isEmpty && m.group(2) != null) {
          title = _decodePdfHexTitle(m.group(2)!);
        }
        final ref = m.group(3) ?? m.group(4) ?? '';
        final page = pageRefs[ref];
        if (title.trim().isEmpty || page == null) continue;
        if (page < 0 || page >= total) continue;
        entries.add((title: title.trim(), page: page + 1));
        if (entries.length >= 500) break;
      }
      if (mounted && entries.isNotEmpty) {
        setState(() => _outline = entries);
      }
    } catch (_) {}
  }

  String _decodePdfHexTitle(String hex) {
    final clean = hex.replaceAll(RegExp(r'\s'), '');
    final bytes = <int>[];
    for (var i = 0; i + 1 < clean.length; i += 2) {
      bytes.add(int.tryParse(clean.substring(i, i + 2), radix: 16) ?? 0);
    }
    // UTF-16BE（FEFF 头）常见于中文书签
    if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
      final units = <int>[];
      for (var i = 2; i + 1 < bytes.length; i += 2) {
        units.add((bytes[i] << 8) | bytes[i + 1]);
      }
      return String.fromCharCodes(units);
    }
    return latin1.decode(bytes, allowInvalid: true);
  }

  Future<void> _showTocAndJump(PdfControllerPinch controller) async {
    final pageController = TextEditingController();
    final searchController = TextEditingController();
    var query = '';
    await showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => StatefulBuilder(
        builder: (_, setSheetState) => SafeArea(
        child: SizedBox(
          height: MediaQuery.sizeOf(sheetContext).height * 0.75,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: pageController,
                        keyboardType: TextInputType.number,
                        decoration: InputDecoration(
                          hintText: '跳到第几页（共 $_totalPages 页）',
                          isDense: true,
                        ),
                      ),
                    ),
                    TextButton(
                      onPressed: () {
                        final target =
                            int.tryParse(pageController.text.trim());
                        Navigator.of(sheetContext).pop();
                        if (target != null && _totalPages > 0) {
                          unawaited(controller.animateToPage(
                            pageNumber: target.clamp(1, _totalPages),
                            duration: const Duration(milliseconds: 250),
                            curve: Curves.easeOut,
                          ));
                        }
                      },
                      child: const Text('跳页'),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: TextField(
                  controller: searchController,
                  decoration: const InputDecoration(
                    hintText: '搜目录标题…',
                    isDense: true,
                  ),
                  onChanged: (v) => setSheetState(() => query = v.trim()),
                ),
              ),
              Expanded(
                child: _outline.isEmpty
                    ? const Center(
                        child: Text('这本 PDF 没有可读的书签目录，可用上方跳页'))
                    : ListView.builder(
                        itemCount: _outline
                            .where((e) =>
                                query.isEmpty || e.title.contains(query))
                            .length,
                        itemBuilder: (_, i) {
                          final e = _outline
                              .where((e) =>
                                  query.isEmpty || e.title.contains(query))
                              .elementAt(i);
                          return ListTile(
                            dense: true,
                            title: Text(e.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis),
                            trailing: Text('第 ${e.page} 页'),
                            onTap: () {
                              Navigator.of(sheetContext).pop();
                              unawaited(controller.animateToPage(
                                pageNumber: e.page,
                                duration:
                                    const Duration(milliseconds: 250),
                                curve: Curves.easeOut,
                              ));
                            },
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
        ),
      ),
    );
    pageController.dispose();
    searchController.dispose();
  }

  void _syncAutoPage() {
    _autoTimer?.cancel();
    _autoTimer = null;
    if (!_autoPage) return;
    final seconds = (14 - _autoSpeed / 10).clamp(3.0, 14.0);
    _autoTimer = Timer.periodic(
      Duration(milliseconds: (seconds * 1000).round()),
      (_) {
        final controller = _controller;
        if (controller == null) return;
        if (_page >= _totalPages) {
          setState(() => _autoPage = false);
          _syncAutoPage();
          SmartDialog.showToast('已是最后一页');
          return;
        }
        unawaited(controller.nextPage(
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        ));
      },
    );
  }

  Future<void> _addBookmark() async {
    final added =
        await NovelDownloadService.addBookmark(widget.item.key, {
      'chapter': _page - 1,
      'ratio': 0,
      'label': '第 $_page 页',
      'time': DateTime.now().millisecondsSinceEpoch,
    });
    SmartDialog.showToast(added ? '书签已添加' : '这一页已有书签');
  }

  Future<void> _addNote() async {
    final note = await showNoteInputDialog(context);
    if (note == null || note.isEmpty) return;
    await ReaderExtras.addAnnotation(widget.item.key,
        chapter: _page - 1, quote: '第 $_page 页', note: note);
    SmartDialog.showToast('笔记已保存');
  }

  void _showNotes() {
    unawaited(showAnnotationsSheet(
      context,
      bookKey: widget.item.key,
      bookTitle: widget.item.vodName,
      chapterTitles: [
        for (var i = 0; i < _totalPages; i++) '第 ${i + 1} 页',
      ],
      onJump: (chapter, quote) {
        final controller = _controller;
        if (controller == null) return;
        unawaited(controller.animateToPage(
          pageNumber: (chapter + 1).clamp(1, _totalPages),
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        ));
      },
    ));
  }

  Future<void> _showSettings() async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => StatefulBuilder(
        builder: (_, setSheetState) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('自动翻页'),
                  value: _autoPage,
                  onChanged: (v) {
                    setState(() => _autoPage = v);
                    setSheetState(() {});
                    _syncAutoPage();
                  },
                ),
                Row(
                  children: [
                    const SizedBox(width: 72, child: Text('翻页速度')),
                    Expanded(
                      child: Slider(
                        value: _autoSpeed,
                        min: 1,
                        max: 100,
                        onChanged: (v) {
                          setState(() => _autoSpeed = v);
                          setSheetState(() {});
                          _syncAutoPage();
                        },
                      ),
                    ),
                    SizedBox(
                        width: 36, child: Text(_autoSpeed.round().toString())),
                  ],
                ),
                const Text(
                  'PDF 是原版页面：划线/繁转简/净化/双页不适用于 PDF，'
                  '双指缩放看图，书签笔记按页保存。',
                  style: TextStyle(fontSize: 12),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _onPageChanged(int page) {
    setState(() => _page = page);
    NovelDownloadService.to
        .updatePdfProgress(widget.item.key, page - 1, _totalPages);
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 48,
        titleSpacing: 0,
        leading: IconButton(
            style: IconButton.styleFrom(
                minimumSize: const Size(40, 48),
                padding: EdgeInsets.zero),
          icon: const Icon(Icons.arrow_back),
          onPressed: Get.back,
        ),
        title: Text(
          widget.item.vodName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 15),
        ),
        actions: [
          IconButton(
            style: IconButton.styleFrom(
                minimumSize: const Size(40, 48),
                padding: EdgeInsets.zero),
            icon: const Icon(Icons.bookmark_add_outlined),
            tooltip: '加书签',
            onPressed: () => unawaited(_addBookmark()),
          ),
          IconButton(
            style: IconButton.styleFrom(
                minimumSize: const Size(40, 48),
                padding: EdgeInsets.zero),
            icon: const Icon(Icons.bookmarks_outlined),
            tooltip: '书签列表',
            onPressed: () => unawaited(showBookmarksSheet(
              context,
              bookKey: widget.item.key,
              unit: '页',
              onJump: (chapter, ratio) {
                final c = _controller;
                if (c == null || _totalPages <= 0) return;
                unawaited(c.animateToPage(
                  pageNumber: (chapter + 1).clamp(1, _totalPages),
                  duration: const Duration(milliseconds: 250),
                  curve: Curves.easeOut,
                ));
              },
            )),
          ),
          IconButton(
            style: IconButton.styleFrom(
                minimumSize: const Size(40, 48),
                padding: EdgeInsets.zero),
            icon: const Icon(Icons.note_add_outlined),
            tooltip: '写笔记',
            onPressed: () => unawaited(_addNote()),
          ),
          IconButton(
            style: IconButton.styleFrom(
                minimumSize: const Size(40, 48),
                padding: EdgeInsets.zero),
            icon: const Icon(Icons.sticky_note_2_outlined),
            tooltip: '笔记列表',
            onPressed: _showNotes,
          ),
          IconButton(
            style: IconButton.styleFrom(
                minimumSize: const Size(40, 48),
                padding: EdgeInsets.zero),
            icon: const Icon(Icons.tune_outlined),
            tooltip: '设置',
            onPressed: () => unawaited(_showSettings()),
          ),
          if (_controller != null)
            IconButton(
            style: IconButton.styleFrom(
                minimumSize: const Size(40, 48),
                padding: EdgeInsets.zero),
              icon: const Icon(Icons.list_alt_outlined),
              tooltip: '目录 / 跳页',
              onPressed: () =>
                  unawaited(_showTocAndJump(_controller!)),
            ),
          if (_totalPages > 0 &&
              MediaQuery.sizeOf(context).width >= 430)
            Center(
              child: Padding(
                padding: const EdgeInsets.only(right: 16),
                child: Text(
                  '$_page / $_totalPages 页',
                  style: TextStyle(fontSize: 13, color: AppColors.text2),
                ),
              ),
            ),
        ],
      ),
      body: _error.isNotEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  _error,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 14, color: AppColors.text2),
                ),
              ),
            )
          : controller == null
              ? const Center(child: CircularProgressIndicator())
              : Column(
                  children: [
                    Expanded(
                      child: PdfViewPinch(
                        controller: controller,
                        onPageChanged: _onPageChanged,
                      ),
                    ),
                    _pageBar(controller),
                  ],
                ),
    );
  }

  Widget _pageBar(PdfControllerPinch controller) {
    return Material(
      color: AppColors.bgSurface.withValues(alpha: 0.92),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 48,
          child: Row(
            children: [
              Expanded(
                flex: 2,
                child: Slider(
                  value: _totalPages <= 1
                      ? 0
                      : ((_dragPage ?? _page) - 1) / (_totalPages - 1),
                  // 拖动只更新显示，松手才跳页（逐页 animate 会卡）
                  onChanged: _totalPages <= 1
                      ? null
                      : (v) => setState(() => _dragPage =
                          (v * (_totalPages - 1)).round() + 1),
                  onChangeEnd: _totalPages <= 1
                      ? null
                      : (v) {
                          final target =
                              (v * (_totalPages - 1)).round() + 1;
                          setState(() => _dragPage = null);
                          if (target != _page) {
                            unawaited(controller.animateToPage(
                              pageNumber: target,
                              duration: const Duration(milliseconds: 200),
                              curve: Curves.easeOut,
                            ));
                          }
                        },
                ),
              ),
              Expanded(
                child: TextButton(
                  onPressed: _page > 1
                      ? () => controller.previousPage(
                            duration: const Duration(milliseconds: 250),
                            curve: Curves.easeOut,
                          )
                      : null,
                  child: const Text('上一页', style: TextStyle(fontSize: 14)),
                ),
              ),
              Text(
                // 拖动中显示目标页（旧版恒显当前页，拖到哪看不见）
                _totalPages > 0
                    ? '第 ${_dragPage ?? _page} / $_totalPages 页'
                    : '第 ${_dragPage ?? _page} 页',
                style: TextStyle(
                  fontSize: 13,
                  color: _dragPage != null
                      ? AppColors.primary
                      : AppColors.text2,
                  fontWeight:
                      _dragPage != null ? FontWeight.w600 : null,
                ),
              ),
              Expanded(
                child: TextButton(
                  onPressed: _totalPages == 0 || _page < _totalPages
                      ? () => controller.nextPage(
                            duration: const Duration(milliseconds: 250),
                            curve: Curves.easeOut,
                          )
                      : null,
                  child: const Text('下一页', style: TextStyle(fontSize: 14)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
