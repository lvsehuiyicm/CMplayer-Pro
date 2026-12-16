import 'dart:async' show unawaited;

import 'package:ds_player/pages/book/book_shelf_open.dart';
import 'package:ds_player/pages/book/book_theme.dart';
import 'package:ds_player/services/book/legado_book_service.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 阅读记录页（xu 2026-12-15：从书籍设置挪到书架筛选行下边
/// 一行入口，点进来是这个页面）：书架里读过的书（非纯在线
/// 条目）按最近阅读时间倒序，点一本直接续读。打开走与
/// 书架共用的类型分发（openShelfBook）：音频/文件/视频
/// 回详情听/下载/看，不进小说阅读器污染章节缓存。
class BookReadingRecordPage extends StatelessWidget {
  const BookReadingRecordPage({super.key});

  /// 副行文案：按类型写听到/看到/读到，文件书只写作者。
  String _subtitle(NovelShelfItem item) {
    if (item.chapterTotal == 0) return item.author;
    final type = item.kind == ShelfKind.legado
        ? LegadoBookService.shelfSourceType(item)
        : 0;
    final progress =
        '${item.lastReadChapter + 1}/${item.chapterTotal} '
        '${item.format == 'pdf' ? '页' : '章'}';
    return switch (type) {
      1 => '音频 · 听到 $progress',
      3 => '文件 · ${item.author}',
      4 => '视频 · 看到 $progress',
      2 => '漫画 · 看到 $progress',
      _ => '读到 $progress${item.format == 'pdf' ? '' : ' · 本章${(item.lastReadRatio * 100).clamp(0, 100).toStringAsFixed(0)}%'}',
    };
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
                _subtitle(item),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              onTap: () => unawaited(
                openShelfBook(item, isMounted: () => context.mounted),
              ),
            );
          },
        );
      }),
    );
  }
}
