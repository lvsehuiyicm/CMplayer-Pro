import 'dart:convert' show utf8;
import 'dart:typed_data' show ByteData, BytesBuilder, Uint8List;

import 'package:archive/archive.dart' show Archive, ArchiveFile, ZipEncoder;
import 'package:ds_player/services/book/epub_import.dart';
import 'package:ds_player/services/book/local_book_parse.dart';
import 'package:ds_player/services/book/mobi_import.dart';
import 'package:ds_player/services/book/reader_tts_service.dart';
import 'package:flutter_test/flutter_test.dart';

List<int> _epubBytes() {
  final archive = Archive();
  void add(String name, String content) {
    final bytes = utf8.encode(content);
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  }

  add('mimetype', 'application/epub+zip');
  add(
    'META-INF/container.xml',
    '<?xml version="1.0"?><container><rootfiles>'
        '<rootfile full-path="OEBPS/content.opf" '
        'media-type="application/oebps-package+xml"/></rootfiles></container>',
  );
  add(
    'OEBPS/content.opf',
    '<?xml version="1.0"?><package><metadata>'
        '<dc:title>测试之书</dc:title><dc:creator>某作者</dc:creator>'
        '<meta name="cover" content="cover-img"/></metadata>'
        '<manifest>'
        '<item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/>'
        '<item id="c2" href="ch2.xhtml" media-type="application/xhtml+xml"/>'
        '<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" '
        'properties="nav"/>'
        '<item id="cover-img" href="cover.jpg" media-type="image/jpeg"/>'
        '</manifest>'
        '<spine><itemref idref="c1"/><itemref idref="c2"/></spine>'
        '</package>',
  );
  add(
    'OEBPS/nav.xhtml',
    '<html><body><nav><ol>'
        '<li><a href="ch1.xhtml">第一章 开始</a></li>'
        '<li><a href="ch2.xhtml">第二章 继续</a></li>'
        '</ol></nav></body></html>',
  );
  add(
    'OEBPS/ch1.xhtml',
    '<html><head><title>ch1</title></head><body>'
        '<h1>第一章 开始</h1><p>正文一 &amp; 实体。</p><p>第二段。</p>'
        '</body></html>',
  );
  add(
    'OEBPS/ch2.xhtml',
    '<html><body><h1>第二章 继续</h1><p>正文二。</p></body></html>',
  );
  final cover = [0xFF, 0xD8, 0xFF, 0xE0, ...List.filled(200, 1)];
  archive.addFile(ArchiveFile('OEBPS/cover.jpg', cover.length, cover));
  return ZipEncoder().encode(archive);
}

/// 构造最小 MOBI：PalmDB + rec0（PalmDOC 头 + MOBI 头 + EXTH）+
/// 一条未压缩正文记录 + 一条封面图记录
List<int> _mobiBytes({int compression = 1}) {
  final html = utf8.encode(
    '<html><body><h1>第一章</h1><p>${'正文内容。' * 40}</p>'
    '<mbp:pagebreak/><h1>第二章</h1><p>${'后续正文。' * 40}</p></body></html>',
  );
  final titleBytes = utf8.encode('Mobi 测试书');
  final authorBytes = utf8.encode('Mobi 作者');

  // EXTH: 100 作者 + 201 封面偏移 0
  final exth = BytesBuilder()
    ..add(utf8.encode('EXTH'))
    ..add(_u32(12 + (8 + authorBytes.length) + 12))
    ..add(_u32(2))
    ..add(_u32(100))
    ..add(_u32(8 + authorBytes.length))
    ..add(authorBytes)
    ..add(_u32(201))
    ..add(_u32(12))
    ..add(_u32(0));

  const mobiHeaderLength = 264;
  final rec0Length = 16 + mobiHeaderLength + exth.length + titleBytes.length;
  final rec0 = Uint8List(rec0Length);
  ByteData.sublistView(rec0)
    ..setUint16(0, compression) // 压缩方式
    ..setUint32(4, html.length) // 正文总长
    ..setUint16(8, 1) // 正文记录数
    ..setUint16(10, 4096) // 记录大小
    ..setUint16(12, 0) // 加密
    ..setUint32(20, mobiHeaderLength)
    ..setUint32(24, 2) // mobi type book
    ..setUint32(28, 65001) // utf8
    ..setUint32(84, 16 + mobiHeaderLength + exth.length) // full name offset
    ..setUint32(88, titleBytes.length)
    ..setUint32(108, 2) // first image index（记录 2）
    ..setUint32(128, 0x40); // EXTH flags
  rec0
    ..setRange(16, 20, utf8.encode('MOBI'))
    ..setRange(16 + mobiHeaderLength, 16 + mobiHeaderLength + exth.length,
        exth.toBytes())
    ..setRange(rec0Length - titleBytes.length, rec0Length, titleBytes);

  final cover = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, ...List.filled(200, 7)]);
  final records = [rec0, Uint8List.fromList(html), cover];

  final header = Uint8List(78 + records.length * 8);
  final headerView = ByteData.sublistView(header);
  var offset = header.length;
  for (var i = 0; i < records.length; i++) {
    headerView.setUint32(78 + i * 8, offset);
    offset += records[i].length;
  }
  headerView.setUint16(76, records.length);
  return [...header, for (final r in records) ...r];
}

