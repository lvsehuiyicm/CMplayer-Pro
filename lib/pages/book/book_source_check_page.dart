import 'dart:async' show Timer, TimeoutException, unawaited;

import 'package:collection/collection.dart' show IterableExtension;
import 'package:dio/dio.dart';
import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/pages/book/book_theme.dart';
import 'package:ds_player/services/book/legado_book_service.dart';
import 'package:ds_player/services/book/legado_check_store.dart';
import 'package:ds_player/services/book/legado_content_image.dart';
import 'package:ds_player/services/book/legado_http.dart';
import 'package:ds_player/services/book/legado_media.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_source_service.dart';
import 'package:ds_player/services/book/legado_webview.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 单个书源校验结果：可用 / 不可用（带原因与耗时）
class _CheckResult {
  const _CheckResult(this.source, this.ok, this.reason, this.ms);

  final LegadoSource source;
  final bool ok;
  final String reason;
  final int ms;
}

/// 书源校验（xu 2026-12-15 定、12-16 升级全链路）：把全部
/// 书源逐个真测一遍——搜书（都市无果换修仙）/发现首分类
/// → 第一本详情 → 目录（小说至少 3 章、其余至少 1 章，
/// 文件源无目录但下载地址探活通也算过）→ 正文按类型判定
/// （小说至少 200 字；漫画一章至少 3 图或两章各有图，
/// 单图可能是封面/报错页图不算；音频/视频必须提取到
/// 媒体地址，正文只有提示文字不算——脚本 startBrowser
/// 打开播放页那类除外；文件下载地址真探活、或正文
/// 提取到下载地址），
/// 全通才算可用（能搜不能读的源也测出来）。并发限流 + 单源
/// 总超时，进度实时显示。测完列出不可用源，删除与否由
/// 用户点选（删选中 / 删全部不可用 / 保留），不自动删。
class BookSourceCheckPage extends StatefulWidget {
  const BookSourceCheckPage({
    super.key,
    this.packId,
    this.packName,
    this.packIds,
  });

  /// 只测这一个包（包内「校验这个包」）
  final String? packId;
  final String? packName;

  /// 只测选中的几个包（书源校验选包窗勾的）；与 packId
  /// 都为空 = 全部源
  final List<String>? packIds;

  @override
  State<BookSourceCheckPage> createState() => _BookSourceCheckPageState();
}

class _BookSourceCheckPageState extends State<BookSourceCheckPage> {
  static const _concurrency = 5;
  static const _stageTimeout = Duration(seconds: 15);
  static const _totalTimeout = Duration(seconds: 45);
  static const _keywords = ['都市', '修仙'];

  bool _running = false;
  bool _cancelled = false;
  // 本轮取消令牌：停止/退出取消它，底层真断（dio/渲染/
  // 浏览器），不再靠 .timeout 放弃等待让并发超设计
  LegadoWebViewCancelToken? _runToken;
  bool _finished = false;

  /// 显示的是上次落盘结果（没重测）；点重新校验才真测
  bool _savedMode = false;
  int _lastCheckedAtMs = 0;
  int _done = 0;
  int _total = 0;
  final _results = <_CheckResult>[];

  /// 不可用源里勾选待删的 key 集（测出即默认勾上，可取消）
  final _selected = <String>{};

  LegadoSourceService get _svc => LegadoSourceService.to;

  List<_CheckResult> get _bad => _results.where((r) => !r.ok).toList();
  int get _okCount => _results.where((r) => r.ok).length;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  @override
  void dispose() {
    _cancelled = true;
    _runToken?.cancel();
    super.dispose();
  }

  void _stop() {
    setState(() => _cancelled = true);
    _runToken?.cancel();
  }

