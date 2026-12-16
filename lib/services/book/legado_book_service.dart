import 'dart:async' show unawaited;
import 'dart:convert' show utf8;
import 'dart:io' show File;

import 'package:crypto/crypto.dart' show sha1;
import 'package:ds_player/services/book/legado_content_image.dart';
import 'package:ds_player/services/book/legado_http.dart';
import 'package:ds_player/services/book/legado_js.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_rule.dart';
import 'package:ds_player/services/book/legado_state_store.dart';
import 'package:ds_player/services/book/legado_source_service.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:path/path.dart' as path;

/// 书源业务：多源搜索、发现、详情、目录、正文、入书架、换源。
/// 在线书入书架后章节正文逐章缓存到本地文件（与本地书同一套
/// 阅读器），读过的章断网也能看。
abstract final class LegadoBookService {
  static const _searchConcurrency = 10;
  static const _sourceTimeout = Duration(seconds: 15);

  // ===== URL 构建 =====

  /// 搜索/发现地址模板：{{key}} {{page}} {{表达式}} <页1,页2+>。
  static Future<String> buildUrl(
    LegadoSource source,
    String template, {
    String key = '',
    int page = 1,
  }) async {
    var url = template.trim();
    // <a,b> 分页形态：第一页用 a，其余用 b
    url = url.replaceAllMapped(RegExp(r'<([^<>]*),([^<>]*)>'), (m) {
      return page <= 1 ? m.group(1)! : m.group(2)!;
    });
    url = url.replaceAll(
      '{{key}}',
      LegadoHttp.encodeKeyword(key, template),
    );
    url = url.replaceAll('{{page}}', '$page');
    // 其余 {{表达式}} 交 JS 求值（page/key 变量在场）
    if (url.contains('{{')) {
      final ctx = RuleContext(
        baseUrl: source.url,
        vars: LegadoStateStore.varsFor(source.key),
        jsVars: {'key': key, 'page': page},
      )..jsEval = LegadoJs.evaluator(source: source, content: '');
      url = await LegadoRule.getString('', url, ctx);
    }
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      // 相对地址补源站根；选项后缀 ,{...} 保留在尾
      final (bare, option) = LegadoHttp.splitOption(url);
      final resolved = LegadoRule.resolveUrl(
        source.url.endsWith('/') ? source.url : '${source.url}/',
        bare,
      );
      url = option.isEmpty ? resolved : '$resolved,${JsonUtils.encode(option)}';
    }
    return url;
  }

  static RuleContext _ctx(
    LegadoSource source,
    String baseUrl,
    Object? content, {
    Map<String, Object?> jsVars = const {},
  }) {
    // vars 恒为按源落盘表：java.put/@put/source 变量/cache/登录头
    // 跨搜索→详情→目录→正文与重启共享
    return RuleContext(
      baseUrl: baseUrl,
      jsVars: jsVars,
      vars: LegadoStateStore.varsFor(source.key),
    )..jsEval = LegadoJs.evaluator(source: source, content: content);
  }

  // ===== 搜索 =====

  /// 单源搜索一页。精确搜索常被站方直接跳到书籍详情页
  /// （checkKeyWord 那类精确书名尤其），先判定详情直达，
  /// 命中按详情解析成一本书，不拿 bookList 规则套详情页。
  static Future<List<LegadoBook>> searchOne(
    LegadoSource source,
    String keyword, {
    int page = 1,
  }) async {
    final url = await buildUrl(source, source.searchUrl,
        key: keyword, page: page);
    final (text, finalUrl) = await LegadoHttp.fetch(
      source,
      url,
      timeout: _sourceTimeout,
    );
    return parseSearchResult(
      source,
      text,
      finalUrl,
      keyword,
      requestedUrl: url,
      page: page,
    );
  }

  /// 搜索响应解析：详情直达判定在前，普通列表在后。
  /// 强命中：重定向后的地址匹配 bookUrlPattern 且与搜索地址
  /// 不同路；弱命中：列表为空且详情规则取到的书名/作者与
  /// 关键词对得上（精确命中）。都不中走列表解析。
  static Future<List<LegadoBook>> parseSearchResult(
    LegadoSource source,
    String text,
    String finalUrl,
    String keyword, {
    String requestedUrl = '',
    int page = 1,
  }) async {
    final kw = keyword.trim();
    final redirected = requestedUrl.isNotEmpty &&
        _urlPath(finalUrl) != _urlPath(requestedUrl);
    if (redirected && _matchesBookUrlPattern(source, finalUrl)) {
      final book = await _parseBookInfo(
        LegadoBook(source: source, name: kw, bookUrl: finalUrl),
        text,
        finalUrl,
      );
      // 地址形态已是书籍详情页，详情字段取到多少算多少，
      // 书名没取到就用关键词占位（点进去 fetchInfo 再补）
      if (book.name.trim().isNotEmpty) return [book];
    }
    final books = await _parseBookList(source, text, finalUrl, 'ruleSearch',
        jsVars: {'key': keyword, 'page': page});
    if (books.isNotEmpty || kw.isEmpty) return books;
    // 列表为空再试详情：书名/作者与关键词互含才认，防把
    // 搜索页的标题/推荐位误当一本书塞进结果
    final book = await _parseBookInfo(
      LegadoBook(source: source, name: '', bookUrl: finalUrl),
      text,
      finalUrl,
    );
    final name = book.name.trim();
    final author = book.author.trim();
    bool hits(String v) =>
        v.isNotEmpty && (v.contains(kw) || (kw.length >= 2 && kw.contains(v)));
    if (hits(name) || hits(author)) {
      if (name.isEmpty) book.name = kw;
      return [book];
    }
    return books;
  }

  static String _urlPath(String url) {
    final (bare, _) = LegadoHttp.splitOption(url);
    final uri = Uri.tryParse(bare);
    if (uri == null) return bare;
    return '${uri.host}${uri.path}';
  }

  static bool _matchesBookUrlPattern(LegadoSource source, String url) {
    final pattern = source.bookUrlPattern.trim();
    if (pattern.isEmpty) return false;
    try {
      return RegExp(pattern).hasMatch(url);
    } catch (_) {
      return false;
    }
  }

  /// 多源并发搜索：结果逐源回调，[isCancelled] 为真即停发新请求。
  /// 返回 (完成源数, 总源数)。
  static Future<(int, int)> searchAll(
    String keyword, {
    required void Function(List<LegadoBook> books) onBatch,
    required void Function(int done, int total) onProgress,
    required bool Function() isCancelled,
  }) async {
    // 粘贴书籍链接：按 bookUrlPattern 认源直达详情（312 源），
    // 认到就只走匹配源，不再全源搜链接文本
    final kw = keyword.trim();
    if (kw.startsWith('http://') || kw.startsWith('https://')) {
      final matched = matchBookUrl(kw);
      if (matched.isNotEmpty) {
        var done = 0;
        for (final book in matched) {
          if (isCancelled()) break;
          try {
            final info = await fetchInfo(book);
            if (!isCancelled()) onBatch([info]);
          } catch (_) {}
          done++;
          onProgress(done, matched.length);
        }
        return (done, matched.length);
      }
    }
    final sources = LegadoSourceService.to.searchable;
    var done = 0;
    var next = 0;
    Future<void> worker() async {
      while (!isCancelled()) {
        final i = next++;
        if (i >= sources.length) return;
        try {
          final books = await searchOne(sources[i], keyword);
          if (!isCancelled() && books.isNotEmpty) onBatch(books);
        } catch (_) {
          // 单源失败跳过（源站失效/规则不支持都属常态）
        }
        done++;
        onProgress(done, sources.length);
      }
    }

    await Future.wait([
      for (var i = 0; i < _searchConcurrency; i++) worker(),
    ]);
    return (done, sources.length);
  }

  /// bookUrlPattern 认源：粘贴的书籍地址匹配哪些启用小说源。
  /// pattern 是正则（Java 式），坏 pattern 跳过不拖垮整批。
  static List<LegadoBook> matchBookUrl(String url) {
    final out = <LegadoBook>[];
    for (final source in LegadoSourceService.to.enabled) {
      if (source.type != 0) continue;
      final pattern = source.bookUrlPattern.trim();
      if (pattern.isEmpty) continue;
      try {
        if (RegExp(pattern).hasMatch(url)) {
          out.add(LegadoBook(source: source, name: url, bookUrl: url));
        }
      } catch (_) {}
    }
    return out;
  }

  // ===== 发现 =====

  /// 发现分类列表（JSON 数组 / 标题::地址 行 / JS 返回）。
  static Future<List<LegadoExploreItem>> exploreItems(
    LegadoSource source,
  ) async {
    var raw = source.exploreUrl.trim();
    if (raw.isEmpty) return const [];
    if (raw.toLowerCase().startsWith('@js:') || raw.contains('<js>')) {
      final ctx = _ctx(source, source.url, '');
      final v = await LegadoRule.getString('', raw, ctx);
      raw = v.trim();
    }
    final parsed = JsonUtils.parse(raw);
    if (parsed is List) {
      return [
        for (final e in parsed)
          if (e is Map && (e['title']?.toString() ?? '').isNotEmpty)
            LegadoExploreItem(
              title: e['title'].toString(),
              url: e['url']?.toString() ?? '',
            ),
      ];
    }
    final out = <LegadoExploreItem>[];
    for (final line in raw.split(RegExp(r'[\n;]'))) {
      final t = line.trim();
      if (t.isEmpty) continue;
      final i = t.indexOf('::');
      if (i > 0) {
        out.add(LegadoExploreItem(
          title: t.substring(0, i).trim(),
          url: t.substring(i + 2).trim(),
        ));
      }
    }
    return out;
  }

  static Future<List<LegadoBook>> exploreBooks(
    LegadoSource source,
    LegadoExploreItem item, {
    int page = 1,
  }) async {
    if (item.url.isEmpty) return const [];
    final url = await buildUrl(source, item.url, page: page);
    final (text, finalUrl) =
        await LegadoHttp.fetch(source, url, timeout: _sourceTimeout);
    final section =
        source.rule('ruleExplore', 'bookList').isNotEmpty
            ? 'ruleExplore'
            : 'ruleSearch';
    return _parseBookList(source, text, finalUrl, section,
        jsVars: {'page': page});
  }

  // ===== 列表解析（搜索/发现共用） =====

  static Future<List<LegadoBook>> _parseBookList(
    LegadoSource source,
    String text,
    String baseUrl,
    String section, {
    Map<String, Object?> jsVars = const {},
  }) async {
    final ctx = _ctx(source, baseUrl, text, jsVars: jsVars);
    final listRule = source.rule(section, 'bookList');
    if (listRule.isEmpty) return const [];
    final elements = await LegadoRule.getElements(text, listRule, ctx);
    final books = <LegadoBook>[];
    for (final el in elements) {
      Future<String> field(String name, {bool isUrl = false}) {
        final rule = source.rule(section, name);
        if (rule.isEmpty) return Future.value('');
        return LegadoRule.getString(el, rule, ctx, isUrl: isUrl)
            .catchError((_) => '');
      }

      final name = await field('name');
      if (name.isEmpty) continue;
      var bookUrl = await field('bookUrl', isUrl: true);
      if (bookUrl.isEmpty) bookUrl = baseUrl;
      books.add(LegadoBook(
        source: source,
        name: name,
        author: await field('author'),
        coverUrl: await field('coverUrl', isUrl: true),
        intro: await field('intro'),
        kind: await field('kind'),
        lastChapter: await field('lastChapter'),
        wordCount: await field('wordCount'),
        bookUrl: bookUrl,
      ));
    }
    return books;
  }

  // ===== 详情 =====

  /// 拉详情补全字段并定位目录地址。失败抛 [LegadoException]。
  static Future<LegadoBook> fetchInfo(LegadoBook book) async {
    final (text, finalUrl) = await LegadoHttp.fetch(
      book.source,
      book.bookUrl,
      timeout: _sourceTimeout,
    );
    return _parseBookInfo(book, text, finalUrl);
  }

  /// 详情页解析（fetchInfo 与搜索详情直达共用，不重复拉页）。
  static Future<LegadoBook> _parseBookInfo(
    LegadoBook book,
    String text,
    String finalUrl,
  ) async {
    final source = book.source;
    final ctx = _ctx(source, finalUrl, text, jsVars: {
      'book': _bookJsVars(book),
    });
    final init = source.rule('ruleBookInfo', 'init');
    Object? content = text;
    if (init.isNotEmpty) {
      final els = await LegadoRule.getElements(text, init, ctx);
      if (els.isNotEmpty) content = els.first;
    }
    Future<String> field(String name, {bool isUrl = false}) async {
      final rule = source.rule('ruleBookInfo', name);
      if (rule.isEmpty) return '';
      try {
        return await LegadoRule.getString(content, rule, ctx, isUrl: isUrl);
      } catch (_) {
        return '';
      }
    }

    final name = await field('name');
    if (name.isNotEmpty) book.name = name;
    final author = await field('author');
    if (author.isNotEmpty) book.author = author;
    final cover = await field('coverUrl', isUrl: true);
    if (cover.isNotEmpty) book.coverUrl = cover;
    final intro = await field('intro');
    if (intro.isNotEmpty) book.intro = LegadoRule.htmlToText(intro);
    final kind = await field('kind');
    if (kind.isNotEmpty) book.kind = kind;
    final last = await field('lastChapter');
    if (last.isNotEmpty) book.lastChapter = last;
    final wordCount = await field('wordCount');
    if (wordCount.isNotEmpty) book.wordCount = wordCount;
    var tocUrl = await field('tocUrl', isUrl: true);
    if (tocUrl.isEmpty) tocUrl = finalUrl;
    book.tocUrl = tocUrl;
    // 展示字段透传：downloadUrls（多地址换行/逗号分隔或 JSON 数组）、
    // canReName（true/1）
    final downloadRule = source.rule('ruleBookInfo', 'downloadUrls');
    if (downloadRule.isNotEmpty) {
      try {
        final list =
            await LegadoRule.getStringList(content, downloadRule, ctx);
        final urls = <String>[];
        for (final item in list) {
          final parsed = JsonUtils.parse(item);
          if (parsed is List) {
            urls.addAll(parsed.map((e) => e.toString()));
          } else {
            urls.addAll(item.split(RegExp(r'[\n,]')));
          }
        }
        book.downloadUrls = [
          for (final u in urls)
            if (u.trim().isNotEmpty)
              LegadoRule.resolveUrl(finalUrl, u.trim()),
        ];
      } catch (_) {}
    }
    final canReName = (await field('canReName')).trim().toLowerCase();
    if (canReName.isNotEmpty) {
      book.canReName = canReName == 'true' || canReName == '1';
    }
    return book;
  }

  static Map<String, Object?> _bookJsVars(LegadoBook book) => {
        'name': book.name,
        'author': book.author,
        'origin': book.source.url,
        'originName': book.source.name,
        'bookUrl': book.bookUrl,
        'tocUrl': book.tocUrl,
        'coverUrl': book.coverUrl,
        'intro': book.intro,
        'kind': book.kind,
        'lastChapter': book.lastChapter,
        'downloadUrls': book.downloadUrls,
        'canReName': book.canReName,
      };

  // ===== 目录 =====

  static Future<List<LegadoChapter>> fetchToc(LegadoBook book) async {
    final source = book.source;
    var url = book.tocUrl.isNotEmpty ? book.tocUrl : book.bookUrl;
    final chapters = <LegadoChapter>[];
    final seenUrls = <String>{};
    // preUpdateJs（14 源）：拉目录前先执行（常用来刷新 token/变量、
    // java.refreshTocUrl 改目录地址），失败不挡目录本身
    final preUpdateJs = source.rule('ruleToc', 'preUpdateJs');
    if (preUpdateJs.isNotEmpty) {
      // 清旧书残留的刷新地址，只认本次 preUpdateJs 写的
      LegadoStateStore.varsFor(source.key).remove('__tocUrl');
      try {
        final ctx = _ctx(source, url, '',
            jsVars: {'book': _bookJsVars(book)});
        await LegadoRule.getString('', _asJsRule(preUpdateJs), ctx);
        final refreshed = ctx.vars['__tocUrl']?.trim() ?? '';
        if (refreshed.isNotEmpty && refreshed != url) {
          url = refreshed;
          book.tocUrl = refreshed;
        }
      } catch (_) {}
    }
    for (var page = 0; page < 50; page++) {
      final (text, finalUrl) =
          await LegadoHttp.fetch(source, url, timeout: _sourceTimeout);
      final ctx = _ctx(source, finalUrl, text,
          jsVars: {'book': _bookJsVars(book)});
      final listRule = source.rule('ruleToc', 'chapterList');
      if (listRule.isEmpty) break;
      final elements = await LegadoRule.getElements(text, listRule, ctx);
      var added = 0;
      for (final el in elements) {
        Future<String> field(String name, {bool isUrl = false}) async {
          final rule = source.rule('ruleToc', name);
          if (rule.isEmpty) return '';
          try {
            return await LegadoRule.getString(el, rule, ctx, isUrl: isUrl);
          } catch (_) {
            return '';
          }
        }

        final title = await field('chapterName');
        if (title.isEmpty) continue;
        final chapterUrl = await field('chapterUrl', isUrl: true);
        bool truthy(String v) {
          final t = v.trim().toLowerCase();
          return t == 'true' || t == '1';
        }

        final isVolume = truthy(await field('isVolume'));
        if (chapterUrl.isNotEmpty && !seenUrls.add(chapterUrl)) continue;
        chapters.add(LegadoChapter(
          title: title,
          url: chapterUrl,
          isVolume: isVolume,
          // 展示字段透传：VIP/付费徽标 + 更新时间副行
          isVip: truthy(await field('isVip')),
          isPay: truthy(await field('isPay')),
          updateTime: (await field('updateTime')).trim(),
        ));
        added++;
      }
      final nextRule = source.rule('ruleToc', 'nextTocUrl');
      if (nextRule.isEmpty || added == 0) break;
      String next;
      try {
        next = await LegadoRule.getString(text, nextRule, ctx, isUrl: true);
      } catch (_) {
        break;
      }
      if (next.isEmpty || next == finalUrl || next == url) break;
      url = next;
    }
    if (chapters.isEmpty) {
      throw LegadoException('目录为空，书源规则可能已失效');
    }
    // formatJs（6 源）：目录格式化 JS，result=章节表，返回改后表
    // （改标题/删广告章/补标记）；执行失败或返回空保留原目录
    var result = chapters;
    final formatJs = source.rule('ruleToc', 'formatJs');
    if (formatJs.isNotEmpty) {
      try {
        final ctx = _ctx(source, url, '',
            jsVars: {'book': _bookJsVars(book)});
        result = await applyTocFormatJs(chapters, formatJs, ctx);
      } catch (_) {}
    }
    return _maybeReverse(result);
  }

  /// JS 字段（formatJs/preUpdateJs）常是裸 JS，补 @js: 前缀执行。
  static String _asJsRule(String rule) {
    final t = rule.trim();
    final lower = t.toLowerCase();
    if (lower.startsWith('@js:') || t.contains('<js>')) return t;
    return '@js:$t';
  }

  /// formatJs 执行：章节表以 result 注入（title/url/isVolume/
  /// isVip/isPay/updateTime/index），返回表逐项映射回模型，
  /// 缺字段按同下标原章兜底；返回空/非表保留原目录。
  static Future<List<LegadoChapter>> applyTocFormatJs(
    List<LegadoChapter> chapters,
    String formatJs,
    RuleContext ctx,
  ) async {
    final input = [
      for (var i = 0; i < chapters.length; i++)
        {
          'title': chapters[i].title,
          'url': chapters[i].url,
          'isVolume': chapters[i].isVolume,
          'isVip': chapters[i].isVip,
          'isPay': chapters[i].isPay,
          'updateTime': chapters[i].updateTime,
          'index': i,
        },
    ];
    final out =
        await LegadoRule.getElements(input, _asJsRule(formatJs), ctx);
    if (out.isEmpty) return chapters;
    bool truthy(Object? v) =>
        v == true || v?.toString().toLowerCase() == 'true' || v == 1;
    final result = <LegadoChapter>[];
    for (var i = 0; i < out.length; i++) {
      final item = out[i];
      final fallback = i < chapters.length ? chapters[i] : null;
      if (item is Map) {
        final title = (item['title'] ?? item['name'] ??
                item['chapterName'] ?? fallback?.title ?? '')
            .toString();
        if (title.isEmpty) continue;
        result.add(LegadoChapter(
          title: title,
          url: (item['url'] ?? item['chapterUrl'] ?? fallback?.url ?? '')
              .toString(),
          isVolume: item.containsKey('isVolume')
              ? truthy(item['isVolume'])
              : (fallback?.isVolume ?? false),
          isVip: item.containsKey('isVip')
              ? truthy(item['isVip'])
              : (fallback?.isVip ?? false),
          isPay: item.containsKey('isPay')
              ? truthy(item['isPay'])
              : (fallback?.isPay ?? false),
          updateTime:
              (item['updateTime'] ?? fallback?.updateTime ?? '').toString(),
        ));
      } else if (item != null && item.toString().isNotEmpty) {
        result.add(LegadoChapter(
          title: item.toString(),
          url: fallback?.url ?? '',
          isVolume: fallback?.isVolume ?? false,
          isVip: fallback?.isVip ?? false,
          isPay: fallback?.isPay ?? false,
          updateTime: fallback?.updateTime ?? '',
        ));
      }
    }
    return result.isEmpty ? chapters : result;
  }

  /// 目录倒序（最新章节在前）时翻正：按「第N章」数字整体趋势判。
  static List<LegadoChapter> _maybeReverse(List<LegadoChapter> chapters) {
    final nums = <int>[];
    final re = RegExp(r'第\s*(\d+)\s*[章节回]');
    for (final c in chapters) {
      final m = re.firstMatch(c.title);
      if (m != null) nums.add(int.parse(m.group(1)!));
    }
    if (nums.length < 10) return chapters;
    var desc = 0;
    var asc = 0;
    for (var i = 1; i < nums.length; i++) {
      if (nums[i] < nums[i - 1]) desc++;
      if (nums[i] > nums[i - 1]) asc++;
    }
    return desc > asc * 3 ? chapters.reversed.toList() : chapters;
  }

  // ===== 正文 =====

  static Future<String> fetchContent(
    LegadoSource source,
    LegadoBook book,
    LegadoChapter chapter,
    int index,
  ) async {
    var url = chapter.url;
    if (url.isEmpty) throw LegadoException('章节地址为空');
    final parts = <String>[];
    final seenUrls = <String>{url};
    // imageStyle（367 源）：FULL 满宽/TEXT 行内小图/默认居中限宽，
    // 正文 <img> 保留成占位行，阅读器渲染（不再丢插图）
    final imageStyle = LegadoContentImage.parseStyle(
      source.rule('ruleContent', 'imageStyle'),
    );
    for (var page = 0; page < 20; page++) {
      final (text, finalUrl) =
          await LegadoHttp.fetch(source, url, timeout: _sourceTimeout);
      final ctx = _ctx(source, finalUrl, text, jsVars: {
        'book': _bookJsVars(book),
        'chapter': {
          'title': chapter.title,
          'url': chapter.url,
          'index': index,
          'isVip': chapter.isVip,
          'isPay': chapter.isPay,
          'updateTime': chapter.updateTime,
        },
      });
      final rule = source.rule('ruleContent', 'content');
      if (rule.isEmpty) throw LegadoException('书源没有正文规则');
      // 正文规则常命中多段（如 //td[@id='text']/p[...] 一百多段），
      // 全部拼接，只取第一段会只剩简介/标题（0.0.39 定罪修复）；
      // 嵌套命中（外层容器含内层全文）只留最外层防重复
      final rawList = await LegadoRule.getStringList(text, rule, ctx);
      final maximal = rawList.length > 400
          ? rawList
          : [
              for (final v in rawList)
                if (!rawList.any(
                    (o) => o.length > v.length && o.contains(v)))
                  v,
            ];
      var content = LegadoRule.htmlToText(
        maximal.join('\n'),
        keepImages: true,
        imageStyle: imageStyle,
        baseUrl: finalUrl,
      );
      final replace = source.rule('ruleContent', 'replaceRegex');
      if (replace.isNotEmpty) {
        try {
          content = await LegadoRule.getString(content, replace, ctx);
        } catch (_) {}
      }
      content =
          LegadoContentImage.normalizeTextImages(content, imageStyle);
      if (content.trim().isNotEmpty) parts.add(content.trim());
      final nextRule = source.rule('ruleContent', 'nextContentUrl');
      if (nextRule.isEmpty) break;
      String next;
      try {
        next = await LegadoRule.getString(text, nextRule, ctx, isUrl: true);
      } catch (_) {
        break;
      }
      if (next.isEmpty || next == finalUrl || !seenUrls.add(next)) break;
      // 下一页若已是下一章（标题含下一章字样且地址变化大）由源规则
      // 自己区分；这里只防死循环，页数上限兜底
      url = next;
    }
    final joined = parts.join('\n');
    if (joined.trim().isEmpty) {
      throw LegadoException('正文为空，书源规则可能已失效');
    }
    return joined;
  }

  // ===== 入书架 / 章节缓存 / 换源 =====

  static String shelfKeyOf(LegadoBook book) =>
      sha1.convert(utf8.encode('legado:${book.source.url}:${book.bookUrl}'))
          .toString();

  static File _chaptersFile(String key) => File(
        path.join(NovelDownloadService.bookDir(key).path, 'legado_chapters.json'),
      );

  /// 加入书架（已存在则更新目录）。返回书架条目。
  static Future<NovelShelfItem> addToShelf(
    LegadoBook book,
    List<LegadoChapter> chapters, {
    int lastReadChapter = 0,
    double lastReadRatio = 0,
  }) async {
    final key = shelfKeyOf(book);
    final service = NovelDownloadService.to;
    final existing = service.items[key];
    final names = [for (final c in chapters) c.title];
    final statuses = [
      for (var i = 0; i < chapters.length; i++)
        NovelDownloadService.hasChapter(key, i)
            ? ChapterStatus.done
            : ChapterStatus.pending,
    ];
    await NovelDownloadService.writeChapterMeta(key, names, statuses);
    await _chaptersFile(key).writeAsString(
      JsonUtils.encode({
        'sourceUrl': book.source.url,
        'bookUrl': book.bookUrl,
        'tocUrl': book.tocUrl,
        'urls': [for (final c in chapters) c.url],
        // 展示字段随目录落盘，重启/缺章抓取不丢
        'downloadUrls': book.downloadUrls,
        'canReName': book.canReName,
        'chapters': [
          for (final c in chapters)
            {
              'isVolume': c.isVolume,
              'isVip': c.isVip,
              'isPay': c.isPay,
              'updateTime': c.updateTime,
            },
        ],
      }),
      flush: true,
    );
    final item = NovelShelfItem(
      key: key,
      site: {
        'legado': true,
        'sourceUrl': book.source.url,
        'sourceName': book.source.name,
        'bookUrl': book.bookUrl,
        'downloadUrls': book.downloadUrls,
        'canReName': book.canReName,
      },
      vodId: book.bookUrl,
      vodName: book.name,
      // 已有封面（含联网补的本地封面）不被空封面冲掉
      vodPic: book.coverUrl.isNotEmpty
          ? book.coverUrl
          : (existing?.vodPic ?? ''),
      author: book.author,
      kind: ShelfKind.legado,
      chapterTotal: chapters.length,
      lineIndex: 0,
      chapterStatus: statuses,
      status: 'partial',
      lastReadChapter:
          existing?.lastReadChapter ?? lastReadChapter,
      lastReadRatio: existing?.lastReadRatio ?? lastReadRatio,
      shelfTime: existing?.shelfTime ??
          DateTime.now().millisecondsSinceEpoch,
    );
    service.upsertShelfItem(item);
    return item;
  }

  /// 阅读器缺章时抓取并缓存。成功返回正文。
  static Future<String> fetchAndCacheChapter(
    NovelShelfItem item,
    int index,
  ) async {
    final metaRaw = await _chaptersFile(item.key).readAsString();
    final meta = JsonUtils.parseMap(metaRaw);
    if (meta == null) throw LegadoException('章节信息丢失，请重新加入书架');
    final sourceUrl = meta['sourceUrl']?.toString() ?? '';
    final source = LegadoSourceService.to.byUrl(sourceUrl);
    if (source == null) {
      throw LegadoException('原书源已被删除，请重新导入书源或换源');
    }
    final urls = (meta['urls'] as List?)?.map((e) => e.toString()).toList() ??
        const <String>[];
    if (index < 0 || index >= urls.length) {
      throw LegadoException('章节不存在');
    }
    final names = NovelDownloadService.loadChapterNames(item.key);
    final chapterMeta = (meta['chapters'] as List?) ?? const [];
    LegadoChapter chapterAt(int i) {
      final m = i < chapterMeta.length && chapterMeta[i] is Map
          ? Map<String, dynamic>.from(chapterMeta[i] as Map)
          : const <String, dynamic>{};
      return LegadoChapter(
        title: i < names.length ? names[i] : '',
        url: urls[i],
        isVolume: m['isVolume'] == true,
        isVip: m['isVip'] == true,
        isPay: m['isPay'] == true,
        updateTime: m['updateTime']?.toString() ?? '',
      );
    }

    final book = LegadoBook(
      source: source,
      name: item.vodName,
      author: item.author,
      coverUrl: item.vodPic,
      bookUrl: meta['bookUrl']?.toString() ?? item.vodId,
      tocUrl: meta['tocUrl']?.toString() ?? '',
      downloadUrls: (meta['downloadUrls'] as List?)
              ?.map((e) => e.toString())
              .toList() ??
          const [],
      canReName: meta['canReName'] == true,
    );
    final content = await fetchContent(
      source,
      book,
      chapterAt(index),
      index,
    );
    await NovelDownloadService.chapterFile(item.key, index)
        .writeAsString(content, flush: true);
    NovelDownloadService.to.markChapterCached(item.key, index);
    // 预取下一章（失败静默）
    if (index + 1 < urls.length &&
        !NovelDownloadService.hasChapter(item.key, index + 1)) {
      unawaited(() async {
        try {
          final next = await fetchContent(
            source,
            book,
            chapterAt(index + 1),
            index + 1,
          );
          await NovelDownloadService.chapterFile(item.key, index + 1)
              .writeAsString(next, flush: true);
          NovelDownloadService.to.markChapterCached(item.key, index + 1);
        } catch (_) {}
      }());
    }
    return content;
  }

  /// 换源候选：其它启用源搜同名书，作者相符优先。
  static Future<List<LegadoBook>> switchCandidates(
    NovelShelfItem item, {
    required bool Function() isCancelled,
    required void Function(List<LegadoBook> books) onBatch,
  }) async {
    final currentSourceUrl = item.site['sourceUrl']?.toString() ?? '';
    final found = <LegadoBook>[];
    await searchAll(
      item.vodName,
      isCancelled: isCancelled,
      onProgress: (_, _) {},
      onBatch: (books) {
        final matched = books.where((b) {
          if (b.source.url == currentSourceUrl) return false;
          if (b.name.trim() != item.vodName.trim()) return false;
          if (item.author.isEmpty || b.author.isEmpty) return true;
          return b.author.contains(item.author) ||
              item.author.contains(b.author);
        }).toList();
        if (matched.isNotEmpty) {
          found.addAll(matched);
          onBatch(matched);
        }
      },
    );
    return found;
  }

  /// 执行换源：新源入书架承接进度，旧条目移除。
  static Future<NovelShelfItem> switchSource(
    NovelShelfItem old,
    LegadoBook candidate,
  ) async {
    final book = await fetchInfo(candidate);
    final chapters = await fetchToc(book);
    final chapter = old.lastReadChapter.clamp(0, chapters.length - 1);
    final item = await addToShelf(
      book,
      chapters,
      lastReadChapter: chapter,
      lastReadRatio: old.lastReadRatio,
    );
    if (item.key != old.key) {
      await NovelDownloadService.to.remove(old.key);
    }
    return item;
  }
}
