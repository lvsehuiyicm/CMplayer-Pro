import 'package:ds_player/services/book/legado_content_image.dart';
import 'package:ds_player/services/book/legado_media.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('extractMediaUrl 音频', () {
    test('裸直链（无扩展名也认）', () {
      expect(
        extractMediaUrl('https://cdn.example.com/play?id=42', type: 1),
        'https://cdn.example.com/play?id=42',
      );
    });

    test('JSON 字段 url/path/src', () {
      expect(
        extractMediaUrl('{"url":"https://a.com/1.mp3","title":"x"}',
            type: 1),
        'https://a.com/1.mp3',
      );
      expect(
        extractMediaUrl('{"data":{"path":"/audio/2.m4a"}}', type: 1),
        '/audio/2.m4a',
      );
      expect(
        extractMediaUrl('{"src":"https://a.com/stream"}', type: 1),
        'https://a.com/stream',
      );
    });

    test('文本中首个音频后缀地址，图片占位不误认', () {
      final placeholder = LegadoContentImage.encode(
        'https://a.com/cover.jpg',
        LegadoImageStyle.standard,
      );
      expect(
        extractMediaUrl(
          '$placeholder\n播放地址 https://a.com/x.flac?sign=1 请收听',
          type: 1,
        ),
        'https://a.com/x.flac?sign=1',
      );
    });

    test('播放器标签 src', () {
      expect(
        extractMediaUrl(
          '<audio controls src="https://a.com/live"></audio>',
          type: 1,
        ),
        'https://a.com/live',
      );
    });

    test('无地址返回 null', () {
      expect(extractMediaUrl('本章暂无音频', type: 1), isNull);
      expect(extractMediaUrl('', type: 1), isNull);
    });

    test('页面/图片地址不冒充媒体（假阳性）', () {
      expect(
        extractMediaUrl('https://a.com/book/123.html', type: 1),
        isNull,
      );
      expect(extractMediaUrl('https://a.com/cover.jpg', type: 1), isNull);
      expect(
        extractMediaUrl('{"url":"https://a.com/chapter/9"}', type: 4),
        isNull,
      );
      expect(
        extractMediaUrl(
          '<a href="https://a.com/book/123">下一章</a>',
          type: 3,
        ),
        isNull,
      );
      expect(
        extractMediaUrl(
          '<img src="https://a.com/cover.png">',
          type: 4,
        ),
        isNull,
      );
    });
  });

  group('extractMediaUrl 视频/文件', () {
    test('视频 m3u8/mp4 埋在脚本片段里', () {
      expect(
        extractMediaUrl(
          "var player = {url: 'https://a.com/v/index.m3u8'};",
          type: 4,
        ),
        'https://a.com/v/index.m3u8',
      );
      expect(
        extractMediaUrl('{"playUrl":"https://a.com/v.mp4"}', type: 4),
        'https://a.com/v.mp4',
      );
    });

    test('文件下载地址与相对路径', () {
      expect(
        extractMediaUrl('下载：https://a.com/book.epub', type: 3),
        'https://a.com/book.epub',
      );
      expect(
        extractMediaUrl('{"downloadUrls":["/files/a.zip"]}', type: 3),
        '/files/a.zip',
      );
      expect(
        extractMediaUrl('https://a.com/get?id=9', type: 3),
        'https://a.com/get?id=9',
      );
    });

    test('音频类型不认视频后缀文本', () {
      expect(
        extractMediaUrl('预告 https://a.com/v.mp4', type: 1),
        isNull,
      );
    });
  });

  group('extractImageUrls 漫画', () {
    test('占位行', () {
      final a = LegadoContentImage.encode(
        'https://a.com/1.jpg',
        LegadoImageStyle.full,
      );
      final b = LegadoContentImage.encode(
        'https://a.com/2',
        LegadoImageStyle.full,
      );
      expect(extractImageUrls('$a\n$b'), [
        'https://a.com/1.jpg',
        'https://a.com/2',
      ]);
    });

    test('图片标签懒加载属性优先', () {
      expect(
        extractImageUrls(
          '<p><img src="https://a.com/loading.gif" '
          'data-src="https://a.com/1.jpg"></p>'
          '<img src="https://a.com/2.png">',
        ),
        ['https://a.com/1.jpg', 'https://a.com/2.png'],
      );
    });

    test('双与号分隔与裸地址行（无扩展名也认）', () {
      expect(
        extractImageUrls(
          'https://a.com/p1&&https://a.com/p2.jpg&&https://a.com/p1',
        ),
        ['https://a.com/p1', 'https://a.com/p2.jpg'],
      );
      expect(
        extractImageUrls('https://a.com/x\nhttps://a.com/y.webp'),
        ['https://a.com/x', 'https://a.com/y.webp'],
      );
    });

    test('JSON 数组与 pics 字段', () {
      expect(
        extractImageUrls('["https://a.com/1.jpg","https://a.com/2"]'),
        ['https://a.com/1.jpg', 'https://a.com/2'],
      );
      expect(
        extractImageUrls(
          '{"pics":["https://a.com/1.jpg"],"cover":"https://a.com/c.jpg"}',
        ),
        ['https://a.com/1.jpg'],
      );
    });

    test('纯文本无图返回空', () {
      expect(extractImageUrls('这一话暂未更新'), isEmpty);
    });
  });

  group('LegadoSource 类型', () {
    LegadoSource src(Object? type) => LegadoSource({
          'bookSourceName': '源',
          'bookSourceUrl': 'https://a.com',
          'bookSourceType': ?type,
        });

    test('五种类型标签与形态键', () {
      expect(src(0).typeLabel, '小说');
      expect(src(1).isAudio, isTrue);
      expect(src(2).typeLabel, '漫画');
      expect(src(2).sourceKindKey, 'comic');
      expect(src(3).isFile, isTrue);
      expect(src(4).sourceKindKey, 'video');
    });

    test('字符串数字与未知值容错', () {
      expect(src('2').type, 2);
      expect(src(9).type, 0);
      expect(src(null).type, 0);
    });
  });

  group('downloadUrls 切分归一', () {
    test('带选项地址不被逗号切碎', () {
      expect(
        splitDownloadUrls(
          'https://a.com/b.zip,{"headers":{"Referer":"https://a.com/x,y"}}',
        ),
        [
          'https://a.com/b.zip,{"headers":{"Referer":"https://a.com/x,y"}}',
        ],
      );
    });

    test('多地址逗号/换行分隔，查询串逗号保留', () {
      expect(
        splitDownloadUrls(
          'https://a.com/1.zip?ids=1,2,https://a.com/2.zip\n'
          'https://a.com/3.zip',
        ),
        [
          'https://a.com/1.zip?ids=1,2',
          'https://a.com/2.zip',
          'https://a.com/3.zip',
        ],
      );
    });

    test('已切碎选项碎片拼回、编码假地址丢弃、去重', () {
      expect(
        normalizeDownloadUrls([
          'https://a.com/b.zip',
          '{"headers":{"Referer":"https://a.com/x',
          'y"}}',
          'https://a.com/b.zip',
        ]),
        [
          'https://a.com/b.zip,{"headers":{"Referer":"https://a.com/x,y"}}',
        ],
      );
      expect(
        normalizeDownloadUrls([
          'https://a.com/b.zip',
          'https://a.com/%7B%22headers%22%3A%7B%7D%7D',
        ]),
        ['https://a.com/b.zip'],
      );
    });

    test('LegadoBook 赋值统一归一', () {
      final book = LegadoBook(
        source: LegadoSource({'bookSourceType': 3}),
        name: '书',
        bookUrl: 'https://a.com/book',
        downloadUrls: const [
          'https://a.com/b.zip,{"headers":{"Referer":"https://a.com/"}}',
        ],
      );
      expect(book.downloadUrls, hasLength(1));
      book.downloadUrls = const [
        'https://a.com/1.zip',
        'https://a.com/1.zip',
      ];
      expect(book.downloadUrls, ['https://a.com/1.zip']);
    });
  });

  group('校验防骗（0.0.51 审计）', () {
    test('JSON 错误响应里的地址不算媒体直链', () {
      expect(
        extractMediaUrl(
          '{"code":403,"msg":"请登录","url":"https://a.com/play?id=1"}',
          type: 1,
        ),
        isNull,
      );
      expect(
        extractMediaUrl(
          '{"success":false,"error":"未登录","playUrl":"https://a.com/1.mp3"}',
          type: 1,
        ),
        isNull,
      );
    });

    test('漫画图片提取过滤图标/logo/占位图', () {
      final urls = extractImageUrls(
        'https://a.com/favicon.ico\n'
        'https://a.com/logo.png\n'
        'https://a.com/loading.gif\n'
        'https://cdn.a.com/comic/1.jpg\n'
        'https://cdn.a.com/comic/2.jpg',
      );
      expect(urls, [
        'https://cdn.a.com/comic/1.jpg',
        'https://cdn.a.com/comic/2.jpg',
      ]);
    });
  });
}
