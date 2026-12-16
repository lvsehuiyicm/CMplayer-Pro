import 'dart:async' show unawaited;

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/common/widgets/instant_route.dart';
import 'package:ds_player/pages/book/book_theme.dart';
import 'package:ds_player/pages/reader/novel_reader_page.dart';
import 'package:ds_player/router/app_pages.dart' show Routes;

import 'package:ds_player/pages/book/book_cover_page.dart';
import 'package:ds_player/pages/book/book_widgets.dart';
import 'package:ds_player/pages/reader/reader_controller.dart';
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/services/book/book_cover_service.dart';
import 'package:ds_player/services/book/legado_book_service.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 书籍详情：信息 + 目录，加入书架/开始阅读/换源。
class BookInfoPage extends StatefulWidget {
  const BookInfoPage({super.key, required this.book, this.switchFrom});

  final LegadoBook book;

  /// 非空 = 从书架换源进来，选中后承接进度替换旧条目
  final NovelShelfItem? switchFrom;

  @override
  State<BookInfoPage> createState() => _BookInfoPageState();
}

class _BookInfoPageState extends State<BookInfoPage> {
  final _loading = true.obs;
  final _error = ''.obs;
  final _chapters = RxList<LegadoChapter>();
  NovelShelfItem? _shelfItem;

  LegadoBook get book => widget.book;

  Widget _badge(String label) => Container(
        margin: const EdgeInsets.only(left: 6),
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
        decoration: BoxDecoration(
          border: Border.all(color: BookTheme.text3),
          borderRadius: BorderRadius.circular(4),
        ),
        child: Text(label,
            style: TextStyle(fontSize: 10, color: BookTheme.text3)),
      );

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    _loading.value = true;
    _error.value = '';
    try {
      await LegadoBookService.fetchInfo(book);
      if (book.coverUrl.isEmpty) {
        // 无封面联网补一张（已导入书源搜同名书），找不到留书脊
        unawaited(BookCoverService.fillBookCover(book).then((url) {
          if (url.isNotEmpty && mounted) setState(() {});
        }));
      }
      final chapters = await LegadoBookService.fetchToc(book);
      _chapters.assignAll(chapters);
      _shelfItem =
          NovelDownloadService.to.items[LegadoBookService.shelfKeyOf(book)];
    } catch (e) {
      _error.value = '$e';
    } finally {
      _loading.value = false;
    }
  }

  Future<NovelShelfItem?> _ensureShelf() async {
    if (_chapters.isEmpty) return null;
    if (widget.switchFrom != null) {
      final item =
          await LegadoBookService.switchSource(widget.switchFrom!, book);
      SmartDialog.showToast('已换源到「${book.sourceName}」');
      return item;
    }
    final item = await LegadoBookService.addToShelf(book, _chapters);
    _shelfItem = item;
    return item;
  }

  Future<void> _openReader(int chapter) async {
    final item = await _ensureShelf();
    if (item == null || !mounted) return;
    NovelDownloadService.to.updateReadProgress(item.key, chapter, 0);
    final fresh = NovelDownloadService.to.items[item.key] ?? item;
    if (!Get.isRegistered<ReaderController>()) {
      Get.put(ReaderController());
    }
    Get.find<ReaderController>().enterOffline(fresh);
    await goInstant<void>(
      () => const NovelReaderPage(),
      name: Routes.reader,
    );
  }

  Future<void> _addShelf() async {
    final item = await _ensureShelf();
    if (item != null) {
      SmartDialog.showToast(
          widget.switchFrom != null ? '换源完成' : '已加入书架');
      setState(() {});
    }
  }

  /// canReName 透传：源允许改名时详情页可改，书架条目同步。
  Future<void> _rename() async {
    final controller = TextEditingController(text: book.name);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('修改书名'),
        content: ClearableTextField(
          controller: controller,
          autofocus: true,
          onSubmitted: (v) => Get.back<String>(result: v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Get.back<String>(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () =>
                Get.back<String>(result: controller.text.trim()),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    if (name == null || name.isEmpty || name == book.name) return;
    book.name = name;
    final item = _shelfItem;
    if (item != null) {
      final renamed = NovelShelfItem.fromJson(
        item.toJson()..['vodName'] = name,
      );
      NovelDownloadService.to.upsertShelfItem(renamed);
      _shelfItem = renamed;
    }
    if (mounted) setState(() {});
  }

  void _switchSource() {
    final item = _shelfItem ?? widget.switchFrom;
    if (item == null) {
      SmartDialog.showToast('先加入书架再换源');
      return;
    }
    goInstant(() => SwitchSourcePage(item: item));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: BookTheme.scaffoldColor,
      appBar: AppBar(
        title: const Text('书籍详情'),
        actions: [
          IconButton(
            icon: const Icon(Icons.image_outlined),
            tooltip: '换封面',
            onPressed: () => goInstant(() => BookCoverPage(
                  name: book.name,
                  author: book.author,
                  onPick: (c) async {
                    final got = await BookCoverService.download(c.coverUrl);
                    if (got == null) return false;
                    book.coverUrl = c.coverUrl;
                    final item = _shelfItem;
                    if (item != null) {
                      await BookCoverService.applyToShelf(item, c);
                    }
                    if (mounted) setState(() {});
                    return true;
                  },
                )),
          ),
          IconButton(
            icon: const Icon(Icons.swap_horiz),
            tooltip: '换源',
            onPressed: _switchSource,
          ),
        ],
      ),
      body: Obx(() {
        final loading = _loading.value;
        final error = _error.value;
        final chapters = List.of(_chapters);
        if (loading) {
          return const Center(child: CircularProgressIndicator());
        }
        if (error.isNotEmpty && chapters.isEmpty) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(error,
                      textAlign: TextAlign.center,
                      style: TextStyle(color: BookTheme.text2)),
                  const SizedBox(height: 16),
                  FilledButton(onPressed: _load, child: const Text('重试')),
                ],
              ),
            ),
          );
        }
        return ListView(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: SizedBox(
                      width: 84,
                      height: 114,
                      child: BookCover(
                        coverUrl: book.coverUrl,
                        title: book.name,
                      ),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(book.name,
                                  style: TextStyle(
                                      fontSize: 19,
                                      fontWeight: FontWeight.w600,
                                      color: BookTheme.text1)),
                            ),
                            if (book.canReName)
                              IconButton(
                                icon: const Icon(Icons.edit_outlined,
                                    size: 18),
                                tooltip: '修改书名',
                                visualDensity: VisualDensity.compact,
                                onPressed: _rename,
                              ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          [
                            if (book.author.isNotEmpty) book.author,
                            book.sourceName,
                          ].join(' · '),
                          style:
                              TextStyle(fontSize: 13, color: BookTheme.text3),
                        ),
                        if (book.kind.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text(book.kind,
                              style: TextStyle(
                                  fontSize: 12, color: BookTheme.text3)),
                        ],
                        if (book.lastChapter.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text('最新：${book.lastChapter}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: 12, color: BookTheme.text3)),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
            if (book.intro.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Text(
                  book.intro,
                  maxLines: 6,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 13, height: 1.5, color: BookTheme.text2),
                ),
              ),
            // downloadUrls 透传：文件类源下载地址，点按复制
            if (book.downloadUrls.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('下载地址',
                        style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: BookTheme.text1)),
                    for (final url in book.downloadUrls)
                      InkWell(
                        onTap: () async {
                          await Clipboard.setData(
                              ClipboardData(text: url));
                          SmartDialog.showToast('已复制下载地址');
                        },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 3),
                          child: Text(url,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: 12, color: BookTheme.text3)),
                        ),
                      ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: Row(
                children: [
                  Expanded(
                    child: FilledButton(
                      onPressed: chapters.isEmpty
                          ? null
                          : () => _openReader(
                                (_shelfItem?.lastReadChapter ?? 0)
                                    .clamp(0, chapters.length - 1),
                              ),
                      child: Text(_shelfItem == null ? '开始阅读' : '继续阅读'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: OutlinedButton(
                      onPressed: chapters.isEmpty ? null : _addShelf,
                      child: Text(widget.switchFrom != null
                          ? '换到这个源'
                          : (_shelfItem == null ? '加入书架' : '已在书架')),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
              child: Text('目录 · 共 ${chapters.length} 章',
                  style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: BookTheme.text1)),
            ),
            for (var i = 0; i < chapters.length; i++)
              ListTile(
                dense: true,
                title: Row(
                  children: [
                    Flexible(
                      child: Text(
                        chapters[i].title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          color: chapters[i].isVolume
                              ? BookTheme.text3
                              : BookTheme.text1,
                          fontWeight: chapters[i].isVolume
                              ? FontWeight.w600
                              : FontWeight.w400,
                        ),
                      ),
                    ),
                    // isVip/isPay 徽标透传
                    if (chapters[i].isVip) _badge('VIP'),
                    if (chapters[i].isPay) _badge('付费'),
                  ],
                ),
                subtitle: chapters[i].updateTime.isEmpty
                    ? null
                    : Text(chapters[i].updateTime,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 11, color: BookTheme.text3)),
                onTap: chapters[i].isVolume ? null : () => _openReader(i),
              ),
            const SizedBox(height: 24),
          ],
        );
      }),
    );
  }
}