  Future<void> _start({bool force = false}) async {
    await _svc.ensureLoaded();
    // 加载期间已退出：不启动校验（退出后搜索重启同类）
    if (!mounted || _cancelled) return;
    final packIds = widget.packIds;
    final sources = widget.packId != null
        ? _svc.sourcesInPack(widget.packId!)
        : packIds != null
        ? [
            for (final id in packIds) ..._svc.sourcesInPack(id),
          ]
        : List<LegadoSource>.of(_svc.sources);
    if (!force) {
      // 校验结果保留（xu 2026-12-17）：有上次结果直接
      // 显示，不重测；一个都没测过才自动开始测
      final saved = <_CheckResult>[];
      var lastAt = 0;
      for (final src in sources) {
        final rec = LegadoCheckStore.recordFor(src.key);
        if (rec == null) continue;
        saved.add(_CheckResult(src, rec.ok, rec.reason, rec.ms));
        if (rec.checkedAtMs > lastAt) lastAt = rec.checkedAtMs;
      }
      if (saved.isNotEmpty) {
        setState(() {
          _running = false;
          _cancelled = false;
          _savedMode = true;
          _finished = saved.length >= sources.length;
          _done = saved.length;
          _total = sources.length;
          _lastCheckedAtMs = lastAt;
          _results
            ..clear()
            ..addAll(saved);
          _selected
            ..clear()
            ..addAll([
              for (final r in saved)
                if (!r.ok && !_isUncertain(r.reason)) r.source.key,
            ]);
        });
        return;
      }
    }
    _runToken = LegadoWebViewCancelToken();
    setState(() {
      _running = true;
      _cancelled = false;
      _savedMode = false;
      _finished = false;
      _done = 0;
      _total = sources.length;
      _results.clear();
      _selected.clear();
    });
    var next = 0;
    Future<void> worker() async {
      while (!_cancelled) {
        final i = next++;
        if (i >= sources.length) return;
        final result = await _checkOne(sources[i]);
        if (!mounted) return;
        // 已停止：未测完的源不计入结果（以前停止后在途
        // 源被计可用/不可用并默认勾删，审计严重项）
        if (_cancelled || result == null) return;
        // 逐个落盘：中途退出已测的也保留，下次进来
        // 直接看结果不用重测
        LegadoCheckStore.save(
          result.source.key,
          LegadoCheckRecord(
            ok: result.ok,
            reason: result.reason,
            ms: result.ms,
            checkedAtMs: DateTime.now().millisecondsSinceEpoch,
          ),
        );
        setState(() {
          _done++;
          _results.add(result);
          // 超时/连接类不确定失败不默认勾删，防误删好源；
          // 规则明确断的才默认勾上
          if (!result.ok && !_isUncertain(result.reason)) {
            _selected.add(result.source.key);
          }
        });
      }
    }

    await Future.wait([for (var i = 0; i < _concurrency; i++) worker()]);
    if (!mounted) return;
    setState(() {
      _running = false;
      _finished = !_cancelled;
    });
  }

  /// 真测一个源（全链路）：搜书/发现 → 详情 → 目录 →
  /// 正文按类型判定，全通才可用。原因按阶段写清（搜索/
  /// 发现/详情/目录/正文哪一步断的），供用户判断删不删。
  static bool _isUncertain(String reason) =>
      reason.contains('超时') ||
      reason.contains('连接失败') ||
      reason.contains('已取消');

