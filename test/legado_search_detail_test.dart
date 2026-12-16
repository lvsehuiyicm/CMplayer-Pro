import 'package:ds_player/services/book/legado_book_service.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  LegadoSource source({String pattern = ''}) => LegadoSource({
        'bookSourceName': '测试源',
        'bookSourceUrl': 'https://example.com',
        'searchUrl': 'https://example.com/search?q={{key}}',
        if (pattern.isNotEmpty) 'bookUrlPattern': pattern,
        'ruleSearch': {
          'bookList': 'class.bookbox',
          'name': 'class.title@text',
          'author': 'class.author@text',
          'bookUrl': 'tag.a@href',
          'checkKeyWord': '斗破苍穹',
        },
        'ruleBookInfo': {
          'name': 'class.bookname@text',
          'author': 'class.writer@text',
          'coverUrl': 'class.cover@tag.img@src',
          'intro': 'class.intro@text',
          'tocUrl': 'class.toclink@href',
        },
      });

  const detailPage = '<html><body>'
      '<h1 class="bookname">斗破苍穹</h1>'
      '<p class="writer">天蚕土豆</p>'
      '<div class="cover"><img src="/img/dpcq.jpg"></div>'
      '<p class="intro">三十年河东。</p>'
      '<a class="toclink" href="/book/1/toc.html">目录</a>'
      '</body></html>';

  const listPage = '<html><body>'
      '<div class="bookbox"><a href="/book/1.html">'
      '<p class="title">斗破苍穹</p><p class="author">天蚕土豆</p></a></div>'
      '<div class="bookbox"><a href="/book/2.html">'
      '<p class="title">武动乾坤</p><p class="author">天蚕土豆</p></a></div>'
      '</body></html>';

  test('checkKeyWord 是校验关键词', () {
    expect(source().checkKeyWord, '斗破苍穹');
  });

  test('强命中：重定向到 bookUrlPattern 详情页按详情解析', () async {
    final books = await LegadoBookService.parseSearchResult(
      source(pattern: r'example\.com/book/\d+\.html'),
      detailPage,
      'https://example.com/book/1.html',
      '斗破苍穹',
      requestedUrl: 'https://example.com/search?q=斗破苍穹',
    );
    expect(books.length, 1);
    expect(books.first.name, '斗破苍穹');
    expect(books.first.author, '天蚕土豆');
    expect(books.first.bookUrl, 'https://example.com/book/1.html');
    expect(books.first.tocUrl, 'https://example.com/book/1/toc.html');
    expect(books.first.coverUrl, 'https://example.com/img/dpcq.jpg');
  });

  test('弱命中：列表为空且详情书名对上关键词', () async {
    final books = await LegadoBookService.parseSearchResult(
      source(),
      detailPage,
      'https://example.com/book/1.html',
      '斗破苍穹',
      requestedUrl: 'https://example.com/search?q=斗破苍穹',
    );
    expect(books.length, 1);
    expect(books.first.author, '天蚕土豆');
  });

  test('普通列表页照旧走 bookList', () async {
    final books = await LegadoBookService.parseSearchResult(
      source(pattern: r'example\.com/book/\d+\.html'),
      listPage,
      'https://example.com/search?q=斗破',
      '斗破',
      requestedUrl: 'https://example.com/search?q=斗破',
    );
    expect(books.length, 2);
    expect(books.first.name, '斗破苍穹');
  });

  test('列表为空且详情书名对不上不误报', () async {
    final books = await LegadoBookService.parseSearchResult(
      source(),
      detailPage,
      'https://example.com/search?q=都市',
      '都市',
      requestedUrl: 'https://example.com/search?q=都市',
    );
    expect(books, isEmpty);
  });
}