List<int> _u32(int v) =>
    [(v >> 24) & 0xFF, (v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF];


void main() {
  group('epub 导入解析', () {
    test('书名/作者/章节/封面', () {
      final book = EpubImport.parse(_epubBytes(), fallbackTitle: '文件名');
      expect(book.title, '测试之书');
      expect(book.author, '某作者');
      expect(book.chapters.length, 2);
      expect(book.chapters[0].title, '第一章 开始');
      expect(book.chapters[0].content, contains('正文一 & 实体。'));
      expect(book.chapters[1].title, '第二章 继续');
      expect(book.coverBytes, isNotNull);
      expect(book.coverExt, 'jpg');
    });

    test('非 zip 报错中文', () {
      expect(
        () => EpubImport.parse([1, 2, 3], fallbackTitle: 'x'),
        throwsA(isA<LocalBookParseException>()),
      );
    });
  });

  group('mobi 导入解析', () {
    test('书名/作者/切章/封面', () {
      final book = MobiImport.parse(
        _mobiBytes(),
        fallbackTitle: '文件名',
        isAzw3: false,
      );
      expect(book.title, 'Mobi 测试书');
      expect(book.author, 'Mobi 作者');
      expect(book.chapters.length, 2);
      expect(book.chapters[0].title, '第一章');
      expect(book.chapters[1].content, contains('后续正文'));
      expect(book.coverBytes, isNotNull);
    });

    test('HUFF/CDIC 明确报错', () {
      expect(
        () => MobiImport.parse(
          _mobiBytes(compression: 17480),
          fallbackTitle: 'x',
          isAzw3: false,
        ),
        throwsA(
          predicate<LocalBookParseException>(
            (e) => e.message.contains('HUFF'),
          ),
        ),
      );
    });
  });


  group('epub 封面兜底', () {
    List<int> epubWith(String opfExtra, Map<String, Object> files) {
      final archive = Archive();
      void add(String name, Object content) {
        final bytes =
            content is String ? utf8.encode(content) : content as List<int>;
        archive.addFile(ArchiveFile(name, bytes.length, bytes));
      }

      add('mimetype', 'application/epub+zip');
      add(
        'META-INF/container.xml',
        '<container><rootfiles><rootfile full-path="OEBPS/content.opf"/>'
            '</rootfiles></container>',
      );
      add(
        'OEBPS/content.opf',
        '<package><metadata><dc:title>封面书</dc:title>$opfExtra</metadata>'
            '<manifest>'
            '<item id="coverpage" href="Text/cover.xhtml" '
            'media-type="application/xhtml+xml"/>'
            '<item id="c1" href="Text/ch1.xhtml" '
            'media-type="application/xhtml+xml"/>'
            '<item id="img1" href="Images/pic1.jpg" media-type="image/jpeg"/>'
            '</manifest>'
            '<spine><itemref idref="coverpage"/><itemref idref="c1"/></spine>'
            '<guide><reference type="cover" href="Text/cover.xhtml"/></guide>'
            '</package>',
      );
      add('OEBPS/Text/cover.xhtml',
          '<html><body><img src="../Images/pic1.jpg"/></body></html>');
      add('OEBPS/Text/ch1.xhtml',
          '<html><body><h1>第一章</h1><p>${'正文。' * 40}</p></body></html>');
      files.forEach(add);
      return ZipEncoder().encode(archive);
    }

    final jpg = [0xFF, 0xD8, 0xFF, 0xE0, ...List.filled(300, 9)];

    test('guide 指向封面页，页里取图', () {
      final book = EpubImport.parse(
        epubWith('', {'OEBPS/Images/pic1.jpg': jpg}),
        fallbackTitle: 'x',
      );
      expect(book.coverBytes, isNotNull);
      expect(book.coverExt, 'jpg');
    });

    test('meta cover 写路径 + zip 内大小写不一致', () {
      final bytes = epubWith(
        '<meta name="cover" content="images/PIC1.JPG"/>',
        {'OEBPS/images/pic1.jpg': jpg},
      );
      expect(EpubImport.extractCover(bytes), isNotNull);
    });

    test('无任何声明时 spine 首图兜底', () {
      final bytes = epubWith('', {'OEBPS/Images/pic1.jpg': jpg});
      final cover = EpubImport.extractCover(bytes);
      expect(cover, isNotNull);
      expect(cover!.bytes.length, jpg.length);
    });
  });

  group('mobi 封面兜底', () {
    test('extractCover 只读头取封面', () {
      final cover = MobiImport.extractCover(_mobiBytes());
      expect(cover, isNotNull);
      expect(cover!.ext, 'jpg');
    });
  });

  group('听书切块', () {
    test('标题一块 + 长段切分', () {
      final chunks = ReaderTtsService.chunkText(
        '第一章',
        '${'这是第一句话。' * 40}\n\n第二段。',
      );
      expect(chunks.first, '第一章');
      expect(chunks.length, greaterThan(2));
      for (final c in chunks) {
        expect(c.length, lessThanOrEqualTo(170));
      }
    });
  });

  group('html 转文本', () {
    test('段落与实体', () {
      final text = htmlToPlainText(
        '<p>甲&nbsp;乙</p><p>丙<br/>丁</p><script>var x=1;</script>',
      );
      expect(text, contains('甲 乙'));
      expect(text, contains('丙\n丁'));
      expect(text, isNot(contains('var x')));
    });
  });
}
