import 'dart:async' show unawaited;
import 'dart:io' show Directory, File;

import 'package:dio/dio.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/common/widgets/instant_route.dart';
import 'package:ds_player/pages/book/book_theme.dart';
import 'package:ds_player/pages/reader/novel_reader_page.dart';
import 'package:ds_player/router/app_pages.dart' show Routes;

import 'package:ds_player/pages/book/book_cover_page.dart';
import 'package:ds_player/pages/book/book_widgets.dart';
import 'package:ds_player/pages/reader/reader_controller.dart';
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/services/book/book_cover_service.dart';
import 'package:ds_player/services/book/legado_book_service.dart';
import 'package:ds_player/services/book/legado_http.dart';
import 'package:ds_player/services/book/legado_js.dart';
import 'package:ds_player/services/book/legado_media.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_webview.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/services/music/music_track.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// 书籍详情：信息 + 目录，加入书架/开始阅读/换源。
class BookInfoPage extends StatefulWidget {
  const BookInfoPage({super.key, required this.book, this.switchFrom});

  final LegadoBook book;

  /// 非空 = 从书架换源进来，选中后承接进度替换旧条目
  final NovelShelfItem? switchFrom;

  @override
  State<BookInfoPage> createState() => _BookInfoPageState();
}

class _BookInfoPageState extends State<BookInfoPage> {
  final _loading = true.obs;
  final _error = ''.obs;
  final _chapters = RxList<LegadoChapter>();
  NovelShelfItem? _shelfItem;
  // 退出详情取消在飞请求，退出后不再弹浏览器
  final _token = LegadoWebViewCancelToken();

  LegadoBook get book => widget.book;