  /// 返回 null = 本轮已停止、结果作废不计数
  Future<_CheckResult?> _checkOne(LegadoSource source) async {
    final watch = Stopwatch()..start();
    _CheckResult done(bool ok, String reason) =>
        _CheckResult(source, ok, reason, watch.elapsedMilliseconds);
    var stage = '搜索';
    // 每源子令牌：总时限/停止/退出取消它真断底层，
    // 等底层退场才报超时、才取下一个源；全局闸门占槽
    // 保证跨轮并发不超设计（审计严重项）
    final token = LegadoWebViewCancelToken();
    final runToken = _runToken;
    if (runToken != null) {
      unawaited(runToken.onCancel.then((_) => token.cancel()));
    }
    try {
      final reason = await LegadoBookService.batchGate.run(token, () async {
        final timer = Timer(_totalTimeout, token.cancel);
        try {
          return await _checkChain(source, (v) => stage = v, token);
        } finally {
          timer.cancel();
        }
      });
      if (_cancelled) return null;
      if (token.isCancelled) {
        return done(false, '$stage超时（全链路）');
      }
      return done(reason == null, reason ?? '全链路通');
    } on TimeoutException {
      if (_cancelled) return null;
      return done(false, '$stage超时');
    } catch (e) {
      if (_cancelled) return null;
      if (token.isCancelled) {
        return done(false, '$stage超时（全链路）');
      }
      final msg = e.toString().replaceAll('\n', ' ');
      final short = msg.length > 32 ? '${msg.substring(0, 32)}…' : msg;
      return done(false, '$stage失败：$short');
    }
  }

  static String _shortError(Object e) {
    final msg = e.toString().replaceAll('\n', ' ');
    return msg.length > 24 ? '${msg.substring(0, 24)}…' : msg;
  }

  /// 阶段时限：到点取消阶段子令牌真断底层，等它退场
  /// 再抛 TimeoutException（不放弃等待）。
  Future<T> _stage<T>(
    LegadoWebViewCancelToken parent,
    Future<T> Function(LegadoWebViewCancelToken token) action,
  ) async {
    final token = LegadoWebViewCancelToken();
    unawaited(parent.onCancel.then((_) => token.cancel()));
    var timedOut = false;
    final timer = Timer(_stageTimeout, () {
      timedOut = true;
      token.cancel();
    });
    try {
      return await action(token);
    } catch (e) {
      if (timedOut && !parent.isCancelled) throw TimeoutException('阶段超时');
      rethrow;
    } finally {
      timer.cancel();
    }
  }

