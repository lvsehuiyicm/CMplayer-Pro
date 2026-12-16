import 'package:ds_player/services/book/book_cover_service.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  LegadoBook book(String name, String author) => LegadoBook(
        source: LegadoSource({'bookSourceName': '源', 'bookSourceUrl': 'https://a'}),
        name: name,
        author: author,
        coverUrl: 'https://a/c.jpg',
        bookUrl: 'https://a/b',
      );

  test('封面候选打分：同名同作者最高，书名对不上淘汰', () {
    expect(BookCoverService.scoreOf('斗破苍穹', '天蚕土豆', book('斗破苍穹', '天蚕土豆')),
        greaterThanOrEqualTo(125));
    expect(BookCoverService.scoreOf('斗破苍穹', '天蚕土豆', book('斗破苍穹', '别人')),
        lessThan(100));
    expect(BookCoverService.scoreOf('斗破苍穹', '', book('武动乾坤', '天蚕土豆')), -1);
    expect(BookCoverService.scoreOf('《斗破苍穹》', '', book('斗破苍穹', '')),
        greaterThanOrEqualTo(100));
  });

  test('自动补封面门槛：前缀不同书/作者不符不自动贴', () {
    expect(
      BookCoverService.autoAcceptable('斗破', '', book('斗破苍穹', '天蚕土豆')),
      isFalse,
    );
    expect(
      BookCoverService.autoAcceptable('斗破苍穹', '天蚕土豆', book('斗破苍穹', '别人')),
      isFalse,
    );
    expect(
      BookCoverService.autoAcceptable('斗破苍穹', '天蚕土豆', book('斗破苍穹', '天蚕土豆')),
      isTrue,
    );
    expect(
      BookCoverService.autoAcceptable('斗破苍穹', '', book('斗破苍穹', '天蚕土豆')),
      isTrue,
    );
  });
}
