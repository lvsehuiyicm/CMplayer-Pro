import 'dart:async' show unawaited;
import 'dart:convert' show latin1;
import 'dart:io' show File;

import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:ds_player/utils/app_colors.dart';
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

  @override
  void initState() {
    super.initState();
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
    await showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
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
              Expanded(
                child: _outline.isEmpty
                    ? const Center(
                        child: Text('这本 PDF 没有可读的书签目录，可用上方跳页'))
                    : ListView.builder(
                        itemCount: _outline.length,
                        itemBuilder: (_, i) {
                          final e = _outline[i];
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
    );
    pageController.dispose();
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
          if (_controller != null)
            IconButton(
              icon: const Icon(Icons.list_alt_outlined),
              tooltip: '目录 / 跳页',
              onPressed: () =>
                  unawaited(_showTocAndJump(_controller!)),
            ),
          if (_totalPages > 0)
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
                _totalPages > 0 ? '第 $_page / $_totalPages 页' : '第 $_page 页',
                style: TextStyle(fontSize: 13, color: AppColors.text2),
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