  /// 全链路本体：通返回 null，断在哪步返回带阶段的原因。
  Future<String?> _checkChain(
    LegadoSource source,
    void Function(String) setStage,
    LegadoWebViewCancelToken token,
  ) async {
    // 1 搜书：先用源自带校验关键词 checkKeyWord（精确书名，
    // 可能直达详情），无果换都市/修仙；不可搜索走发现首分类
    setStage('搜索');
    var books = <LegadoBook>[];
    if (source.searchable) {
      final keywords = <String>{
        if (source.checkKeyWord.trim().isNotEmpty)
          source.checkKeyWord.trim(),
        ..._keywords,
      };
      Object? lastSearchError;
      for (final kw in keywords) {
        if (token.isCancelled) break;
        try {
          // 批量校验抑制可见浏览器，几百源逐个弹页没法测
          books = await _stage(
            token,
            (t) => LegadoBookService.searchOne(
              source,
              kw,
              interactive: false,
              isCancelled: () => _cancelled,
              cancelToken: t,
            ),
          );
        } catch (e) {
          // 首关键词抛错（精确书名被站方拦/超时）换下一个
          // 关键词再试，不直接判不可用默认勾删（审计严重项）
          lastSearchError = e;
          books = const [];
          continue;
        }
        if (books.isNotEmpty) break;
      }
      if (books.isEmpty) {
        if (token.isCancelled && !_cancelled) {
          return '搜索超时（全链路）';
        }
        return lastSearchError == null
            ? '搜索无结果'
            : '搜索失败：${_shortError(lastSearchError)}';
      }
    } else if (source.explorable) {
      setStage('发现');
      final items = await _stage(
        token,
        (t) => LegadoBookService.exploreItems(
          source,
          interactive: false,
          isCancelled: () => _cancelled,
          cancelToken: t,
        ),
      );
      final first = items.where((e) => e.url.isNotEmpty).firstOrNull;
      if (first == null) return '发现无分类';
      books = await _stage(
        token,
        (t) => LegadoBookService.exploreBooks(
          source,
          first,
          interactive: false,
          isCancelled: () => _cancelled,
          cancelToken: t,
        ),
      );
      if (books.isEmpty) return '发现无结果';
    } else {
      return '无搜索/发现规则';
    }
    final book = books.firstWhere(
      (b) => b.bookUrl.isNotEmpty,
      orElse: () => books.first,
    );
    if (book.bookUrl.isEmpty) return '搜索结果无书地址';
    // 2 详情
    setStage('详情');
    await _stage(
      token,
      (t) => LegadoBookService.fetchInfo(
        book,
        interactive: false,
        isCancelled: () => _cancelled,
        cancelToken: t,
      ),
    );
    // 3 目录：小说至少 3 章、其余类型至少 1 章（卷不算）；
    // 文件源无目录时详情下载地址必须探活通才算过，
    // 有地址不验死活会把死链源判可用（审计小修）
    setStage('目录');
    String? probeFail;
    bool? fileOk;
    Future<bool> fileDownloadOk() async {
      if (!source.isFile || book.downloadUrls.isEmpty) return false;
      if (fileOk != null) return fileOk!;
      try {
        probeFail = await _stage(
          token,
          (t) => _probeDownloadUrls(source, book, t),
        );
      } on TimeoutException {
        probeFail = '探活超时';
      }
      return fileOk = probeFail == null;
    }

    var readable = const <LegadoChapter>[];
    try {
      final chapters = await _stage(
        token,
        (t) => LegadoBookService.fetchToc(
          book,
          interactive: false,
          isCancelled: () => _cancelled,
          cancelToken: t,
        ),
      );
      readable = chapters.where((c) => !c.isVolume).toList();
    } catch (_) {
      if (await fileDownloadOk()) return null;
      if (source.isFile && book.downloadUrls.isNotEmpty) {
        return '下载地址探活失败（$probeFail）';
      }
      rethrow;
    }
    final minChapters = source.isNovel ? 3 : 1;
    if (readable.length < minChapters) {
      if (await fileDownloadOk()) return null;
      if (source.isFile && book.downloadUrls.isNotEmpty) {
        return '下载地址探活失败（$probeFail）';
      }
      return '目录只有 ${readable.length} 章';
    }
    // 4 正文按类型判定：试多章（首章常是公告/序章），任一章过
    setStage('正文');
    if (await fileDownloadOk()) return null;
    final tries = <int>{
      0,
      1,
      2,
      readable.length ~/ 2,
    }.where((i) => i < readable.length);
    var best = 0;
    var bestImages = 0;
    var chaptersWithImages = 0;
    var sawContent = false;
    for (final i in tries) {
      try {
        final (text, opens) = await _stage(
          token,
          (t) => LegadoBookService.fetchContentWithOpens(
            source,
            book,
            readable[i],
            i,
            interactive: false,
            isCancelled: () => _cancelled,
            cancelToken: t,
          ),
        );
        if (text.trim().isNotEmpty) sawContent = true;
        // 脚本自己 startBrowser 产出播放/下载页（批量抑制
        // 没真弹）：非小说/漫画算全链路通，不能因为正文
        // 里没直链把能播的源判死删掉
        if (opens.isNotEmpty && !source.isNovel && !source.isComic) {
          return null;
        }
        if (source.isComic) {
          // 单图可能是封面/报错页图：一章至少 3 图、或
          // 两章各有图才算通；全书只有一章的至少 2 图
          final images = extractImageUrls(text).length;
          if (images > bestImages) bestImages = images;
          if (images > 0) chaptersWithImages++;
          if (images >= 3 ||
              chaptersWithImages >= 2 ||
              (readable.length == 1 && images >= 2)) {
            return null;
          }
        } else if (source.isAudio || source.isVideo) {
          // 必须提取到媒体地址；只有提示文字（如 VIP/
          // 报错页）不算。脚本 startBrowser 打开播放页
          // 那类正文里没有直链，规则里写明了才放行
          if (extractMediaUrl(text, type: source.type) != null ||
              (_scriptOpensBrowser(source) &&
                  LegadoContentImage.strip(text).trim().isNotEmpty)) {
            return null;
          }
        } else if (source.isFile) {
          if (extractMediaUrl(text, type: source.type) != null) {
            return null;
          }
        } else {
          final plain = LegadoContentImage.strip(text);
          // 错误页/登录墙/VIP 提示凑够 200 字也不算正文
          // （审计中等项：校验判据被错误页骗过）
          if (_looksLikeErrorPage(plain)) continue;
          final len = plain.replaceAll(RegExp(r'\s'), '').length;
          if (len > best) best = len;
          if (len >= 200) return null;
        }
      } catch (_) {
        // 这章拉不到换下一章试，全试完再判
      }
    }
    if (source.isComic) {
      if (bestImages > 0) return '漫画图片太少（最多 $bestImages 张）';
      return sawContent ? '正文无图片' : '正文为空';
    }
    if (source.isFile && probeFail != null) {
      return '下载地址探活失败（$probeFail）';
    }
    if (!source.isNovel) return sawContent ? '正文无媒体地址' : '正文为空';
    return best == 0 ? '正文为空' : '正文太短（最长 $best 字）';
  }