  Widget _badge(String label) => Container(
        margin: const EdgeInsets.only(left: 6),
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
        decoration: BoxDecoration(
          border: Border.all(color: BookTheme.text3),
          borderRadius: BorderRadius.circular(4),
        ),
        child: Text(label,
            style: TextStyle(fontSize: 10, color: BookTheme.text3)),
      );

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _token.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    _loading.value = true;
    _error.value = '';
    try {
      // 点详情是单点动作可弹浏览器，但页面已退出就别再弹
      await LegadoBookService.fetchInfo(book,
          isCancelled: () => !mounted, cancelToken: _token);
      if (book.coverUrl.isEmpty) {
        // 无封面联网补一张（已导入书源搜同名书），找不到留书脊
        unawaited(
          BookCoverService.fillBookCover(book, cancelToken: _token)
              .then((url) {
            if (url.isNotEmpty && mounted) setState(() {});
          }),
        );
      }
      // 文件源可能无目录只有下载地址：目录拉不到不挡详情，
      // 下载地址照常展示下载
      var chapters = const <LegadoChapter>[];
      try {
        chapters = await LegadoBookService.fetchToc(book,
            isCancelled: () => !mounted, cancelToken: _token);
      } catch (_) {
        if (!(book.isFile && book.downloadUrls.isNotEmpty)) rethrow;
      }
      _chapters.assignAll(chapters);
      _shelfItem =
          NovelDownloadService.to.items[LegadoBookService.shelfKeyOf(book)];
    } catch (e) {
      _error.value = '$e';
    } finally {
      _loading.value = false;
    }
  }

  Future<NovelShelfItem?> _ensureShelf() async {
    // 文件源无目录但有下载地址也能入架（书架点开回详情下载）
    if (_chapters.isEmpty &&
        !(book.isFile && book.downloadUrls.isNotEmpty)) {
      return null;
    }
    if (widget.switchFrom != null) {
      final item = await LegadoBookService.switchSource(
        widget.switchFrom!,
        book,
        cancelToken: _token,
      );
      SmartDialog.showToast('已换源到「${book.sourceName}」');
      return item;
    }
    final item = await LegadoBookService.addToShelf(book, _chapters);
    _shelfItem = item;
    if (mounted) setState(() {});
    return item;
  }

  Future<void> _openReader(int chapter) async {
    final item = await _ensureShelf();
    if (item == null || !mounted) return;
    NovelDownloadService.to.updateReadProgress(item.key, chapter, 0);
    final fresh = NovelDownloadService.to.items[item.key] ?? item;
    if (!Get.isRegistered<ReaderController>()) {
      Get.put(ReaderController());
    }
    Get.find<ReaderController>().enterOffline(fresh);
    await goInstant<void>(
      () => const NovelReaderPage(),
      name: Routes.reader,
    );
  }

  /// 章节点按分发：小说/漫画进阅读器，音频建队列听，
  /// 视频提取地址后浏览器打开播，文件提取地址下载。
  Future<void> _openChapter(int chapter) async {
    if (book.isAudio) {
      await _openAudio(chapter);
    } else if (book.isVideo) {
      await _openVideo(chapter);
    } else if (book.isFile) {
      await _downloadChapter(chapter);
    } else {
      await _openReader(chapter);
    }
  }

  /// 主按钮：按类型走对应入口；文件优先下载详情下载地址，
  /// 没有下载地址才下当前章。
  Future<void> _primaryAction() async {
    if (book.isFile && book.downloadUrls.isNotEmpty) {
      await _ensureShelf();
      await _downloadFile(book.downloadUrls.first, book.name);
      return;
    }
    if (_chapters.isEmpty) return;
    final chapter =
        (_shelfItem?.lastReadChapter ?? 0).clamp(0, _chapters.length - 1);
    await _openChapter(chapter);
  }

  String get _primaryLabel {
    final resume = _shelfItem != null;
    return switch (book.type) {
      1 => resume ? '继续听' : '开始听',
      2 => resume ? '继续看' : '开始看',
      3 => '下载文件',
      4 => resume ? '继续看' : '开始看',
      _ => resume ? '继续阅读' : '开始阅读',
    };
  }

  bool get _primaryEnabled =>
      _chapters.isNotEmpty ||
      (book.isFile && book.downloadUrls.isNotEmpty);

  /// 音频：全部章节建成懒解析队列，从点选章起播。
  /// 播到哪章才抓哪章正文提取直链（MusicController
  /// 的 legado 分支），整本入队不打请求风暴。
  Future<void> _openAudio(int chapter) async {
    final item = await _ensureShelf();
    if (item == null || !mounted) return;
    NovelDownloadService.to.updateReadProgress(item.key, chapter, 0);
    final tracks = <MusicTrack>[];
    var startIndex = 0;
    for (var i = 0; i < _chapters.length; i++) {
      final c = _chapters[i];
      if (c.isVolume) continue;
      if (i == chapter) startIndex = tracks.length;
      tracks.add(MusicTrack(
        id: musicTrackId('${book.bookUrl}|$i|${c.url}'),
        url: c.url,
        title: c.title,
        artist: '${book.name} · ${book.sourceName}',
        cover: book.coverUrl.isEmpty ? null : book.coverUrl,
        episodeIndex: i,
        siteKey: 'legado',
        siteName: book.sourceName,
        vodName: book.name,
        resolveUrl: JsonUtils.encode({
          'sourceUrl': book.source.url,
          'sourcePackId': book.source.packId,
          'bookUrl': book.bookUrl,
          'tocUrl': book.tocUrl,
          'chapterUrl': c.url,
          'title': c.title,
          'index': i,
        }),
        pending: PendingResolve(url: c.url),
      ));
    }
    if (tracks.isEmpty) {
      SmartDialog.showToast('目录里没有可播放的章节');
      return;
    }
    SmartDialog.showToast('开始播放「${_chapters[chapter].title}」');
    await MusicController.to.openFromTracks(
      tracks,
      startIndex: startIndex,
    );
  }

  /// 视频：抓正文提取播放地址，浏览器打开播。
  /// 脚本自己 startBrowser 打开播放页时正文常为空/无直链：
  /// 打开记录回传后跳过二次打开、空正文不误报打开失败
  /// （旧行为在播放页上再弹「打开失败：正文为空」，有
  /// 直链时还会再开一页）。自己开走全局短时去重入口。
  Future<void> _openVideo(int chapter) async {
    final item = await _ensureShelf();
    if (item == null || !mounted) return;
    NovelDownloadService.to.updateReadProgress(item.key, chapter, 0);
    final c = _chapters[chapter];
    SmartDialog.showToast('正在打开「${c.title}」…');
    final collected = <Map<String, Object?>>[];
    String content;
    List<Map<String, Object?>> opens;
    try {
      (content, opens) = await LegadoBookService.fetchContentWithOpens(
        book.source,
        book,
        c,
        chapter,
        isCancelled: () => !mounted,
        cancelToken: _token,
        onOpenRequests: collected.addAll,
      );
    } catch (e) {
      // 脚本已打开播放页后才抛错（如下一页拉取失败）：
      // 播放页已经在眼前，不再报打开失败
      if (collected.isEmpty) {
        SmartDialog.showToast('打开失败：$e');
      }
      return;
    }
    if (opens.isNotEmpty) return;
    final url = extractMediaUrl(content, type: 4);
    if (url != null && url.isNotEmpty) {
      await LegadoJs.openBrowserOnce(
        book.source,
        url,
        title: '${book.name} · ${c.title}',
        isCancelled: () => !mounted,
        cancelToken: _token,
        baseUrl: c.url,
      );
    } else {
      SmartDialog.showToast('正文无播放地址');
    }
  }

  /// 文件章：抓正文提取下载地址后下载；提取不到时
  /// 章地址本身像文件直链就直接下章地址。
  Future<void> _downloadChapter(int chapter) async {
    await _ensureShelf();
    final c = _chapters[chapter];
    String? url;
    var openedByScript = false;
    try {
      final (content, opens) =
          await LegadoBookService.fetchContentWithOpens(
        book.source,
        book,
        c,
        chapter,
        isCancelled: () => !mounted,
        cancelToken: _token,
      );
      openedByScript = opens.isNotEmpty;
      url = extractMediaUrl(content, type: 3);
    } catch (_) {
      url = null;
    }
    // 脚本已打开下载页：不再把章地址/页面当文件重复下载
    if (openedByScript && (url == null || url.isEmpty)) return;
    // 章地址本身带文件后缀才当直链兜底，普通网页地址不下
    if (url == null &&
        RegExp(
          r'\.(?:txt|epub|mobi|azw3|pdf|zip|rar|7z|cbz|cbr)(?:\?\S*)?$',
          caseSensitive: false,
        ).hasMatch(c.url.trim())) {
      url = c.url.trim();
    }
    if (url == null || url.isEmpty) {
      SmartDialog.showToast('正文无下载地址');
      return;
    }
    await _downloadFile(url, c.title, referer: c.url);
  }

  final _downloading = <String>{};

  /// 下载文件到书籍下载目录（Pref.bookDownloadDir 自选目录
  /// 优先，未选走应用目录，NovelDownloadService 统一口径），
  /// 带源 headers/cookie，进度与完成路径 toast 提示。
  Future<void> _downloadFile(
    String rawUrl,
    String title, {
    String referer = '',
  }) async {
    final (url, option) = LegadoHttp.splitOption(rawUrl);
    if (!_downloading.add(url)) {
      SmartDialog.showToast('正在下载中');
      return;
    }
    File? partFile;
    try {
      final dir = Directory(NovelDownloadService.downloadRootPath);
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final savePath = p.join(dir.path, _downloadFileName(url, title));
      var headers = await LegadoBookService.downloadHeaders(
        book.source,
        url,
        referer: referer.isNotEmpty ? referer : book.bookUrl,
        cancelToken: _token,
      );
      final optHeaders = option['headers'];
      if (optHeaders is Map) {
        optHeaders.forEach((k, v) => headers[k.toString()] = v.toString());
      }
      SmartDialog.showToast('开始下载「$title」');
      // 流式下载到 .part 临时文件：可取消（退出详情即停）、
      // 连接/接收超时、手动跟重定向（跨 host 剥登录头）、
      // 验完内容才改名落正式文件，半成品不冒充完成
      partFile = File(
        '$savePath.part-${DateTime.now().microsecondsSinceEpoch}',
      );
      final sink = partFile.openWrite();
      var received = 0;
      var lastBucket = -1;
      String disposition = '';
      String contentType = '';
      var current = url;
      try {
        for (var hop = 0; hop <= 6; hop++) {
          if (_token.isCancelled) throw '已取消';
          final dioCancel = CancelToken();
          unawaited(_token.onCancel.then((_) {
            if (!dioCancel.isCancelled) dioCancel.cancel('cancelled');
          }));
          final resp = await Dio().get<ResponseBody>(
            current,
            cancelToken: dioCancel,
            options: Options(
              headers: headers,
              responseType: ResponseType.stream,
              followRedirects: false,
              connectTimeout: const Duration(seconds: 15),
              receiveTimeout: const Duration(seconds: 30),
              validateStatus: (st) => st != null && st < 500,
            ),
          );
          final status = resp.statusCode ?? 0;
          final location = resp.headers.value('location') ?? '';
          if (status >= 300 && status < 400 && location.isNotEmpty) {
            if (!dioCancel.isCancelled) dioCancel.cancel('redirect');
            final next =
                Uri.parse(current).resolve(location).toString();
            if (Uri.tryParse(next)?.host !=
                Uri.tryParse(current)?.host) {
              headers = {
                for (final e in headers.entries)
                  if (!const {'cookie', 'authorization'}
                      .contains(e.key.toLowerCase()))
                    e.key: e.value,
              };
            }
            current = next;
            continue;
          }
          if (status >= 400) throw 'HTTP $status';
          disposition =
              (resp.headers.value('content-disposition') ?? '')
                  .toLowerCase();
          contentType =
              (resp.headers.value('content-type') ?? '').toLowerCase();
          final total =
              int.tryParse(resp.headers.value('content-length') ?? '') ??
                  -1;
          await for (final chunk in resp.data!.stream) {
            sink.add(chunk);
            received += chunk.length;
            if (total > 0) {
              final bucket = received * 10 ~/ total;
              if (bucket != lastBucket && bucket < 10) {
                lastBucket = bucket;
                SmartDialog.showToast('下载中 ${bucket * 10}%');
              }
            }
          }
          break;
        }
      } finally {
        await sink.close();
      }
      if (_token.isCancelled) throw '已取消';
      // 验内容：HTML 错误页/JSON 错误响应也返回 200，
      // 以前直接报下载完成（审计中等项）
      final ext = p.extension(savePath).toLowerCase();
      var badContent = contentType.contains('text/html') &&
          !disposition.contains('attachment');
      String? badReason;
      if (partFile.existsSync() && received > 0) {
        final raf = await partFile.open();
        try {
          final head = await raf.read(512);
          final text = String.fromCharCodes(
            head.where((b) => b < 128),
          ).trimLeft().toLowerCase();
          if (text.startsWith('<!doctype') ||
              text.startsWith('<html') ||
              text.startsWith('<head') ||
              text.startsWith('<body')) {
            badContent = true;
            badReason = '返回的是网页不是文件，可能需要登录这个书源';
          } else if (text.startsWith('{') &&
              (text.contains('"code"') ||
                  text.contains('"error"') ||
                  text.contains('"msg"') ||
                  text.contains('"message"')) &&
              ext != '.json') {
            badContent = true;
            badReason = '返回的是错误信息不是文件，可能需要登录这个书源';
          } else if ((ext == '.epub' || ext == '.zip' || ext == '.cbz') &&
              !(head.length > 2 && head[0] == 0x50 && head[1] == 0x4B)) {
            badContent = true;
            badReason = '文件内容与扩展名不符，下载到的不是真文件';
          } else if (ext == '.pdf' && !text.startsWith('%pdf')) {
            badContent = true;
            badReason = '文件内容与扩展名不符，下载到的不是真文件';
          }
        } finally {
          await raf.close();
        }
      }
      if (badContent && ext != '.html' && ext != '.htm') {
        SmartDialog.showToast('下载失败：${badReason ?? '返回的不是文件'}');
        return;
      }
      if (!partFile.existsSync() || received == 0) {
        SmartDialog.showToast('下载失败：文件为空');
        return;
      }
      // 改名落正式文件：期间同名文件被占就换序号名
      var finalPath = savePath;
      var n = 1;
      while (File(finalPath).existsSync()) {
        finalPath = p.join(
          dir.path,
          '${p.basenameWithoutExtension(savePath)} ($n)'
          '${p.extension(savePath)}',
        );
        n++;
      }
      await partFile.rename(finalPath);
      partFile = null;
      SmartDialog.showToast('下载完成：$finalPath');
    } catch (e) {
      if (!_token.isCancelled) {
        SmartDialog.showToast('下载失败：$e');
      }
    } finally {
      // 失败/取消清 .part 残留，不留孤儿半成品
      try {
        if (partFile != null && partFile.existsSync()) {
          await partFile.delete();
        }
      } catch (_) {}
      _downloading.remove(url);
    }
  }

  /// 下载文件名：地址尾段优先（带扩展名），没有就用
  /// 书名/章名拼地址扩展名；非法字符清洗，重名加序号。
  String _downloadFileName(String url, String title) {
    String clean(String s) =>
        s.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    var name = '';
    final uri = Uri.tryParse(url);
    if (uri != null && uri.pathSegments.isNotEmpty) {
      try {
        name = clean(Uri.decodeComponent(uri.pathSegments.last));
      } catch (_) {
        name = clean(uri.pathSegments.last);
      }
    }
    if (name.isEmpty || !name.contains('.')) {
      final ext = name.contains('.') ? p.extension(name) : '';
      final base = clean(title.isEmpty ? book.name : title);
      name = ext.isNotEmpty ? '$base$ext' : base;
      if (!name.contains('.')) {
        final urlExt = uri == null ? '' : p.extension(uri.path);
        if (urlExt.isNotEmpty) name = '$name$urlExt';
      }
    }
    if (name.isEmpty) name = 'download';
    final dir = NovelDownloadService.downloadRootPath;
    var candidate = name;
    var n = 1;
    while (File(p.join(dir, candidate)).existsSync()) {
      candidate =
          '${p.basenameWithoutExtension(name)} ($n)${p.extension(name)}';
      n++;
    }
    return candidate;
  }

  Future<void> _addShelf() async {
    final item = await _ensureShelf();
    if (item != null) {
      SmartDialog.showToast(
          widget.switchFrom != null ? '换源完成' : '已加入书架');
      setState(() {});
    }
  }

  /// canReName 透传：源允许改名时详情页可改，书架条目同步。
  Future<void> _rename() async {
    final controller = TextEditingController(text: book.name);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('修改书名'),
        content: ClearableTextField(
          controller: controller,
          autofocus: true,
          onSubmitted: (v) => Get.back<String>(result: v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Get.back<String>(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () =>
                Get.back<String>(result: controller.text.trim()),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    if (name == null || name.isEmpty || name == book.name) return;
    book.name = name;
    final item = _shelfItem;
    if (item != null) {
      final renamed = NovelShelfItem.fromJson(
        item.toJson()..['vodName'] = name,
      );
      NovelDownloadService.to.upsertShelfItem(renamed);
      _shelfItem = renamed;
    }
    if (mounted) setState(() {});
  }

  void _switchSource() {
    final item = _shelfItem ?? widget.switchFrom;
    if (item == null) {
      SmartDialog.showToast('先加入书架再换源');
      return;
    }
    goInstant(() => SwitchSourcePage(item: item));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: BookTheme.scaffoldColor,
      appBar: AppBar(
        title: const Text('书籍详情'),
        actions: [
          IconButton(
            icon: const Icon(Icons.image_outlined),
            tooltip: '换封面',
            onPressed: () => goInstant(() => BookCoverPage(
                  name: book.name,
                  author: book.author,
                  onPick: (c, token) async {
                    // 手动换封面：带源头下载、打手动标记，
                    // 自动补/入架不再冲掉；异常如实返回失败
                    try {
                      final item = _shelfItem;
                      if (item != null) {
                        final applied = await BookCoverService.applyToShelf(
                          item,
                          c,
                          manual: true,
                          cancelToken: token,
                        );
                        if (applied.isEmpty) return false;
                        book.coverUrl = applied;
                      } else {
                        final got = await BookCoverService.download(
                          c.coverUrl,
                          source: c.source,
                          cancelToken: token,
                        );
                        if (got == null) return false;
                        book.coverUrl = c.coverUrl;
                      }
                      if (mounted) setState(() {});
                      return true;
                    } catch (_) {
                      return false;
                    }
                  },
                )),
          ),
          IconButton(
            icon: const Icon(Icons.swap_horiz),
            tooltip: '换源',
            onPressed: _switchSource,
          ),
        ],
      ),
      body: Obx(() {
        final loading = _loading.value;
        final error = _error.value;
        final chapters = List.of(_chapters);
        if (loading) {
          return const Center(child: CircularProgressIndicator());
        }
        if (error.isNotEmpty && chapters.isEmpty) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(error,
                      textAlign: TextAlign.center,
                      style: TextStyle(color: BookTheme.text2)),
                  const SizedBox(height: 16),
                  FilledButton(onPressed: _load, child: const Text('重试')),
                ],
              ),
            ),
          );
        }
        return ListView(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: SizedBox(
                      width: 84,
                      height: 114,
                      child: BookCover(
                        coverUrl: book.coverUrl,
                        title: book.name,
                      ),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(book.name,
                                  style: TextStyle(
                                      fontSize: 19,
                                      fontWeight: FontWeight.w600,
                                      color: BookTheme.text1)),
                            ),
                            BookTypeBadge(source: book.source),
                            if (book.canReName)
                              IconButton(
                                icon: const Icon(Icons.edit_outlined,
                                    size: 18),
                                tooltip: '修改书名',
                                visualDensity: VisualDensity.compact,
                                onPressed: _rename,
                              ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          [
                            if (book.author.isNotEmpty) book.author,
                            book.sourceName,
                          ].join(' · '),
                          style:
                              TextStyle(fontSize: 13, color: BookTheme.text3),
                        ),
                        if (book.kind.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text(book.kind,
                              style: TextStyle(
                                  fontSize: 12, color: BookTheme.text3)),
                        ],
                        if (book.lastChapter.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text('最新：${book.lastChapter}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: 12, color: BookTheme.text3)),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
            if (book.intro.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Text(
                  book.intro,
                  maxLines: 6,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 13, height: 1.5, color: BookTheme.text2),
                ),
              ),
            // downloadUrls 透传：文件类源下载地址，
            // 点按下载、长按复制
            if (book.downloadUrls.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('下载地址',
                        style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: BookTheme.text1)),
                    for (final url in book.downloadUrls)
                      InkWell(
                        onTap: () => unawaited(
                          _downloadFile(url, book.name),
                        ),
                        onLongPress: () async {
                          await Clipboard.setData(
                              ClipboardData(text: url));
                          SmartDialog.showToast('已复制下载地址');
                        },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 3),
                          child: Row(
                            children: [
                              Icon(Icons.download_outlined,
                                  size: 14, color: BookTheme.text3),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(url,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                        fontSize: 12,
                                        color: BookTheme.text3)),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: Row(
                children: [
                  Expanded(
                    child: FilledButton(
                      onPressed:
                          _primaryEnabled ? _primaryAction : null,
                      child: Text(_primaryLabel),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _primaryEnabled ? _addShelf : null,
                      child: Text(widget.switchFrom != null
                          ? '换到这个源'
                          : (_shelfItem == null ? '加入书架' : '已在书架')),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
              child: Text('目录 · 共 ${chapters.length} 章',
                  style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: BookTheme.text1)),
            ),
            for (var i = 0; i < chapters.length; i++)
              ListTile(
                dense: true,
                title: Row(
                  children: [
                    Flexible(
                      child: Text(
                        chapters[i].title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          color: chapters[i].isVolume
                              ? BookTheme.text3
                              : BookTheme.text1,
                          fontWeight: chapters[i].isVolume
                              ? FontWeight.w600
                              : FontWeight.w400,
                        ),
                      ),
                    ),
                    // isVip/isPay 徽标透传
                    if (chapters[i].isVip) _badge('VIP'),
                    if (chapters[i].isPay) _badge('付费'),
                  ],
                ),
                subtitle: chapters[i].updateTime.isEmpty
                    ? null
                    : Text(chapters[i].updateTime,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 11, color: BookTheme.text3)),
                onTap:
                    chapters[i].isVolume ? null : () => _openChapter(i),
              ),
            const SizedBox(height: 24),
          ],
        );
      }),
    );
  }
}

