import 'dart:async' show unawaited;
import 'dart:convert' show utf8;
import 'dart:io' show File;

import 'package:crypto/crypto.dart' show sha1;
import 'package:ds_player/services/book/legado_http.dart';
import 'package:ds_player/services/book/legado_js.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_rule.dart';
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
    Map<String, String>? vars,
  }) {
    return RuleContext(baseUrl: baseUrl, jsVars: jsVars, vars: vars)
      ..jsEval = LegadoJs.evaluator(source: source, content: content);
  }

  // ===== 搜索 =====

  /// 单源搜索一页。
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
    return _parseBookList(source, text, finalUrl, 'ruleSearch',
        jsVars: {'key': keyword, 'page': page});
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
    final source = book.source;
    final (text, finalUrl) = await LegadoHttp.fetch(
      source,
      book.bookUrl,
      timeout: _sourceTimeout,
    );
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
      };

  // ===== 目录 =====

  static Future<List<LegadoChapter>> fetchToc(LegadoBook book) async {
    final source = book.source;
    var url = book.tocUrl.isNotEmpty ? book.tocUrl : book.bookUrl;
    final chapters = <LegadoChapter>[];
    final seenUrls = <String>{};
    final vars = <String, String>{};
    for (var page = 0; page < 50; page++) {
      final (text, finalUrl) =
          await LegadoHttp.fetch(source, url, timeout: _sourceTimeout);
      final ctx = _ctx(source, finalUrl, text,
          jsVars: {'book': _bookJsVars(book)}, vars: vars);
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
        final isVolume =
            (await field('isVolume')).toLowerCase() == 'true';
        if (chapterUrl.isNotEmpty && !seenUrls.add(chapterUrl)) continue;
        chapters.add(LegadoChapter(
          title: title,
          url: chapterUrl,
          isVolume: isVolume,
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
    return _maybeReverse(chapters);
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
    final vars = <String, String>{};
    final seenUrls = <String>{url};
    for (var page = 0; page < 20; page++) {
      final (text, finalUrl) =
          await LegadoHttp.fetch(source, url, timeout: _sourceTimeout);
      final ctx = _ctx(source, finalUrl, text, vars: vars, jsVars: {
        'book': _bookJsVars(book),
        'chapter': {
          'title': chapter.title,
          'url': chapter.url,
          'index': index,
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
      var content = LegadoRule.htmlToText(maximal.join('\n'));
      final replace = source.rule('ruleContent', 'replaceRegex');
      if (replace.isNotEmpty) {
        try {
          content = await LegadoRule.getString(content, replace, ctx);
        } catch (_) {}
      }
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
    final book = LegadoBook(
      source: source,
      name: item.vodName,
      author: item.author,
      coverUrl: item.vodPic,
      bookUrl: meta['bookUrl']?.toString() ?? item.vodId,
      tocUrl: meta['tocUrl']?.toString() ?? '',
    );
    final content = await fetchContent(
      source,
      book,
      LegadoChapter(
        title: index < names.length ? names[index] : '',
        url: urls[index],
      ),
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
            LegadoChapter(
              title: index + 1 < names.length ? names[index + 1] : '',
              url: urls[index + 1],
            ),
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
