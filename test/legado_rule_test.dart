import 'package:ds_player/services/book/legado_rule.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  RuleContext ctx({String base = 'https://example.com/book/'}) =>
      RuleContext(baseUrl: base);

  const html = '''
<html><body>
<div class="bookbox"><a href="/book/1.html"><img src="/img/1.jpg"></a>
<p class="title">斗破苍穹</p><p class="author">天蚕土豆</p></div>
<div class="bookbox"><a href="/book/2.html"><img src="/img/2.jpg"></a>
<p class="title">武动乾坤</p><p class="author">天蚕土豆</p></div>
<ul class="list"><li><a href="/c/1.html">第一章 起点</a></li>
<li><a href="/c/2.html">第二章 觉醒</a></li>
<li><a href="/c/3.html">第三章 试炼</a></li></ul>
<div id="content"><p>正文第一段。</p><p>正文第二段。</p></div>
<meta property="og:novel:author" content="土豆">
<a class="next" href="/page/2.html">下一页</a>
</body></html>''';

  group('默认选择器', () {
    test('class 段取列表与字段', () async {
      final els = await LegadoRule.getElements(html, 'class.bookbox', ctx());
      expect(els.length, 2);
      expect(await LegadoRule.getString(els[0], 'class.title@text', ctx()),
          '斗破苍穹');
      expect(
          await LegadoRule.getString(els[1], 'tag.a@href', ctx(),
              isUrl: true),
          'https://example.com/book/2.html');
      expect(await LegadoRule.getString(els[0], 'tag.img@src', ctx()),
          '/img/1.jpg');
    });

    test('索引 .N 与 .-1', () async {
      expect(
          await LegadoRule.getString(
              html, 'class.list@tag.li.0@tag.a@text', ctx()),
          '第一章 起点');
      expect(
          await LegadoRule.getString(
              html, 'class.list@tag.li.-1@tag.a@href', ctx()),
          '/c/3.html');
    });

    test('属性选择器与 text 段', () async {
      expect(
          await LegadoRule.getString(
              html, '[property="og:novel:author"]@content', ctx()),
          '土豆');
      expect(
          await LegadoRule.getString(html, 'text.下一页@href', ctx()),
          '/page/2.html');
    });

    test('id 段 html 提取', () async {
      final raw = await LegadoRule.getString(html, 'id.content@html', ctx());
      expect(LegadoRule.htmlToText(raw), '正文第一段。\n正文第二段。');
    });

    test('组合 || 与 &&', () async {
      expect(
          await LegadoRule.getString(
              html, 'class.nope@text||class.title@text', ctx()),
          '斗破苍穹');
      final both = await LegadoRule.getString(
          html, 'class.title@text&&class.author@text', ctx());
      expect(both.contains('斗破苍穹'), isTrue);
      expect(both.contains('天蚕土豆'), isTrue);
    });

    test('正则替换 ##', () async {
      expect(
          await LegadoRule.getString(
              html, 'class.title@text##斗破##斗气', ctx()),
          '斗气苍穹');
      expect(
          await LegadoRule.getString(
              '<img src="https://x/1.jpg">', r'##<img\s*src="([^"]+)"##$1###',
              ctx()),
          'https://x/1.jpg');
    });
  });

  group('@css 与 @XPath', () {
    test('css 子集', () async {
      final els =
          await LegadoRule.getElements(html, '@css:.bookbox', ctx());
      expect(els.length, 2);
      expect(
          await LegadoRule.getString(
              html, '@css:.list li:eq(1) a@text', ctx()),
          '第二章 觉醒');
    });

    test('xpath 子集', () async {
      final els = await LegadoRule.getElements(
          html, "//ul[@class='list']/li", ctx());
      expect(els.length, 3);
      expect(
          await LegadoRule.getString(
              html, "//a[text()='下一页']/@href", ctx()),
          '/page/2.html');
      expect(
          await LegadoRule.getString(
              html, "//div[contains(@class,'bookbox')][1]//p[@class='title']/text()",
              ctx()),
          '斗破苍穹');
    });

    test('xpath position/last 与多段正文（耽美小说规则形态）', () async {
      const page = '<html><body><table><tr><td id="text">'
          '<p>简介：</p><p>第一段正文。</p><p>第二段正文。</p>'
          '<p>广告尾巴</p><p>站点声明</p>'
          '</td></tr></table></body></html>';
      final els = await LegadoRule.getStringList(
          page, "//td[@id='text']/p[position() < last()-1]", ctx());
      expect(els, ['简介：', '第一段正文。', '第二段正文。']);
      final tail = await LegadoRule.getStringList(
          page, "//td[@id='text']/p[position() >= last()-1]", ctx());
      expect(tail, ['广告尾巴', '站点声明']);
      expect(
          await LegadoRule.getString(
              page, "//td[@id='text']/p[last()]/text()", ctx()),
          '站点声明');
    });

    test('xpath 轴与 @html 尾提取', () async {
      const page = '<html><body><div class="c1">甲</div>'
          '<div class="c2"><p>正文内容</p></div>'
          '<div class="nav"><a href="/n.html">下一页</a></div>'
          '</body></html>';
      expect(
          await LegadoRule.getString(
              page,
              '//a[text()="下一页"]/../preceding-sibling::div[1]@html',
              ctx()),
          '<p>正文内容</p>');
      expect(
          await LegadoRule.getString(
              page, "//div[@class='c2']/html()", ctx()),
          '<p>正文内容</p>');
    });
  });

  group('JSONPath', () {
    const json = '{"data":{"list":[{"name":"甲","id":1},'
        '{"name":"乙","id":2}],"total":2}}';

    test('列表与字段', () async {
      final els = await LegadoRule.getElements(json, r'$.data.list[*]', ctx());
      expect(els.length, 2);
      expect(await LegadoRule.getString(els[1], 'name', ctx()), '乙');
      expect(
          await LegadoRule.getString(
              json, r'https://x/book/{{$.data.list[0].id}}', ctx()),
          'https://x/book/1');
    });

    test('@Json 前缀与裸字段', () async {
      expect(
          await LegadoRule.getString(json, r'@Json:$.data.total', ctx()),
          '2');
    });
  });


    test('切片并集过滤递归通配', () async {
      const j = '{"list":[{"name":"甲","id":1},{"name":"乙","id":2},'
          '{"name":"丙","id":3},{"name":"丁","id":4}]}';
      final slice = await LegadoRule.getElements(j, r'$.list[1:3]', ctx());
      expect(slice.length, 2);
      expect(await LegadoRule.getString(slice[0], 'name', ctx()), '乙');
      final union = await LegadoRule.getElements(j, r'$.list[0,3]', ctx());
      expect(union.length, 2);
      final filtered =
          await LegadoRule.getElements(j, r'$.list[?(@.id>2)]', ctx());
      expect(filtered.length, 2);
      final ne =
          await LegadoRule.getElements(j, r"$.list[?(@.name!='甲')]", ctx());
      expect(ne.length, 3);
      final all = await LegadoRule.getElements(j, r'$..*', ctx());
      expect(all.isNotEmpty, isTrue);
    });

  group('CSS 伪类统一（默认段 + @css:）', () {
    const page = '<html><body>'
        '<ul class="list">'
        '<li><a href="/c/1.html">第一章</a><span>注</span></li>'
        '<li class="hot"><a href="/c/2.html">第二章</a></li>'
        '<li><a href="/c/3.html">第三章</a></li>'
        '</ul>'
        '<div class="box"><p>甲</p><p>乙</p><span>丙</span></div>'
        '<h1>题</h1><p class="a">一</p><span>隔</span><p>二</p><i></i>'
        '</body></html>';

    test('默认段 nth-child/nth-of-type/last-child', () async {
      expect(
          await LegadoRule.getString(
              page, 'class.list@li:nth-child(2)@a@text', ctx()),
          '第二章');
      expect(
          await LegadoRule.getString(
              page, 'class.box@p:nth-of-type(2)@text', ctx()),
          '乙');
      expect(
          await LegadoRule.getString(
              page, 'class.list@li:last-child@a@href', ctx()),
          '/c/3.html');
      expect(
          await LegadoRule.getString(
              page, 'class.list@li:nth-child(odd)@a@text', ctx()),
          '第一章');
      final odds = await LegadoRule.getStringList(
          page, 'class.list@li:nth-child(2n+1)@a@text', ctx());
      expect(odds, ['第一章', '第三章']);
    });

    test('@css: eq/lt/gt/first/last/only-child/empty', () async {
      expect(
          await LegadoRule.getString(
              page, '@css:.list li:eq(1) a@text', ctx()),
          '第二章');
      expect(
          await LegadoRule.getString(
              page, '@css:.list li:eq(-1) a@text', ctx()),
          '第三章');
      final lt = await LegadoRule.getElements(
          page, '@css:.list li:lt(2)', ctx());
      expect(lt.length, 2);
      final gt = await LegadoRule.getElements(
          page, '@css:.list li:gt(0)', ctx());
      expect(gt.length, 2);
      expect(
          await LegadoRule.getString(
              page, '@css:.list li:first a@text', ctx()),
          '第一章');
      expect(
          await LegadoRule.getString(
              page, '@css:.list li:last a@text', ctx()),
          '第三章');
      expect(
          await LegadoRule.getString(
              page, '@css:.box span:only-of-type@text', ctx()),
          '丙');
      final empty =
          await LegadoRule.getElements(page, '@css:i:empty', ctx());
      expect(empty.length, 1);
    });

    test('not/has/contains/matches 与兄弟/并集', () async {
      final notHot = await LegadoRule.getElements(
          page, 'class.list@li:not(.hot)', ctx());
      expect(notHot.length, 2);
      final hasSpan = await LegadoRule.getElements(
          page, '@css:.list li:has(span)', ctx());
      expect(hasSpan.length, 1);
      final notHas = await LegadoRule.getElements(
          page, 'class.list@li:not(:has(span))', ctx());
      expect(notHas.length, 2);
      expect(
          await LegadoRule.getString(
              page, '@css:a:contains(第二)@href', ctx()),
          '/c/2.html');
      expect(
          await LegadoRule.getString(
              page, 'a:matches(第.章)@href', ctx()),
          '/c/1.html');
      expect(
          await LegadoRule.getString(page, 'h1+p@text', ctx()), '一');
      final sib = await LegadoRule.getElements(page, 'h1~p', ctx());
      expect(sib.length, 2);
      final union =
          await LegadoRule.getElements(page, '@css:h1, .box span', ctx());
      expect(union.length, 2);
    });

    test('属性 ~= 正则（jsoup 口径）', () async {
      expect(
          await LegadoRule.getString(
              page, r'a[href~=/c/[23]\.html]@text', ctx()),
          '第二章');
    });
  });

  group('元素对象 result 标记', () {
    test('选择器段后接 JS 给元素集，提取器段给字符串', () async {
      Object? seen;
      final c = RuleContext(baseUrl: 'https://example.com/')
        ..jsEval = (js, result, ctx) async {
          seen = result;
          return 'ok';
        };
      await LegadoRule.getString(
          html, 'class.bookbox<js>result</js>', c);
      expect(seen, isA<List>());
      final first = (seen as List).first;
      expect(first, isA<Map>());
      expect((first as Map)['__legadoElement'].toString(),
          contains('斗破苍穹'));
      await LegadoRule.getString(
          html, 'class.title@text<js>result</js>', c);
      expect(seen, '斗破苍穹');
    });

    test('elementToHtml 保 outerHtml', () async {
      final els = await LegadoRule.getElements(html, 'class.bookbox', ctx());
      expect(LegadoRule.elementToHtml(els.first), contains('bookbox'));
      expect(LegadoRule.elementToHtml('纯文本'), '纯文本');
    });
  });

  group('模板与变量', () {
    test('@put/@get', () async {
      final c = ctx();
      final v = await LegadoRule.getString(
          html, 'class.title@text@put:{t:class.title@text}', c);
      expect(v, '斗破苍穹');
      expect(await LegadoRule.getString(html, '@get:{t}', c), '斗破苍穹');
    });

    test('相对地址补全', () {
      expect(LegadoRule.resolveUrl('https://a.com/x/y.html', '/z.html'),
          'https://a.com/z.html');
      expect(LegadoRule.resolveUrl('https://a.com/x/y.html', 'z.html'),
          'https://a.com/x/z.html');
      expect(LegadoRule.resolveUrl('https://a.com/x/', '//b.com/i.jpg'),
          'https://b.com/i.jpg');
    });

    test('选项地址补全不破坏 headers 后缀', () {
      expect(
        LegadoRule.resolveUrl(
          'https://a.com/x/',
          'cover.jpg,{"headers":{"Referer":"https://a.com/"}}',
        ),
        'https://a.com/x/cover.jpg,{"headers":{"Referer":"https://a.com/"}}',
      );
      expect(
        LegadoRule.resolveUrl('https://a.com/x/', 'magnet:?xt=urn:btih:abc'),
        'magnet:?xt=urn:btih:abc',
      );
    });

    test('Java 正则内联标志', () async {
      expect(
          await LegadoRule.getString(
              'Hello World', r'##(?i)hello##你好', ctx()),
          '你好 World');
      expect(
          await LegadoRule.getString('a1b2', r'##\p{L}##', ctx()), '12');
    });
  });
}
