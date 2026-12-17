import 'dart:async' show unawaited;

import 'package:ds_player/common/widgets/instant_route.dart';
import 'package:ds_player/pages/book/book_info_page.dart';
import 'package:ds_player/pages/reader/novel_reader_page.dart';
import 'package:ds_player/pages/reader/original_reader_page.dart';
import 'package:ds_player/pages/reader/pdf_reader_page.dart';
import 'package:ds_player/pages/reader/reader_controller.dart';
import 'package:ds_player/router/app_pages.dart' show Routes;
import 'package:ds_player/services/book/legado_book_service.dart';
import 'package:ds_player/services/book/legado_media.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_source_service.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';

/// 书架条目点开去向（纯判定，单测覆盖）：书源音频(1)/
/// 文件(3)/视频(4) 回详情页听/下载/看，绝不进小说阅读器
/// ——媒体直链当正文缓存会污染章节（审计第 4 条：阅读
/// 记录页曾绕过书架的类型截流）。小说(0)/漫画(2) 与本地
/// 书走阅读器，pdf/epub/mobi/azw3 走各自原版阅读页。
enum ShelfBookOpenTarget { legadoInfo, pdf, original, reader }

ShelfBookOpenTarget shelfBookOpenTarget(NovelShelfItem item) {
  final sourceUrl = item.site['sourceUrl']?.toString() ?? '';
  if (item.kind == ShelfKind.legado || sourceUrl.isNotEmpty) {
    final type = LegadoBookService.shelfSourceType(item);
    if (type == 1 || type == 3 || type == 4) {
      return ShelfBookOpenTarget.legadoInfo;
    }
  }
  if (item.format == 'pdf') return ShelfBookOpenTarget.pdf;
  if ((item.format == 'epub' ||
          item.format == 'mobi' ||
          item.format == 'azw3') &&
      (NovelDownloadService.hasOriginal(item.key) ||
          item.localPath.isNotEmpty)) {
    return ShelfBookOpenTarget.original;
  }
  return ShelfBookOpenTarget.reader;
}

/// 正在打开的条目 key 集：异步重建详情期间连点、或详情/
/// 阅读页还压在栈上时从另一入口再点同一本，都只开一次
/// （详情异步分发防重入）。路由 pop 后释放。
final _openingKeys = <String>{};

/// 书架/阅读记录共用打开分发。[isMounted] 由调用页传入
/// （State.mounted / context.mounted）：异步等书源加载
/// 期间页面已退出的，不再往已销毁的栈上推详情页。
Future<void> openShelfBook(
  NovelShelfItem item, {
  required bool Function() isMounted,
}) async {
  if (!_openingKeys.add(item.key)) return;
  var handedOff = false;
  void push(Future<void> route) {
    handedOff = true;
    unawaited(route.whenComplete(() => _openingKeys.remove(item.key)));
  }

  try {
    switch (shelfBookOpenTarget(item)) {
      case ShelfBookOpenTarget.legadoInfo:
        await LegadoSourceService.to.ensureLoaded();
        if (!isMounted()) return;
        final sourceUrl = item.site['sourceUrl']?.toString() ?? '';
        final storedUrls = normalizeDownloadUrls(
          (item.site['downloadUrls'] as List?)
                  ?.map((e) => e.toString())
                  .toList() ??
              const [],
        );
        var source = LegadoSourceService.to.byUrl(
          sourceUrl,
          packId: item.site['sourcePackId']?.toString() ?? '',
        );
        if (source == null) {
          // 文件书兜底：原书源已删、但条目存了下载地址的，
          // 用占位源进详情照常展示/下载已存地址，不让地址
          // 够不着；音频/视频没源规则播不了，仍提示重导。
          if (LegadoBookService.shelfSourceType(item) == 3 &&
              storedUrls.isNotEmpty) {
            source = LegadoSource({
              'bookSourceName':
                  item.site['sourceName']?.toString() ?? '已删除书源',
              'bookSourceUrl': sourceUrl,
              'bookSourceType': 3,
            });
          } else {
            SmartDialog.showToast('原书源已被删除，请重新导入书源或换源');
            return;
          }
        }
        final book = LegadoBook(
          source: source,
          name: item.vodName,
          author: item.author,
          coverUrl: item.vodPic,
          bookUrl: item.site['bookUrl']?.toString() ?? item.vodId,
          tocUrl: item.site['tocUrl']?.toString() ?? '',
          downloadUrls: storedUrls,
          canReName: item.site['canReName'] == true,
        );
        push(goInstant<void>(() => BookInfoPage(book: book)));
      case ShelfBookOpenTarget.pdf:
        push(goInstant<void>(() => PdfReaderPage(item: item)));
      case ShelfBookOpenTarget.original:
        push(goInstant<void>(() => OriginalReaderPage(item: item)));
      case ShelfBookOpenTarget.reader:
        if (!Get.isRegistered<ReaderController>()) {
          Get.put(ReaderController());
        }
        Get.find<ReaderController>().enterOffline(item);
        push(goInstant<void>(() => const NovelReaderPage(),
            name: Routes.reader));
    }
  } finally {
    if (!handedOff) _openingKeys.remove(item.key);
  }
}