  static bool _looksLikeErrorPage(String text) {
    final s = text.toLowerCase();
    const markers = [
      '页面不存在', '章节不存在', '内容不存在', '请登录后',
      '登录后阅读', '登录后查看', '未登录', '无权访问',
      '没有权限', 'vip章节', '付费章节', '购买后阅读',
      '订阅后阅读', 'just a moment', 'access denied',
      '404 not found', 'page not found',
    ];
    if (markers.any(s.contains)) return true;
    // 短文本带错误字样（长正文里偶然出现不误杀）
    return s.length < 600 &&
        (s.contains('出错了') ||
            s.contains('系统错误') ||
            s.contains('请求失败'));
  }

  /// 正文规则里脚本自己打开播放页（startBrowser/
  /// openVideoPlayer）：这类音视频源正文没有直链，
  /// 校验时正文非空即算通，其余一律要媒体地址。
  bool _scriptOpensBrowser(LegadoSource source) {
    final rule = source.rule('ruleContent', 'content');
    return rule.contains('startBrowser') ||
        rule.contains('openVideoPlayer');
  }

  /// 文件下载地址探活：最多试 3 个地址，任一活着算通，
  /// 全死返回最后一个失败原因。带源头/登录 cookie 与
  /// 地址选项头（与详情页真下载同一口径），HEAD 被拦
  /// 时 Range GET 首字节复验，防误杀只禁 HEAD 的站。
  Future<String?> _probeDownloadUrls(
    LegadoSource source,
    LegadoBook book,
    LegadoWebViewCancelToken token,
  ) async {
    String? lastFail;
    for (final raw in book.downloadUrls.take(3)) {
      if (token.isCancelled) return '已取消';
      final (url, option) = LegadoHttp.splitOption(raw);
      if (url.startsWith('magnet:') || url.startsWith('ed2k://')) {
        // 磁力/ed2k 无法探活：格式完整也不算全链路通
        // （审计假阳性，以前见 magnet 直接判可用）
        lastFail = '只有磁力链接，无法探活';
        continue;
      }
      if (!url.startsWith('http://') && !url.startsWith('https://')) {
        lastFail = '地址格式不对';
        continue;
      }
      final headers = await LegadoBookService.downloadHeaders(
        source,
        url,
        referer: book.bookUrl,
      );
      final optHeaders = option['headers'];
      if (optHeaders is Map) {
        optHeaders.forEach((k, v) => headers[k.toString()] = v.toString());
      }
      lastFail = await _probeOne(url, headers, token);
      if (lastFail == null) return null;
    }
    return lastFail ?? '无可用下载地址';
  }

