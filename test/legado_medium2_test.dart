import 'package:ds_player/pages/reader/page_compositor.dart';
import 'package:ds_player/services/book/legado_book_service.dart';
import 'package:ds_player/services/book/legado_content_image.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_rule.dart';
import 'package:ds_player/services/book/legado_state_store.dart';
import 'package:flutter/widgets.dart' show Size;
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('变量/cache/登录头持久化', () {
    test('按源落盘，模拟重启后还在，cachem 不落盘', () async {
      final backend = <String, String>{};
      LegadoStateStore.resetForTest(backend);
      final vars = LegadoStateStore.varsFor('https://a.com');
      vars['token'] = 't1';
      vars['__sourceVar'] = 'sv';
      vars['cache:k'] = 'cv';
      vars['cachef:f'] = 'fv';
      vars['cachem:m'] = 'mv';
      vars['__loginHeader'] = '{"Authorization":"Bearer x"}';
      vars['__loginInfo'] = '{"user":"u"}';
      LegadoStateStore.flush();
      expect(backend.values.single.contains('cachem'), isFalse);

      // 模拟重启：同后端清内存重读
      LegadoStateStore.resetForTest(backend);
      final restored = LegadoStateStore.varsFor('https://a.com');
      expect(restored['token'], 't1');
      expect(restored['__sourceVar'], 'sv');
      expect(restored['cache:k'], 'cv');
      expect(restored['cachef:f'], 'fv');
      expect(restored['cachem:m'], isNull);
      expect(LegadoStateStore.loginHeaders('https://a.com'),
          {'Authorization': 'Bearer x'});
      // 别的源隔离
      expect(LegadoStateStore.varsFor('https://b.com')['token'], isNull);
    });

    test('删除也落盘', () {
      final backend = <String, String>{};
      LegadoStateStore.resetForTest(backend);
      final vars = LegadoStateStore.varsFor('https://a.com');
      vars['cache:k'] = 'v';
      LegadoStateStore.flush();
      vars.remove('cache:k');
      LegadoStateStore.flush();
      LegadoStateStore.resetForTest(backend);
      expect(
          LegadoStateStore.varsFor('https://a.com')['cache:k'], isNull);
    });
  });

  group('cookie 罐打通', () {
    test('JS setCookie 后 fetch 侧 cookieForUrl 带上，重启还在', () {
      final backend = <String, String>{};
      LegadoStateStore.resetForTest(backend);
      LegadoStateStore.setCookie(
          'https://a.com', 'https://a.com/login', 'sid=1');
      expect(
        LegadoStateStore.cookieForUrl(
            'https://a.com', 'https://a.com/book/1',
            jarEnabled: false),
        'sid=1',
      );
      LegadoStateStore.flush();
      LegadoStateStore.resetForTest(backend);
      expect(
        LegadoStateStore.cookieForUrl(
            'https://a.com', 'https://sub.a.com/x',
            jarEnabled: false),
        'sid=1',
      );
      // 别的域名不带
      expect(
        LegadoStateStore.cookieForUrl(
            'https://a.com', 'https://other.com/x',
            jarEnabled: true),
        '',
      );
    });

    test('Set-Cookie 收罐后 JS 快照能读，过期删除', () {
      final backend = <String, String>{};
      LegadoStateStore.resetForTest(backend);
      LegadoStateStore.absorbSetCookie('https://a.com',
          'https://a.com/login', ['sid=2; Path=/; HttpOnly', 'uid=9']);
      expect(LegadoStateStore.cookiesSnapshot('https://a.com')['a.com'],
          contains('sid=2'));
      // jar 关着时自动收的 cookie 不发
      expect(
        LegadoStateStore.cookieForUrl(
            'https://a.com', 'https://a.com/x',
            jarEnabled: false),
        '',
      );
      expect(
        LegadoStateStore.cookieForUrl(
            'https://a.com', 'https://a.com/x',
            jarEnabled: true),
        contains('uid=9'),
      );
      LegadoStateStore.absorbSetCookie(
          'https://a.com', 'https://a.com/logout', ['sid=; Max-Age=0']);
      expect(
        LegadoStateStore.cookieForUrl(
            'https://a.com', 'https://a.com/x',
            jarEnabled: true),
        'uid=9',
      );
    });

    test('JS 回写只应用相对快照的变化', () {
      final backend = <String, String>{};
      LegadoStateStore.resetForTest(backend);
      LegadoStateStore.setCookie('https://a.com', 'a.com', 'sid=1');
      final snapshot = LegadoStateStore.cookiesSnapshot('https://a.com');
      // 并发另一求值写了新 host
      LegadoStateStore.setCookie('https://a.com', 'b.com', 'x=1');
      LegadoStateStore.applyCookiesFromJs(
          'https://a.com', snapshot, {'a.com': 'sid=2'});
      final now = LegadoStateStore.cookiesSnapshot('https://a.com');
      expect(now['a.com'], 'sid=2');
      expect(now['b.com'], 'x=1');
      // removeCookie 清空
      LegadoStateStore.applyCookiesFromJs(
          'https://a.com', now, const {});
      expect(LegadoStateStore.cookiesSnapshot('https://a.com'), isEmpty);
    });
  });

  group('正文图片 imageStyle', () {
    test('htmlToText 保留 img 占位并补全地址', () {
      final text = LegadoRule.htmlToText(
        '<p>第一段</p><img data-src="/img/1.jpg"><p>第二段</p>',
        keepImages: true,
        imageStyle: LegadoImageStyle.full,
        baseUrl: 'https://a.com/book/c1.html',
      );
      final lines = text.split('\n');
      expect(lines.first, '第一段');
      final img = lines
          .map(LegadoContentImage.decodeLine)
          .whereType<(String, LegadoImageStyle)>()
          .single;
      expect(img.$1, 'https://a.com/img/1.jpg');
      expect(img.$2, LegadoImageStyle.full);
      // 不 keepImages 照旧丢弃
      expect(
        LegadoRule.htmlToText('<p>a</p><img src="/i.jpg">'),
        'a',
      );
    });

    test('样式解析与文本图引用归一', () {
      expect(LegadoContentImage.parseStyle('FULL'),
          LegadoImageStyle.full);
      expect(LegadoContentImage.parseStyle('text'),
          LegadoImageStyle.text);
      expect(LegadoContentImage.parseStyle('0'),
          LegadoImageStyle.standard);
      expect(LegadoContentImage.parseStyle(''),
          LegadoImageStyle.standard);
      final out = LegadoContentImage.normalizeTextImages(
        '正文\n![图](https://a.com/1.png)\nhttps://a.com/2.jpg\n尾',
        LegadoImageStyle.standard,
      );
      final imgs = out
          .split('\n')
          .where(LegadoContentImage.isImageLine)
          .length;
      expect(imgs, 2);
      expect(LegadoContentImage.strip(out).contains('http'), isFalse);
    });

    test('翻页排版给图片盒留高', () {
      PageCompositor.clearCache();
      final content = [
        '第一段正文。',
        LegadoContentImage.encode(
            'https://a.com/1.jpg', LegadoImageStyle.full),
        '第二段正文。',
      ].join('\n');
      final pages = PageCompositor.compose(
        content: content,
        style: const PageLayoutStyle(
          fontSize: 18,
          bold: false,
          fontFamily: '',
          letterSpacing: 0,
          lineHeight: 1.6,
          paraSpacing: 0.5,
        ),
        viewport: const Size(360, 640),
      );
      final boxes = [for (final p in pages) ...p.lines];
      final img = boxes.where((b) => b.isImage).single;
      expect(img.imageUrl, 'https://a.com/1.jpg');
      expect(img.height, 270);
      expect(boxes.any((b) => b.text.contains('第一段')), isTrue);
    });
  });

  group('展示字段与 formatJs', () {
    test('模型字段默认值与 copyWith', () {
      const c = LegadoChapter(title: '第一章', url: 'u', isVip: true);
      expect(c.isPay, isFalse);
      expect(c.updateTime, '');
      expect(c.copyWith(isPay: true).isVip, isTrue);
      final book = LegadoBook(
        source: LegadoSource({'bookSourceUrl': 'https://a.com'}),
        name: '书',
        bookUrl: 'https://a.com/b',
      );
      expect(book.downloadUrls, isEmpty);
      expect(book.canReName, isFalse);
    });

    test('formatJs 改标题删章，字段不丢', () async {
      final chapters = [
        const LegadoChapter(
            title: '广告', url: 'u0', updateTime: '2026-01-01'),
        const LegadoChapter(title: '第一章', url: 'u1', isVip: true),
      ];
      final ctx = RuleContext(baseUrl: 'https://a.com')
        ..jsEval = (js, result, c) async {
          final list = (result as List).cast<Map>();
          return [
            for (final m in list)
              if (m['title'] != '广告')
                {...m, 'title': '${m['title']}·改'},
          ];
        };
      final out = await LegadoBookService.applyTocFormatJs(
        chapters,
        'result.filter(...)',
        ctx,
      );
      expect(out.length, 1);
      expect(out.single.title, '第一章·改');
      expect(out.single.url, 'u1');
      expect(out.single.isVip, isTrue);
    });
  });
}
