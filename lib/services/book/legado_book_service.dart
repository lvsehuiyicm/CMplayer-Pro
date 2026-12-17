import 'dart:async' show Completer, Timer, unawaited;
import 'dart:convert' show utf8;
import 'dart:io' show File;

import 'package:crypto/crypto.dart' show sha1;
import 'package:ds_player/services/book/legado_content_image.dart';
import 'package:ds_player/services/book/legado_http.dart';
import 'package:ds_player/services/book/legado_js.dart';
import 'package:ds_player/services/book/legado_media.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_rule.dart';
import 'package:ds_player/services/book/legado_webview.dart';
import 'package:ds_player/services/book/legado_state_store.dart';
import 'package:ds_player/services/book/legado_source_service.dart';
import 'package:ds_player/services/book/reader_extras_service.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:path/path.dart' as path;

/// 书源业务：多源搜索、发现、详情、目录、正文、入书架、换源。
/// 在线书入书架后章节正文逐章缓存到本地文件（与本地书同一套
/// 阅读器），读过的章断网也能看。
/// interactive 约定：单点用户动作（点详情/章节）默认 true，
/// 脚本 startBrowser 可弹可见浏览器；批量入口（校验/搜书/
/// 换源候选/补封面/预取下一章）必须传 false 抑制弹窗，
/// startBrowserAwait 回落无头渲染。isCancelled 推页前复查。
/// cancelToken 真取消底层（dio 断连/渲染出队/浏览器不推页），
/// 停止/超时/退出都走它，不再靠 .timeout 放弃等待。
abstract final class LegadoBookService {
  /// 全局批量闸门：搜书/校验/补封面/换源共用 10 个槽位。
  /// 旧一轮已取消但底层还在退场时，新一轮排队等槽位，
  /// 并发永不超设计（审计严重项）。
  static final batchGate = _BatchGate(10);
  static const _searchConcurrency = 10;
  static const _sourceTimeout = Duration(seconds: 15);

  // ===== URL 构建 =====