  /// 探活一个下载地址：2xx/3xx 不够——HTML 错误页也
  /// 返回 200（审计假阳性）。认文件：content-disposition
  /// attachment、非 HTML 的 content-type、或首字节不是
  /// HTML 文本，三者居一才算真文件。
  Future<String?> _probeOne(
    String url,
    Map<String, String> headers,
    LegadoWebViewCancelToken token,
  ) async {
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 6),
        receiveTimeout: const Duration(seconds: 6),
        validateStatus: (_) => true,
        followRedirects: true,
        maxRedirects: 5,
      ),
    );
    final cancel = CancelToken();
    unawaited(token.onCancel.then((_) => cancel.cancel()));
    bool looksLikeFile(Headers h) {
      final disposition =
          (h.value('content-disposition') ?? '').toLowerCase();
      if (disposition.contains('attachment')) return true;
      final type = (h.value('content-type') ?? '').toLowerCase();
      if (type.isEmpty) return false;
      // JSON/纯文本可能是错误响应（{code:404,msg:...}
      // 也返回 200），不算强证据，落到首字节复验
      if (type.contains('application/json') ||
          type.contains('text/plain') ||
          type.contains('text/html') ||
          type.contains('application/xhtml')) {
        return false;
      }
      return true;
    }

    try {
      final head = await dio.head<void>(
        url,
        cancelToken: cancel,
        options: Options(headers: headers),
      );
      final code = head.statusCode ?? 0;
      if (code >= 200 &&
          code < 400 &&
          head.headers.value('content-length') != '0' &&
          looksLikeFile(head.headers)) {
        return null;
      }
      try {
        final resp = await dio.get<ResponseBody>(
          url,
          cancelToken: cancel,
          options: Options(
            headers: {...headers, 'Range': 'bytes=0-511'},
            responseType: ResponseType.stream,
          ),
        );
        final code2 = resp.statusCode ?? 0;
        if (code2 < 200 || code2 >= 400) {
          cancel.cancel();
          return 'HTTP $code2';
        }
        if (looksLikeFile(resp.headers)) {
          cancel.cancel();
          return null;
        }
        // content-type 含糊时看首字节：HTML 文本不算文件
        final chunks = <int>[];
        await for (final chunk in resp.data!.stream) {
          chunks.addAll(chunk);
          if (chunks.length >= 512) break;
        }
        cancel.cancel();
        final headText = String.fromCharCodes(
          chunks.take(512).where((b) => b < 128),
        ).trimLeft().toLowerCase();
        if (headText.startsWith('<!doctype') ||
            headText.startsWith('<html') ||
            headText.startsWith('<head') ||
            headText.startsWith('<body')) {
          return '返回的是网页不是文件';
        }
        // JSON 错误响应冒充文件下载
        if (headText.startsWith('{') &&
            (headText.contains('"code"') ||
                headText.contains('"error"') ||
                headText.contains('"msg"') ||
                headText.contains('"message"'))) {
          return '返回的是错误信息不是文件';
        }
        return chunks.isEmpty ? '空响应' : null;
      } catch (_) {
        if (token.isCancelled) rethrow;
        return 'HTTP $code';
      }
    } catch (_) {
      if (token.isCancelled) rethrow;
      return '连接失败';
    } finally {
      dio.close(force: true);
    }
  }

  static String _fmtTime(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${t.month}月${t.day}日 ${two(t.hour)}:${two(t.minute)}';
  }

  Future<void> _delete(List<LegadoSource> targets, String label) async {
    if (targets.isEmpty) return;
    final ok = await confirmAction(
      context,
      content: '确定$label ${targets.length} 个书源？删掉后要重新导入才能回来',
      confirmText: '删除',
    );
    if (!ok || !mounted) return;
    final removed = await _svc.removeMany(targets);
    if (!mounted) return;
    final keys = {for (final t in targets) t.key};
    setState(() {
      _results.removeWhere((r) => keys.contains(r.source.key));
      _selected.removeAll(keys);
    });
    SmartDialog.showToast('已删除 $removed 个书源');
  }

  @override
  Widget build(BuildContext context) {
    final bad = _bad;
    return Scaffold(
      backgroundColor: BookTheme.scaffoldColor,
      appBar: AppBar(
        toolbarHeight: 48,
        title: Text(
          widget.packName == null
              ? '书源校验'
              : '校验「${widget.packName}」',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _total == 0
                      ? '还没有书源'
                      : _running
                      ? '正在校验 $_done/$_total，可用 $_okCount，不可用 ${bad.length}'
                      : _savedMode
                      ? '上次校验结果：已测 $_done/$_total，可用 $_okCount 个，'
                            '不可用 ${bad.length} 个'
                            '${_lastCheckedAtMs > 0 ? '（${_fmtTime(_lastCheckedAtMs)}）' : ''}'
                      : _finished
                      ? '校验完成：共 $_total 个，可用 $_okCount 个，不可用 ${bad.length} 个'
                      : '已停止：测了 $_done/$_total，可用 $_okCount，不可用 ${bad.length}',
                  style: TextStyle(fontSize: 14, color: BookTheme.text1),
                ),
                if (!_running && _total > 0)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: OutlinedButton.icon(
                        onPressed: () =>
                            unawaited(_start(force: true)),
                        icon: const Icon(Icons.refresh, size: 18),
                        label: const Text('重新校验'),
                      ),
                    ),
                  ),
                const SizedBox(height: 8),
                LinearProgressIndicator(
                  value: _total == 0 ? 0 : _done / _total,
                  minHeight: 6,
                ),
                const SizedBox(height: 4),
                Text(
                  '每个源全链路真测：搜书→详情→目录→正文，'
                  '全通才算可用；源多时要等一会，不可用的不会'
                  '自动删，测完由你选删哪些。',
                  style: TextStyle(fontSize: 12, color: BookTheme.text3),
                ),
              ],
            ),
          ),
          Expanded(
            child: bad.isEmpty
                ? Center(
                    child: Text(
                      _running ? '暂时还没有测出不可用的源' : '没有不可用的源',
                      style: TextStyle(color: BookTheme.text3),
                    ),
                  )
                : ListView.builder(
                    itemCount: bad.length,
                    itemBuilder: (context, i) {
                      final r = bad[i];
                      final checked = _selected.contains(r.source.key);
                      return CheckboxListTile(
                        value: checked,
                        onChanged: (v) => setState(() {
                          if (v == true) {
                            _selected.add(r.source.key);
                          } else {
                            _selected.remove(r.source.key);
                          }
                        }),
                        title: Text(
                          r.source.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: BookTheme.text1),
                        ),
                        subtitle: Text(
                          '${r.reason} · ${r.ms}ms · ${r.source.url}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: AppColors.danger,
                          ),
                        ),
                      );
                    },
                  ),
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: _running
                  ? OutlinedButton(
                      onPressed: _stop,
                      child: const Text('停止校验'),
                    )
                  : Row(
                      children: [
                        Expanded(
                          child: OutlinedButton(
                            onPressed: () => Get.back<void>(),
                            child: const Text('保留'),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: OutlinedButton(
                            onPressed: _selected.isEmpty
                                ? null
                                : () => unawaited(
                                    _delete(
                                      [
                                        for (final r in bad)
                                          if (_selected.contains(r.source.key))
                                            r.source,
                                      ],
                                      '删除选中的',
                                    ),
                                  ),
                            child: Text('删选中 ${_selected.length}'),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: FilledButton(
                            onPressed: bad.isEmpty
                                ? null
                                : () => unawaited(
                                    _delete(
                                      [for (final r in bad) r.source],
                                      '删除全部不可用的',
                                    ),
                                  ),
                            child: const Text('删全部不可用'),
                          ),
                        ),
                      ],
                    ),
            ),
          ),
        ],
      ),
    );
  }
}
