import 'dart:async' show unawaited;
import 'package:ds_player/common/widgets/instant_route.dart';
import 'package:ds_player/pages/reader/novel_reader_page.dart';
import 'package:ds_player/router/app_pages.dart' show Routes;

import 'package:ds_player/pages/book/book_source_manage_page.dart';
import 'package:ds_player/pages/reader/reader_controller.dart';
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/services/book/legado_source_service.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 书籍设置（底栏发现后边）：书源管理入口 + 阅读记录（书架续读）。
class BookMinePage extends StatefulWidget {
  const BookMinePage({super.key});

  @override
  State<BookMinePage> createState() => _BookMinePageState();
}

class _BookMinePageState extends State<BookMinePage> {
  @override
  void initState() {
    super.initState();
    unawaited(LegadoSourceService.to.ensureLoaded());
  }

  void _openBook(NovelShelfItem item) {
    if (!Get.isRegistered<ReaderController>()) {
      Get.put(ReaderController());
    }
    Get.find<ReaderController>().enterOffline(item);
    goInstant<void>(() => const NovelReaderPage(), name: Routes.reader);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      appBar: AppBar(toolbarHeight: 48, title: const Text('设置')),
      body: Obx(() {
        final sourceCount = LegadoSourceService.to.sources.length;
        final enabledCount = LegadoSourceService.to.enabled.length;
        final items = NovelDownloadService.to.items.values
            .where((e) => e.kind != ShelfKind.online)
            .toList()
          ..sort((a, b) => b.shelfTime.compareTo(a.shelfTime));
        return ListView(
          children: [
            ListTile(
              leading: const Icon(Icons.library_books_outlined),
              title: const Text('书源管理'),
              subtitle: Text(sourceCount == 0
                  ? '导入「阅读」书源包后可以搜书看书'
                  : '共 $sourceCount 个，启用 $enabledCount 个'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => goInstant(() => const BookSourceManagePage()),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 6),
              child: Text('阅读记录',
                  style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: AppColors.text1)),
            ),
            if (items.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text('书架里还没有书，去搜索或发现里找一本',
                    style: TextStyle(color: AppColors.text3)),
              ),
            for (final item in items.take(20))
              ListTile(
                leading: const Icon(Icons.menu_book_outlined),
                title: Text(item.vodName,
                    maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text(
                  item.chapterTotal == 0
                      ? item.author
                      : '读到 ${item.lastReadChapter + 1}/${item.chapterTotal} 章',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                onTap: () => _openBook(item),
              ),
          ],
        );
      }),
    );
  }
}
