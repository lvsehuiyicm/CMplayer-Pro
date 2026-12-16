import 'package:ds_player/pages/book/book_shelf_open.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:flutter_test/flutter_test.dart';

NovelShelfItem item({
  String kind = ShelfKind.legado,
  String sourceKind = 'novel',
  String format = '',
  Map site = const {},
}) =>
    NovelShelfItem(
      key: 'k',
      site: site,
      vodId: 'https://a.com/book',
      vodName: '书',
      vodPic: '',
      author: '',
      format: format,
      kind: kind,
      sourceKind: sourceKind,
      chapterTotal: 10,
      lineIndex: 0,
      shelfTime: 0,
    );

void main() {
  group('shelfBookOpenTarget 类型分发', () {
    test('音频/文件/视频回详情，不进小说阅读器', () {
      for (final type in [1, 3, 4]) {
        expect(
          shelfBookOpenTarget(item(site: {'sourceType': type})),
          ShelfBookOpenTarget.legadoInfo,
        );
      }
    });

    test('小说/漫画走阅读器，旧条目按 sourceKind 回推', () {
      expect(
        shelfBookOpenTarget(item(site: {'sourceType': 0})),
        ShelfBookOpenTarget.reader,
      );
      expect(
        shelfBookOpenTarget(item(site: {'sourceType': 2})),
        ShelfBookOpenTarget.reader,
      );
      expect(
        shelfBookOpenTarget(item(sourceKind: 'audio')),
        ShelfBookOpenTarget.legadoInfo,
      );
      expect(
        shelfBookOpenTarget(item(sourceKind: 'video')),
        ShelfBookOpenTarget.legadoInfo,
      );
    });

    test('本地 pdf 走 pdf 页，本地 txt 走阅读器', () {
      expect(
        shelfBookOpenTarget(
          item(kind: ShelfKind.local, format: 'pdf'),
        ),
        ShelfBookOpenTarget.pdf,
      );
      expect(
        shelfBookOpenTarget(
          item(kind: ShelfKind.local, format: 'txt'),
        ),
        ShelfBookOpenTarget.reader,
      );
    });

    test('kind 未标 legado 但带书源信息的旧条目同样截流', () {
      expect(
        shelfBookOpenTarget(
          item(
            kind: ShelfKind.shelf,
            site: {
              'sourceUrl': 'https://a.com',
              'sourceType': 3,
            },
          ),
        ),
        ShelfBookOpenTarget.legadoInfo,
      );
    });
  });
}