  /// 搜索/发现地址模板：{{key}} {{page}} {{表达式}} <页1,页2+>。
  static Future<String> buildUrl(
    LegadoSource source,
    String template, {
    String key = '',
    int page = 1,
    bool interactive = true,
    bool Function()? isCancelled,
    LegadoWebViewCancelToken? cancelToken,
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
      )..jsEval = LegadoJs.evaluator(
          source: source,
          content: '',
          interactive: interactive,
          isCancelled: isCancelled,
          cancelToken: cancelToken,
        );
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
    bool interactive = true,
    bool Function()? isCancelled,
    LegadoWebViewCancelToken? cancelToken,
    void Function(List<Map<String, Object?>> opens)? onOpenRequests,
  }) {
    // vars 恒为按源落盘表：java.put/@put/source 变量/cache/登录头
    // 跨搜索→详情→目录→正文与重启共享
    return RuleContext(
      baseUrl: baseUrl,
      jsVars: jsVars,
      vars: LegadoStateStore.varsFor(source.key),
    )..jsEval = LegadoJs.evaluator(
        source: source,
        content: content,
        interactive: interactive,
        isCancelled: isCancelled,
        cancelToken: cancelToken,
        onOpenRequests: onOpenRequests,
      );
  }

  // ===== 搜索 =====

  /// 单源搜索一页。精确搜索常被站方直接跳到书籍详情页
  /// （checkKeyWord 那类精确书名尤其），先判定详情直达，
  /// 命中按详情解析成一本书，不拿 bookList 规则套详情页。
  static Future<List<LegadoBook>> searchOne(
    LegadoSource source,
    String keyword, {
    int page = 1,
    bool interactive = true,
    bool Function()? isCancelled,
    LegadoWebViewCancelToken? cancelToken,
  }) async {
    final url = await buildUrl(source, source.searchUrl,
        key: keyword,
        page: page,
        interactive: interactive,
        isCancelled: isCancelled,
        cancelToken: cancelToken);
    final (text, finalUrl) = await LegadoHttp.fetch(
      source,
      url,
      timeout: _sourceTimeout,
      cancelToken: cancelToken,
    );
    return parseSearchResult(
      source,
      text,
      finalUrl,
      keyword,
      requestedUrl: url,
      page: page,
      interactive: interactive,
      isCancelled: isCancelled,
      cancelToken: cancelToken,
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
    bool interactive = true,
    bool Function()? isCancelled,
    LegadoWebViewCancelToken? cancelToken,
  }) async {
    final kw = keyword.trim();
    final redirected = requestedUrl.isNotEmpty &&
        _urlPath(finalUrl) != _urlPath(requestedUrl);
    if (redirected && _matchesBookUrlPattern(source, finalUrl)) {
      final book = await _parseBookInfo(
        LegadoBook(source: source, name: kw, bookUrl: finalUrl),
        text,
        finalUrl,
        interactive: interactive,
        isCancelled: isCancelled,
        cancelToken: cancelToken,
      );
      // 地址形态已是书籍详情页，详情字段取到多少算多少，
      // 书名没取到就用关键词占位（点进去 fetchInfo 再补）
      if (book.name.trim().isNotEmpty) return [book];
    }
    final books = await _parseBookList(source, text, finalUrl, 'ruleSearch',
        jsVars: {'key': keyword, 'page': page},
        interactive: interactive,
        isCancelled: isCancelled,
        cancelToken: cancelToken);
    if (books.isNotEmpty || kw.isEmpty) return books;
    // 列表为空再试详情：书名/作者与关键词互含才认，防把
    // 搜索页的标题/推荐位误当一本书塞进结果
    final book = await _parseBookInfo(
      LegadoBook(source: source, name: '', bookUrl: finalUrl),
      text,
      finalUrl,
      interactive: interactive,
      isCancelled: isCancelled,
      cancelToken: cancelToken,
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
  /// 返回 (完成源数, 总源数)。批量入口默认 interactive=false：
  /// 几百源逐个弹可见浏览器会把用户拦死，脚本要开浏览器
  /// 一律抑制/startBrowserAwait 回落无头渲染。
  static Future<(int, int)> searchAll(
    String keyword, {
    required void Function(List<LegadoBook> books) onBatch,
    required void Function(int done, int total) onProgress,
    required bool Function() isCancelled,
    bool interactive = false,
    LegadoWebViewCancelToken? cancelToken,
  }) async {
    bool cancelled() =>
        (cancelToken?.isCancelled ?? false) || isCancelled();
    // 粘贴书籍链接：按 bookUrlPattern 认源直达详情（312 源），
    // 认到就只走匹配源，不再全源搜链接文本
    final kw = keyword.trim();
    if (kw.startsWith('http://') || kw.startsWith('https://')) {
      final matched = matchBookUrl(kw);
      if (matched.isNotEmpty) {
        var done = 0;
        for (final book in matched) {
          if (cancelled()) break;
          try {
            final info = await fetchInfo(book,
                interactive: interactive,
                isCancelled: isCancelled,
                cancelToken: cancelToken);
            if (!cancelled()) onBatch([info]);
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
      while (!cancelled()) {
        final i = next++;
        if (i >= sources.length) return;
        // 全局闸门占槽：旧一轮底层未退场时新一轮排队，
        // 并发不超设计；单源总时限到点取消子令牌真断底层，
        // 等它退场才释放槽位（不再 .timeout 放弃等待）
        final child = LegadoWebViewCancelToken();
        if (cancelToken != null) {
          unawaited(cancelToken.onCancel.then((_) => child.cancel()));
        }
        try {
          final books = await batchGate.run(child, () async {
            final timer = Timer(
              const Duration(seconds: 45),
              child.cancel,
            );
            try {
              return await searchOne(sources[i], keyword,
                  interactive: interactive,
                  isCancelled: isCancelled,
                  cancelToken: child);
            } finally {
              timer.cancel();
            }
          });
          if (!cancelled() && books != null && books.isNotEmpty) {
            onBatch(books);
          }
        } catch (_) {
          // 单源失败跳过（源站失效/规则不支持都属常态）
        }
        if (!cancelled()) {
          done++;
          onProgress(done, sources.length);
        }
      }
    }

    await Future.wait([
      for (var i = 0; i < _searchConcurrency; i++) worker(),
    ]);
    return (done, sources.length);
  }

  /// bookUrlPattern 认源：粘贴的书籍地址匹配哪些启用源
  /// （含漫画/音频/文件/视频）。pattern 是正则（Java 式），
  /// 坏 pattern 跳过不拖垮整批。
  static List<LegadoBook> matchBookUrl(String url) {
    final out = <LegadoBook>[];
    for (final source in LegadoSourceService.to.enabled) {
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
    LegadoSource source, {
    bool interactive = true,
    bool Function()? isCancelled,
    LegadoWebViewCancelToken? cancelToken,
  }) async {
    var raw = source.exploreUrl.trim();
    if (raw.isEmpty) return const [];
    if (raw.toLowerCase().startsWith('@js:') || raw.contains('<js>')) {
      final ctx = _ctx(source, source.url, '',
          interactive: interactive,
          isCancelled: isCancelled,
          cancelToken: cancelToken);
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
    bool interactive = true,
    bool Function()? isCancelled,
    LegadoWebViewCancelToken? cancelToken,
  }) async {
    if (item.url.isEmpty) return const [];
    final url = await buildUrl(source, item.url,
        page: page,
        interactive: interactive,
        isCancelled: isCancelled,
        cancelToken: cancelToken);
    final (text, finalUrl) = await LegadoHttp.fetch(
      source,
      url,
      timeout: _sourceTimeout,
      cancelToken: cancelToken,
    );
    final section =
        source.rule('ruleExplore', 'bookList').isNotEmpty
            ? 'ruleExplore'
            : 'ruleSearch';
    return _parseBookList(source, text, finalUrl, section,
        jsVars: {'page': page},
        interactive: interactive,
        isCancelled: isCancelled,
        cancelToken: cancelToken);
  }

  // ===== 列表解析（搜索/发现共用） =====

  static Future<List<LegadoBook>> _parseBookList(
    LegadoSource source,
    String text,
    String baseUrl,
    String section, {
    Map<String, Object?> jsVars = const {},
    bool interactive = true,
    bool Function()? isCancelled,
    LegadoWebViewCancelToken? cancelToken,
  }) async {
    final ctx = _ctx(source, baseUrl, text,
        jsVars: jsVars,
        interactive: interactive,
        isCancelled: isCancelled,
        cancelToken: cancelToken);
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
    // 同源内去重（审计项：搜索第一页/发现分页重复）：
    // bookUrl 相同算同一本；bookUrl 回落 baseUrl 时按书名作者
    final seen = <String>{};
    return [
      for (final b in books)
        if (seen.add(b.bookUrl == baseUrl
            ? 'n:${b.name.trim()}|${b.author.trim()}'
            : 'u:${b.bookUrl}'))
          b,
    ];
  }

  // ===== 详情 =====

  /// 拉详情补全字段并定位目录地址。失败抛 [LegadoException]。
  static Future<LegadoBook> fetchInfo(
    LegadoBook book, {
    bool interactive = true,
    bool Function()? isCancelled,
    LegadoWebViewCancelToken? cancelToken,
  }) async {
    final (text, finalUrl) = await LegadoHttp.fetch(
      book.source,
      book.bookUrl,
      timeout: _sourceTimeout,
      cancelToken: cancelToken,
    );
    return _parseBookInfo(book, text, finalUrl,
        interactive: interactive,
        isCancelled: isCancelled,
        cancelToken: cancelToken);
  }

  /// 详情页解析（fetchInfo 与搜索详情直达共用，不重复拉页）。
  static Future<LegadoBook> _parseBookInfo(
    LegadoBook book,
    String text,
    String finalUrl, {
    bool interactive = true,
    bool Function()? isCancelled,
    LegadoWebViewCancelToken? cancelToken,
  }) async {
    final source = book.source;
    final ctx = _ctx(source, finalUrl, text,
        jsVars: {
          'book': _bookJsVars(book),
        },
        interactive: interactive,
        isCancelled: isCancelled,
        cancelToken: cancelToken);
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
            urls.addAll(splitDownloadUrls(item));
          }
        }
        book.downloadUrls = [
          for (final u in urls)
            if (u.trim().isNotEmpty)
              () {
                final t = u.trim();
                final (bare, option) = LegadoHttp.splitOption(t);
                final resolved = LegadoRule.resolveUrl(finalUrl, bare);
                return option.isEmpty
                    ? resolved
                    : '$resolved,${JsonUtils.encode(option)}';
              }(),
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

  static Future<List<LegadoChapter>> fetchToc(
    LegadoBook book, {
    bool interactive = true,
    bool Function()? isCancelled,
    LegadoWebViewCancelToken? cancelToken,
  }) async {
    final source = book.source;
    var url = book.tocUrl.isNotEmpty ? book.tocUrl : book.bookUrl;
    final chapters = <LegadoChapter>[];
    // 章节去重键标题+地址：同址不同标题（卷/章共用页）不吞；
    // 目录页循环用已访页地址集判，与章节去重分开
    final seenChapters = <String>{};
    final visitedPages = <String>{};
    // preUpdateJs（14 源）：拉目录前先执行（常用来刷新 token/变量、
    // java.refreshTocUrl 改目录地址），失败不挡目录本身
    final preUpdateJs = source.rule('ruleToc', 'preUpdateJs');
    if (preUpdateJs.isNotEmpty) {
      // 清旧书残留的刷新地址，只认本次 preUpdateJs 写的
      LegadoStateStore.varsFor(source.key).remove('__tocUrl');
      try {
        final ctx = _ctx(source, url, '',
            jsVars: {'book': _bookJsVars(book)},
            interactive: interactive,
            isCancelled: isCancelled,
            cancelToken: cancelToken);
        await LegadoRule.getString('', _asJsRule(preUpdateJs), ctx);
        final refreshed = ctx.vars['__tocUrl']?.trim() ?? '';
        if (refreshed.isNotEmpty && refreshed != url) {
          url = refreshed;
          book.tocUrl = refreshed;
        }
      } catch (_) {}
    }
    // 上限 500 页防死循环（旧 50 页长篇目录被静默截断）；
    // 真循环靠已访页地址集提前停
    for (var page = 0; page < 500; page++) {
      if (!visitedPages.add(url)) break;
      final (text, finalUrl) = await LegadoHttp.fetch(
        source,
        url,
        timeout: _sourceTimeout,
        cancelToken: cancelToken,
      );
      visitedPages.add(finalUrl);
      final ctx = _ctx(source, finalUrl, text,
          jsVars: {'book': _bookJsVars(book)},
          interactive: interactive,
          isCancelled: isCancelled,
          cancelToken: cancelToken);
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
        if (!seenChapters.add('$title\n$chapterUrl')) continue;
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
      if (next.isEmpty || visitedPages.contains(next)) break;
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
            jsVars: {'book': _bookJsVars(book)},
            interactive: interactive,
            isCancelled: isCancelled,
            cancelToken: cancelToken);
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
    int index, {
    bool interactive = true,
    bool Function()? isCancelled,
    LegadoWebViewCancelToken? cancelToken,
    void Function(List<Map<String, Object?>> opens)? onOpenRequests,
  }) async {
    final (content, _) = await fetchContentWithOpens(
      source,
      book,
      chapter,
      index,
      interactive: interactive,
      isCancelled: isCancelled,
      cancelToken: cancelToken,
      onOpenRequests: onOpenRequests,
    );
    return content;
  }

  /// 正文 + 脚本打开记录：视频/文件源脚本常自己
  /// startBrowser 打开播放/下载页，正文里没有直链甚至
  /// 为空。打开记录回传给调用方，详情页据此跳过二次
  /// 打开、空正文不误报失败；有打开记录时正文为空不抛
  /// 「正文为空」（播放页已打开/批量抑制时脚本已产出
  /// 播放页地址，校验据此判通）。opens 每项
  /// {url, title, headers, opened}，opened=false 为批量
  /// 抑制/取消没真打开。
  static Future<(String, List<Map<String, Object?>>)>
      fetchContentWithOpens(
    LegadoSource source,
    LegadoBook book,
    LegadoChapter chapter,
    int index, {
    bool interactive = true,
    bool Function()? isCancelled,
    LegadoWebViewCancelToken? cancelToken,
    void Function(List<Map<String, Object?>> opens)? onOpenRequests,
  }) async {
    var url = chapter.url.trim();
    if (url.isEmpty) throw LegadoException('章节地址为空');
    // 章地址相对形态（formatJs/下载地址拼的）按书地址补全，
    // 选项后缀 ,{...} 保留给网络层/下面 webJs 剥离
    final (bareChapter, chapterOption) = LegadoHttp.splitOption(url);
    if (!bareChapter.startsWith('http://') &&
        !bareChapter.startsWith('https://')) {
      final resolved = LegadoRule.resolveUrl(
        book.bookUrl.isNotEmpty ? book.bookUrl : source.url,
        bareChapter,
      );
      url = chapterOption.isEmpty
          ? resolved
          : '$resolved,${JsonUtils.encode(chapterOption)}';
    }
    final parts = <String>[];
    final seenUrls = <String>{url};
    final opens = <Map<String, Object?>>[];
    void collectOpens(List<Map<String, Object?>> batch) {
      for (final open in batch) {
        Map<String, Object?>? existing;
        for (final o in opens) {
          if (o['url'] == open['url']) existing = o;
        }
        if (existing == null) {
          opens.add(Map<String, Object?>.of(open));
        } else if (open['opened'] == true) {
          existing['opened'] = true;
        }
      }
      onOpenRequests?.call(batch);
    }
    // imageStyle（367 源）：FULL 满宽/TEXT 行内小图/默认居中限宽，
    // 正文 <img> 保留成占位行，阅读器渲染（不再丢插图）
    final imageStyle = LegadoContentImage.parseStyle(
      source.rule('ruleContent', 'imageStyle'),
    );
    // webJs（3 源）：正文要先在 WebView 里跑脚本解密/展开
    // （如 getDecode 后取内容区 HTML），渲染结果再套正文规则；
    // 渲染失败回落普通拉取，不把整章打死
    final webJs = source.rule('ruleContent', 'webJs').trim();
    // 上限 100 页防死循环（旧 20 页长章被静默截断）
    for (var page = 0; page < 100; page++) {
      var text = '';
      var finalUrl = url;
      var rendered = false;
      // 章地址可能带 ,{webView:true,headers:{...},webJs:...}
      // 后缀：以前 webJs 路径原样喂 render 必失败白排队。
      // 剥后缀拿裸地址，选项 headers 与源/登录/cookie 头
      // 合并带上；规则 webJs 为空时选项 webJs 兜底触发渲染
      final (bare, option) = LegadoHttp.splitOption(url);
      final pageWebJs = webJs.isNotEmpty
          ? webJs
          : ((option['webJs'] ?? option['js'])?.toString().trim() ?? '');
      if (pageWebJs.isNotEmpty) {
        try {
          final optHeaders = option['headers'];
          final headers = await downloadHeaders(
            source,
            bare,
            referer: book.bookUrl,
          );
          if (optHeaders is Map) {
            optHeaders.forEach(
                (k, v) => headers[k.toString()] = v.toString());
          }
          final (html, renderedUrl) = await LegadoWebView.render(
            source,
            bare,
            js: pageWebJs,
            headers: headers,
            timeout: _sourceTimeout,
            cancelToken: cancelToken,
          );
          if (html.trim().isNotEmpty) {
            text = html;
            finalUrl = renderedUrl.isNotEmpty ? renderedUrl : bare;
            rendered = true;
          }
        } catch (_) {
          if (cancelToken?.isCancelled ?? false) rethrow;
          // 渲染失败走下面普通拉取
        }
      }
      if (!rendered) {
        final fetched = await LegadoHttp.fetch(
          source,
          url,
          timeout: _sourceTimeout,
          cancelToken: cancelToken,
        );
        text = fetched.$1;
        finalUrl = fetched.$2;
      }
      seenUrls.add(finalUrl);
      final ctx = _ctx(source, finalUrl, text,
          jsVars: {
            'book': _bookJsVars(book),
            'chapter': {
              'title': chapter.title,
              'url': chapter.url,
              'index': index,
              'isVip': chapter.isVip,
              'isPay': chapter.isPay,
              'updateTime': chapter.updateTime,
            },
          },
          interactive: interactive,
          isCancelled: isCancelled,
          cancelToken: cancelToken,
          onOpenRequests: collectOpens);
      final rule = source.rule('ruleContent', 'content');
      if (rule.isEmpty && !rendered) {
        throw LegadoException('书源没有正文规则');
      }
      var content = '';
      if (rule.isNotEmpty) {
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
        final raw = maximal.join('\n');
        // 音频/视频/文件：规则产物常是播放器标签、JSON 或直链，
        // 先提取媒体地址（相对地址按本页补全），提取到就只留
        // 地址本身，后续播放/下载不用再猜；提取不到保留原文
        var media = source.isNovel || source.isComic
            ? null
            : extractMediaUrl(raw, type: source.type);
        // 页面自身地址不是媒体直链（假阳性）
        if (media != null &&
            LegadoRule.resolveUrl(finalUrl, media) == finalUrl) {
          media = null;
        }
        content = media != null
            ? LegadoRule.resolveUrl(finalUrl, media)
            : LegadoRule.htmlToText(
                raw,
                keepImages: true,
                imageStyle: imageStyle,
                baseUrl: finalUrl,
              );
      }
      if (content.trim().isEmpty && rendered) {
        // webJs 渲染后规则取空（或无正文规则）：直接拿
        // 渲染结果作正文，媒体型同样先提取地址
        var media = source.isNovel || source.isComic
            ? null
            : extractMediaUrl(text, type: source.type);
        if (media != null &&
            LegadoRule.resolveUrl(finalUrl, media) == finalUrl) {
          media = null;
        }
        content = media != null
            ? LegadoRule.resolveUrl(finalUrl, media)
            : LegadoRule.htmlToText(
                text,
                keepImages: true,
                imageStyle: imageStyle,
                baseUrl: finalUrl,
              );
      }
      final replace = source.rule('ruleContent', 'replaceRegex');
      if (replace.isNotEmpty) {
        try {
          content = await LegadoRule.getString(content, replace, ctx);
        } catch (_) {}
      }
      if (source.isComic) {
        content = _normalizeComicContent(content, imageStyle, finalUrl);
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
      // 同址判定按完整地址（含选项/片段）：带不同选项或
      // 片段的下一页不被误吞，真循环靠已访集停
      if (next.isEmpty || !seenUrls.add(next)) break;
      // 下一页若已是下一章（标题含下一章字样且地址变化大）由源规则
      // 自己区分；这里只防死循环，页数上限兜底
      url = next;
    }
    final joined = parts.join('\n');
    if (joined.trim().isEmpty && opens.isEmpty) {
      throw LegadoException('正文为空，书源规则可能已失效');
    }
    // 有打开记录时正文可为空：播放/下载页已由脚本打开
    // （或批量抑制时已产出地址），不报正文为空失败
    return (joined, opens);
  }

  /// 漫画正文图片补全：双与号分隔的 pics 列表拆行、整行裸
  /// 图片地址（无扩展名也认）转图片占位、相对地址按本页补全。
  /// JSON 图片数组整行同样展开。非图片行原样保留（无图时
  /// 阅读器回落小说模式还能看文字）。
  static String _normalizeComicContent(
    String content,
    LegadoImageStyle style,
    String baseUrl,
  ) {
    final lines = <String>[];
    for (final segment in content.split('&&')) {
      for (final line in segment.split('\n')) {
        final t = line.trim();
        if (t.isEmpty || LegadoContentImage.isImageLine(t)) {
          lines.add(line);
          continue;
        }
        // JSON 数组/对象形态的图片列表整行展开
        if (t.startsWith('[') || t.startsWith('{')) {
          final images = extractImageUrls(t);
          if (images.isNotEmpty) {
            lines.addAll([
              for (final u in images)
                LegadoContentImage.encode(
                  LegadoRule.resolveUrl(baseUrl, u),
                  style,
                ),
            ]);
            continue;
          }
        }
        final isBareHttp =
            (t.startsWith('http://') || t.startsWith('https://')) &&
                !RegExp(r'\s').hasMatch(t);
        final isBareRelative = !RegExp(r'\s').hasMatch(t) &&
            t.contains('/') &&
            RegExp(
              r'\.(?:jpe?g|png|gif|webp|bmp|avif)(?:\?\S*)?$',
              caseSensitive: false,
            ).hasMatch(t);
        if (isBareHttp || isBareRelative) {
          lines.add(LegadoContentImage.encode(
            LegadoRule.resolveUrl(baseUrl, t),
            style,
          ));
        } else {
          lines.add(line);
        }
      }
    }
    return lines.join('\n');
  }

  /// 文件下载请求头：源 header（JS 形态先求值）+ 登录头 +
  /// cookie 罐 + Referer，与正文拉取同口径，下载不被防盗链挡。
  static Future<Map<String, String>> downloadHeaders(
    LegadoSource source,
    String url, {
    String referer = '',
    bool withCookie = true,
    LegadoWebViewCancelToken? cancelToken,
  }) async {
    Map<String, String> sourceHeaders;
    try {
      sourceHeaders = await LegadoJs.evalHeader(
            source,
            cancelToken: cancelToken,
          ) ??
          _staticHeaders(source);
    } catch (_) {
      if (cancelToken?.isCancelled ?? false) rethrow;
      sourceHeaders = _staticHeaders(source);
    }
    // 登录头只发同域、源 header 里的 Cookie/Authorization
    // 跨域剥掉（下载地址常跳 CDN，token 不跟过去）
    final related =
        LegadoStateStore.hostRelatedToSource(source.url, url);
    final headers = <String, String>{
      if (referer.isNotEmpty) 'Referer': referer,
      for (final e in sourceHeaders.entries)
        if (related ||
            !const {'cookie', 'authorization'}
                .contains(e.key.toLowerCase()))
          e.key: e.value,
      ...LegadoStateStore.loginHeadersForUrl(
        source.key,
        source.url,
        url,
      ),
    };
    // 静态 Cookie 垫底、登录罐同名覆盖（静态挡登录修复）。
    // withCookie=false 只给静态/登录头基底，调用方逐 URL
    // 自己合并对应 host 的罐（漫画多 CDN 图共用一份基底时，
    // 首图 host 的登录 cookie 不能串发给其它 host）
    final cookie = withCookie
        ? LegadoStateStore.cookieForUrl(
            source.key,
            url,
            jarEnabled: source.cookieJar,
          )
        : '';
    if (cookie.isNotEmpty) {
      String? staticKey;
      for (final k in headers.keys) {
        if (k.toLowerCase() == 'cookie') staticKey = k;
      }
      final merged = LegadoStateStore.mergeCookieHeader(
        staticKey == null ? '' : headers[staticKey]!,
        cookie,
      );
      if (staticKey != null && staticKey != 'Cookie') {
        headers.remove(staticKey);
      }
      headers['Cookie'] = merged;
    }
    return headers;
  }

  static Map<String, String> _staticHeaders(LegadoSource source) {
    final raw = source.header.trim();
    if (raw.isEmpty) return const {};
    final parsed = JsonUtils.parse(raw);
    if (parsed is Map) {
      return {
        for (final e in parsed.entries)
          e.key.toString(): e.value.toString(),
      };
    }
    final out = <String, String>{};
    for (final line in raw.split(RegExp(r'[\n;]'))) {
      final i = line.indexOf(':');
      if (i > 0) {
        out[line.substring(0, i).trim()] = line.substring(i + 1).trim();
      }
    }
    return out;
  }

  // ===== 入书架 / 章节缓存 / 换源 =====

  static String shelfKeyOf(LegadoBook book) =>
      sha1.convert(utf8.encode('legado:${book.source.url}:${book.bookUrl}'))
          .toString();

  static File _chaptersFile(String key) => File(
        path.join(
          NovelDownloadService.bookDirPath(key),
          'legado_chapters.json',
        ),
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
    // 章地址指纹：目录更新后同序号章地址变了，旧缓存
    // 正文是另一章的，不能标已下串章（审计中等项）；
    // 地址没变的缓存保留，变了的删文件改待下
    var oldUrls = const <String>[];
    try {
      final metaFile = _chaptersFile(key);
      if (metaFile.existsSync()) {
        final meta = JsonUtils.parseMap(await metaFile.readAsString());
        oldUrls = (meta?['urls'] as List?)
                ?.map((e) => e.toString())
                .toList() ??
            const [];
      }
    } catch (_) {}
    final statuses = <int>[];
    for (var i = 0; i < chapters.length; i++) {
      final cached = NovelDownloadService.hasChapter(key, i);
      final sameChapter =
          oldUrls.isEmpty || (i < oldUrls.length && oldUrls[i] == chapters[i].url);
      if (cached && sameChapter) {
        statuses.add(ChapterStatus.done);
      } else {
        if (cached && !sameChapter) {
          try {
            await NovelDownloadService.chapterFile(key, i).delete();
          } catch (_) {}
        }
        statuses.add(ChapterStatus.pending);
      }
    }
    NovelDownloadService.bookDir(key);
    await NovelDownloadService.writeChapterMeta(key, names, statuses);
    await _chaptersFile(key).writeAsString(
      JsonUtils.encode({
        'sourceUrl': book.source.url,
        'sourcePackId': book.source.packId,
        'sourceType': book.source.type,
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
        'sourcePackId': book.source.packId,
        'sourceName': book.source.name,
        // 类型随条目落盘：书架打开分发（阅读/详情）与
        // 阅读器漫画判定都靠它，源删了也知道原本是什么
        'sourceType': book.source.type,
        'bookUrl': book.bookUrl,
        'tocUrl': book.tocUrl,
        'downloadUrls': book.downloadUrls,
        'canReName': book.canReName,
        // 手动封面标记随条目保留，自动补/再次入架不冲
        if (existing?.site['coverManual'] == true) 'coverManual': true,
      },
      vodId: book.bookUrl,
      vodName: book.name.isNotEmpty ? book.name : (existing?.vodName ?? ''),
      // 手动封面/已落本地的封面不被源封面冲掉（审计项）；
      // 无本地封面时才用源封面，源封面为空保留已有
      vodPic: (existing != null &&
              (existing.site['coverManual'] == true ||
                  (existing.vodPic.isNotEmpty &&
                      !existing.vodPic.startsWith('http'))))
          ? existing.vodPic
          : (book.coverUrl.isNotEmpty
              ? book.coverUrl
              : (existing?.vodPic ?? '')),
      author: book.author.isNotEmpty ? book.author : (existing?.author ?? ''),
      kind: ShelfKind.legado,
      sourceKind: book.source.sourceKindKey,
      favMark: existing?.favMark ?? false,
      chapterTotal: chapters.length,
      lineIndex: 0,
      chapterStatus: statuses,
      status: 'partial',
      lastReadChapter:
          existing?.lastReadChapter ?? lastReadChapter,
      lastReadRatio: existing?.lastReadRatio ?? lastReadRatio,
      lastReadAt: existing?.lastReadAt ?? 0,
      shelfTime: existing?.shelfTime ??
          DateTime.now().millisecondsSinceEpoch,
    );
    service.upsertShelfItem(item, revive: true); // 明确加入书架
    return item;
  }

  /// 阅读器缺章时抓取并缓存。成功返回正文。
  static Future<String> fetchAndCacheChapter(
    NovelShelfItem item,
    int index, {
    LegadoWebViewCancelToken? cancelToken,
  }) async {
    final service = NovelDownloadService.to;
    final gen = service.generationOf(item.key);
    bool stale() =>
        gen != service.generationOf(item.key) ||
        !service.items.containsKey(item.key);
    final metaRaw = await _chaptersFile(item.key).readAsString();
    final meta = JsonUtils.parseMap(metaRaw);
    if (meta == null) throw LegadoException('章节信息丢失，请重新加入书架');
    final sourceUrl = meta['sourceUrl']?.toString() ?? '';
    final source = LegadoSourceService.to.byUrl(
      sourceUrl,
      packId: meta['sourcePackId']?.toString() ?? '',
    );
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
      cancelToken: cancelToken,
    );
    // 脚本只打开浏览器页、正文为空时不缓存空章（缓存了
    // 阅读器永远空白），按正文为空抛给阅读器重试/换源
    if (content.trim().isEmpty) {
      throw LegadoException('正文为空，书源规则可能已失效');
    }
    // 抓取期间被删/换代：正文照常返回给阅读器，但不
    // 写回已删文件夹、不串给同 key 重新入架的新书
    if (!stale()) {
      NovelDownloadService.bookDir(item.key);
      await NovelDownloadService.chapterFile(item.key, index)
          .writeAsString(content, flush: true);
      if (!stale()) {
        NovelDownloadService.to.markChapterCached(item.key, index);
      }
    }
    // 预取下一章（失败静默）：后台预取是批量动作，抑制
    // 可见浏览器，读着读着不能突然弹一页出来
    if (index + 1 < urls.length &&
        !NovelDownloadService.hasChapter(item.key, index + 1)) {
      unawaited(() async {
        try {
          final next = await fetchContent(
            source,
            book,
            chapterAt(index + 1),
            index + 1,
            interactive: false,
          );
          if (next.trim().isEmpty || stale()) return;
          NovelDownloadService.bookDir(item.key);
          await NovelDownloadService.chapterFile(item.key, index + 1)
              .writeAsString(next, flush: true);
          if (!stale()) {
            NovelDownloadService.to
                .markChapterCached(item.key, index + 1);
          }
        } catch (_) {}
      }());
    }
    return content;
  }

  /// 旧条目的书源类型：site.sourceType 优先，旧数据按
  /// sourceKind 形态键回推，都没有按小说。
  static int shelfSourceType(NovelShelfItem item) {
    final raw = item.site['sourceType'];
    final n = raw is num ? raw.toInt() : int.tryParse(raw?.toString() ?? '');
    if (n != null && n >= 0 && n <= 4) return n;
    return switch (item.sourceKind) {
      'audio' => 1,
      'comic' => 2,
      'file' => 3,
      'video' => 4,
      _ => 0,
    };
  }

  /// 换源候选：其它启用源搜同名书，只认同类型源
  /// （漫画换漫画、音频换音频，不串形态），作者相符优先。
  static Future<List<LegadoBook>> switchCandidates(
    NovelShelfItem item, {
    required bool Function() isCancelled,
    required void Function(List<LegadoBook> books) onBatch,
    LegadoWebViewCancelToken? cancelToken,
  }) async {
    final currentSourceUrl = item.site['sourceUrl']?.toString() ?? '';
    final currentPackId = item.site['sourcePackId']?.toString() ?? '';
    final wantType = shelfSourceType(item);
    final found = <LegadoBook>[];
    await searchAll(
      item.vodName,
      // 换源候选是批量搜，抑制可见浏览器
      interactive: false,
      isCancelled: isCancelled,
      cancelToken: cancelToken,
      onProgress: (_, _) {},
      onBatch: (books) {
        final matched = books.where((b) {
          if (b.source.type != wantType) return false;
          // 只排除当前那一份（包+地址）；别的包里同址
          // 的新版规则可以当换源候选
          if (b.source.url == currentSourceUrl &&
              b.source.packId == currentPackId) {
            return false;
          }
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

  /// 换源迁移：书签/划线并集合并、每书字体、收藏标记、
  /// 手动封面文件、阅读记录时间都带到新条目，不随旧
  /// 条目删除一起丢（审计中等项）
  static Future<void> _migrateExtras(
    NovelShelfItem old,
    NovelShelfItem item,
  ) async {
    try {
      final oldMarks = NovelDownloadService.loadBookmarks(old.key);
      if (oldMarks.isNotEmpty) {
        final merged = NovelDownloadService.loadBookmarks(item.key);
        final seen = {
          for (final m in merged) '${m['chapter']}_${m['time']}',
        };
        await NovelDownloadService.saveBookmarks(item.key, [
          ...merged,
          for (final m in oldMarks)
            if (!seen.contains('${m['chapter']}_${m['time']}')) m,
        ]);
      }
      final oldNotes = ReaderExtras.loadAnnotations(old.key);
      if (oldNotes.isNotEmpty) {
        final merged = ReaderExtras.loadAnnotations(item.key);
        final seen = {for (final a in merged) a.id};
        await ReaderExtras.saveAnnotations(item.key, [
          ...merged,
          for (final a in oldNotes)
            if (!seen.contains(a.id)) a,
        ]);
      }
      final oldFont = NovelDownloadService.bookFontFamily(old.key);
      if (oldFont.isNotEmpty &&
          NovelDownloadService.bookFontFamily(item.key).isEmpty) {
        await NovelDownloadService.setBookFontFamily(item.key, oldFont);
      }
      var changed = false;
      if (old.favMark && !item.favMark) {
        item.favMark = true;
        changed = true;
      }
      if (old.lastReadAt > item.lastReadAt) {
        item.lastReadAt = old.lastReadAt;
        changed = true;
      }
      // 手动封面：文件拷到新书文件夹并带标记
      if (old.site['coverManual'] == true &&
          old.vodPic.startsWith('file://')) {
        final src = File(old.vodPic.substring(7));
        if (src.existsSync()) {
          final dir = NovelDownloadService.bookDir(item.key);
          final dest = File(
            path.join(dir.path, path.basename(src.path)),
          );
          await src.copy(dest.path);
          item.vodPic = 'file://${dest.path}';
          item.site['coverManual'] = true;
          changed = true;
        }
      }
      if (changed) NovelDownloadService.to.upsertShelfItem(item);
    } catch (_) {
      // 迁移失败不挡换源本身，旧条目删除前已尽力
    }
  }

  /// 执行换源：新源入书架承接进度，旧条目移除。
  static Future<NovelShelfItem> switchSource(
    NovelShelfItem old,
    LegadoBook candidate, {
    LegadoWebViewCancelToken? cancelToken,
  }) async {
    final book = await fetchInfo(candidate, cancelToken: cancelToken);
    // 文件源可能无目录只有下载地址，目录拉不到不挡换源
    var chapters = const <LegadoChapter>[];
    try {
      chapters = await fetchToc(book, cancelToken: cancelToken);
    } catch (_) {
      if (!(book.isFile && book.downloadUrls.isNotEmpty)) rethrow;
    }
    // 候选已在书架（重复入架）时进度取更远的一边，
    // 不被旧条目进度倒退覆盖
    final candidateExisting =
        NovelDownloadService.to.items[shelfKeyOf(book)];
    final progressChapter = candidateExisting != null &&
            candidateExisting.lastReadChapter > old.lastReadChapter
        ? candidateExisting.lastReadChapter
        : old.lastReadChapter;
    final progressRatio = candidateExisting != null &&
            candidateExisting.lastReadChapter > old.lastReadChapter
        ? candidateExisting.lastReadRatio
        : old.lastReadRatio;
    final chapter = chapters.isEmpty
        ? 0
        : progressChapter.clamp(0, chapters.length - 1);
    final item = await addToShelf(
      book,
      chapters,
      lastReadChapter: chapter,
      lastReadRatio: progressRatio,
    );
    if (item.key != old.key) {
      await _migrateExtras(old, item);
      await NovelDownloadService.to.remove(old.key);
    }
    return item;
  }
}

/// 批量并发闸门（信号量）：acquire 排队等槽位，取消时
/// 立即放弃排队不占槽；release 唤醒队首。
class _BatchGate {
  _BatchGate(this._max);

  final int _max;
  var _running = 0;
  final _waiters = <Completer<bool>>[];

  Future<bool> acquire(LegadoWebViewCancelToken? token) async {
    if (token?.isCancelled ?? false) return false;
    if (_running < _max) {
      _running++;
      return true;
    }
    final waiter = Completer<bool>();
    _waiters.add(waiter);
    if (token != null) {
      unawaited(token.onCancel.then((_) {
        if (_waiters.remove(waiter) && !waiter.isCompleted) {
          waiter.complete(false);
        }
      }));
    }
    return waiter.future;
  }

  void release() {
    while (_waiters.isNotEmpty) {
      final waiter = _waiters.removeAt(0);
      if (!waiter.isCompleted) {
        waiter.complete(true);
        return;
      }
    }
    if (_running > 0) _running--;
  }

  Future<T?> run<T>(
    LegadoWebViewCancelToken? token,
    Future<T> Function() action,
  ) async {
    if (!await acquire(token)) return null;
    try {
      return await action();
    } finally {
      release();
    }
  }
}
