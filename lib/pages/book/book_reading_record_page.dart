import 'package:ds_player/common/widgets/instant_route.dart';
import 'package:ds_player/pages/book/book_theme.dart';
import 'package:ds_player/pages/reader/novel_reader_page.dart';
import 'package:ds_player/pages/reader/original_reader_page.dart';
import 'package:ds_player/pages/reader/pdf_reader_page.dart';
import 'package:ds_player/pages/reader/reader_controller.dart';
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 阅读记录页（xu 2026-12-15：从书籍设置挪到书架筛选行下边
/// 一行入口，点进来是这个页面）：书架里读过的书（非纯在线
/// 条目）按入架时间倒序，点一本直接续读。
class BookReadingRecordPage extends StatelessWidget {
  const BookReadingRecordPage({super.key});

  void _openBook(NovelShelfItem item) {
    if (item.format == 'pdf') {
      goInstant(() => PdfReaderPage(item: item));
      return;
    }
    if ((item.format == 'epub' ||
            item.format == 'mobi' ||
            item.format == 'azw3') &&
        (NovelDownloadService.hasOriginal(item.key) ||
            item.localPath.isNotEmpty)) {
      goInstant(() => OriginalReaderPage(item: item));
      return;
    }
    if (!Get.isRegistered<ReaderController>()) {
      Get.put(ReaderController());
    }
    Get.find<ReaderController>().enterOffline(item);
    goInstant<void>(() => const NovelReaderPage(), name: Routes.reader);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: BookTheme.scaffoldColor,
      appBar: AppBar(toolbarHeight: 48, title: const Text('阅读记录')),
      body: Obx(() {
        final items = NovelDownloadService.to.items.values
            .where((e) => e.kind != ShelfKind.online)
            .toList()
          ..sort((a, b) {
            final t = b.lastReadAt.compareTo(a.lastReadAt);
            return t != 0 ? t : b.shelfTime.compareTo(a.shelfTime);
          });
        if (items.isEmpty) {
          return Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
              '书架里还没有书，去搜索或发现里找一本',
              style: TextStyle(color: BookTheme.text3),
            ),
          );
        }
        return ListView.separated(
          itemCount: items.length,
          separatorBuilder: (_, _) => const Divider(height: 1, indent: 56),
          itemBuilder: (_, i) {
            final item = items[i];
            return ListTile(
              leading: const Icon(Icons.menu_book_outlined),
              title: Text(
                item.vodName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                item.chapterTotal == 0
                    ? item.author
                    : '读到 ${item.lastReadChapter + 1}/${item.chapterTotal} '
                          '${item.format == 'pdf' ? '页' : '章'}'
                          '${item.format == 'pdf' ? '' : ' · 本章${(item.lastReadRatio * 100).clamp(0, 100).toStringAsFixed(0)}%'}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              onTap: () => _openBook(item),
            );
          },
        );
      }),
    );
  }
}