/// 换源候选页：其它源同名书逐批出现，点选进详情确认。
class SwitchSourcePage extends StatefulWidget {
  const SwitchSourcePage({super.key, required this.item});

  final NovelShelfItem item;

  @override
  State<SwitchSourcePage> createState() => _SwitchSourcePageState();
}

class _SwitchSourcePageState extends State<SwitchSourcePage> {
  final _results = RxList<LegadoBook>();
  final _searching = true.obs;
  bool _cancelled = false;

  @override
  void initState() {
    super.initState();
    unawaited(_run());
  }

  @override
  void dispose() {
    _cancelled = true;
    super.dispose();
  }

  Future<void> _run() async {
    try {
      await LegadoBookService.switchCandidates(
        widget.item,
        isCancelled: () => _cancelled,
        onBatch: (books) {
          _results..addAll(books)..refresh();
        },
      );
    } catch (_) {}
    _searching.value = false;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: BookTheme.scaffoldColor,
      appBar: AppBar(title: Text('换源 · ${widget.item.vodName}')),
      body: Obx(() {
        final searching = _searching.value;
        final results = List.of(_results);
        if (results.isEmpty) {
          return Center(
            child: searching
                ? const CircularProgressIndicator()
                : Text('其它书源没找到这本书',
                    style: TextStyle(color: BookTheme.text3)),
          );
        }
        return Column(
          children: [
            if (searching) const LinearProgressIndicator(),
            Expanded(
              child: ListView.builder(
                itemCount: results.length,
                itemBuilder: (_, i) => ListTile(
                  title: Text(results[i].name,
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text(
                    [results[i].author, results[i].sourceName]
                        .where((s) => s.isNotEmpty)
                        .join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onTap: () => goInstant(
                    () => BookInfoPage(
                      book: results[i],
                      switchFrom: widget.item,
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      }),
    );
  }
}