/// 换源候选页：其它源同名书逐批出现，点选进详情确认。
class SwitchSourcePage extends StatefulWidget {
  const SwitchSourcePage({super.key, required this.item});

  final NovelShelfItem item;

  @override
  State<SwitchSourcePage> createState() => _SwitchSourcePageState();
}

class _SwitchSourcePageState extends State<SwitchSourcePage> {
  final _results = RxList<LegadoBook>();
  final _searching = true.obs;
  bool _cancelled = false;
  final _token = LegadoWebViewCancelToken();

  @override
  void initState() {
    super.initState();
    unawaited(_run());
  }

  @override
  void dispose() {
    _cancelled = true;
    _token.cancel();
    super.dispose();
  }

  Future<void> _run() async {
    try {
      await LegadoBookService.switchCandidates(
        widget.item,
        isCancelled: () => _cancelled,
        cancelToken: _token,
        onBatch: (books) {
          _results..addAll(books)..refresh();
        },
      );
    } catch (_) {}
    _searching.value = false;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: BookTheme.scaffoldColor,
      appBar: AppBar(title: Text('换源 · ${widget.item.vodName}')),
      body: Obx(() {
        final searching = _searching.value;
        final results = List.of(_results);
        if (results.isEmpty) {
          return Center(
            child: searching
                ? const CircularProgressIndicator()
                : Text('其它书源没找到这本书',
                    style: TextStyle(color: BookTheme.text3)),
          );
        }
        return Column(
          children: [
            if (searching) const LinearProgressIndicator(),
            Expanded(
              child: ListView.builder(
                itemCount: results.length,
                itemBuilder: (_, i) => ListTile(
                  title: Row(
                    children: [
                      Flexible(
                        child: Text(results[i].name,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                      ),
                      BookTypeBadge(source: results[i].source),
                    ],
                  ),
                  subtitle: Text(
                    [results[i].author, results[i].sourceName]
                        .where((s) => s.isNotEmpty)
                        .join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onTap: () => goInstant(
                    () => BookInfoPage(
                      book: results[i],
                      switchFrom: widget.item,
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      }),
    );
  }
}
