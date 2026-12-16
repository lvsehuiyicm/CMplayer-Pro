import 'dart:async' show unawaited;
import 'dart:io' show File;

import 'package:dio/dio.dart';
import 'package:ds_player/services/book/legado_book_service.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_source_service.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:path/path.dart' as path;
import 'package:pdfx/pdfx.dart';

/// 联网封面候选（来自用户自己导入的书源搜索结果）。
class BookCoverCandidate {
const BookCoverCandidate({
required this.coverUrl,
required this.bookName,
required this.author,
required this.sourceName,
required this.score,
});

final String coverUrl;
final String bookName;
final String author;
final String sourceName;
final int score;
}

/// 无封面联网补封面（xu 2026-12-16）：按书名/作者在已导入
/// 书源里搜同名书，取封面下载缓存到本地书文件夹；找不到/
/// 下载失败保留书脊，不假装。手动换封面走候选列表挑选。
abstract final class BookCoverService {
static final _dio = Dio(
BaseOptions(
connectTimeout: const Duration(seconds: 10),
receiveTimeout: const Duration(seconds: 15),
responseType: ResponseType.bytes,
followRedirects: true,
maxRedirects: 6,
validateStatus: (s) => s!= null && s < 400,
),
);

static const _ua =
'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
'(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36';

/// 书架自动补封面：同一本同时只跑一个，失败 10 分钟内不重试
/// （书架 rebuild 不反复打源站），全局最多 2 本并行。
static final _inFlight = <String>{};
static final _failedAt = <String, DateTime>{};
static var _running = 0;
static final _queue = <NovelShelfItem>[];

static String _norm(String s) => s
.toLowerCase()
.replaceAll(RegExp(r'[\s《》\[\]（）()·:：,，.。\-_—]'), '');

/// 候选打分：书名全等最高，作者相符加分；书名对不上直接淘汰，
/// 防把同名不同书/搜错的封面贴上去。
static int scoreOf(String name, String author, LegadoBook book) {
final n = _norm(name);
final bn = _norm(book.name);
if (n.isEmpty || bn.isEmpty) return -1;
var score = -1;
if (bn == n) {
score = 100;
} else if (bn.startsWith(n) || n.startsWith(bn)) {
score = 70;
} else if (bn.contains(n) || n.contains(bn)) {
score = 50;
}
if (score < 0) return -1;
final a = _norm(author);
final ba = _norm(book.author);
if (a.isNotEmpty && ba.isNotEmpty) {
if (ba == a) {
score += 40;
} else if (ba.contains(a) || a.contains(ba)) {
score += 25;
} else {
score -= 30;
}
}
return score;
}

/// 在已导入书源里搜封面候选（去重、按分排序）。
/// [want] 够数且已有高分（书名全等+作者符）可提前停，
/// 不必把几百个源全打一遍；手动挑选传大 want 拿更多选择。
static Future<List<BookCoverCandidate>> candidates(
String name,
String author, {
int want = 1,
Duration budget = const Duration(seconds: 30),
}) async {
final sources = LegadoSourceService.to.searchable;
if (sources.isEmpty || name.trim().isEmpty) return const [];
final found = <String, BookCoverCandidate>{};
final deadline = DateTime.now().add(budget);
var next = 0;
bool enough() =>
found.length >= want &&
found.values.any((c) => c.score >= 125);
Future<void> worker() async {
while (!enough() && DateTime.now().isBefore(deadline)) {
final i = next++;
if (i >= sources.length) return;
try {
// 补封面批量搜抑制可见浏览器
final books = await LegadoBookService.searchOne(sources[i], name,
interactive: false)
.timeout(const Duration(seconds: 15));
for (final book in books) {
final cover = book.coverUrl.trim();
if (!cover.startsWith('http')) continue;
final score = scoreOf(name, author, book);
if (score < 50) continue;
final old = found[cover];
if (old == null || score > old.score) {
found[cover] = BookCoverCandidate(
coverUrl: cover,
bookName: book.name,
author: book.author,
sourceName: book.sourceName,
score: score,
);
}
}
} catch (_) {
// 单源失败跳过，继续下一源
}
}
}

await Future.wait([for (var i = 0; i < 6; i++) worker()]);
final list = found.values.toList()
..sort((a, b) => b.score.compareTo(a.score));
return list;
}

/// 下载封面图字节并校验真是图片（防把 HTML 错误页当封面）。
/// 返回 (字节, 扩展名)，失败返回 null。
static Future<(List<int>, String)?> download(String url) async {
try {
final resp = await _dio.get<List<int>>(
url,
options: Options(headers: {
'User-Agent': _ua,
'Accept': 'image/*,*/*;q=0.8',
'Referer': Uri.tryParse(url)?.origin?? '',
}),
);
final bytes = resp.data?? const <int>[];
if (bytes.length < 1024 || bytes.length > 8 * 1024 * 1024) {
return null;
}
final ext = _imageExt(bytes);
if (ext == null) return null;
return (bytes, ext);
} catch (_) {
return null;
}
}

static String? _imageExt(List<int> b) {
if (b.length > 3 && b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF) {
return 'jpg';
}
if (b.length > 4 &&
b[0] == 0x89 &&
b[1] == 0x50 &&
b[2] == 0x4E &&
b[3] == 0x47) {
return 'png';
}
if (b.length > 12 &&
String.fromCharCodes(b.sublist(0, 4)) == 'RIFF' &&
String.fromCharCodes(b.sublist(8, 12)) == 'WEBP') {
return 'webp';
}
if (b.length > 4 && String.fromCharCodes(b.sublist(0, 4)) == 'GIF8') {
return 'gif';
}
return null;
}

/// 把候选封面下载缓存进书文件夹并更新书架条目。
/// 成功返回本地 file:// 地址，失败返回空串（保留原封面/书脊）。
static Future<String> applyToShelf(
NovelShelfItem item,
BookCoverCandidate candidate,
) async {
final got = await download(candidate.coverUrl);
if (got == null) return '';
if (!NovelDownloadService.to.items.containsKey(item.key)) return '';
final (bytes, ext) = got;
final file =
File(path.join(NovelDownloadService.bookDir(item.key).path,
'cover_net.$ext'));
await file.writeAsBytes(bytes, flush: true);
item.vodPic = 'file://${file.path}';
NovelDownloadService.to.upsertShelfItem(item);
return item.vodPic;
}

/// 书架无封面条目自动补：排队后台跑，不挡书架显示，
/// 补到后条目更新书架自动刷新；找不到保留书脊。
static void ensureForShelfItems(List<NovelShelfItem> items) {
for (final item in items) {
// 封面路径失效（改下载目录/文件被清）当无封面重新补，不留死书脊
if (item.vodPic.startsWith('file://')) {
String fp;
try { fp = Uri.parse(item.vodPic).toFilePath(); } catch (_) { fp = item.vodPic.substring(7); }
if (!File(fp).existsSync()) item.vodPic = '';
}
if (item.vodPic.isNotEmpty) continue;
if (_inFlight.contains(item.key)) continue;
final failed = _failedAt[item.key];
if (failed!= null &&
DateTime.now().difference(failed) <
const Duration(minutes: 10)) {
continue;
}
_inFlight.add(item.key);
_queue.add(item);
}
_pump();
}

static void _pump() {
while (_queue.isNotEmpty && (_running < 2 || (_running < 6 && _queue.first.kind == ShelfKind.local))) {
final item = _queue.removeAt(0);
_running++;
unawaited(() async {
try {
// 本地书先从书本身提取封面（epub/mobi/original/同名图，
// pdf 渲染首页），本地没有才联网找（xu 2026-12-16）
if (await NovelDownloadService.to.ensureLocalCover(item)) {
return;
}
if (item.format == 'pdf' && await _pdfFirstPageCover(item)) {
return;
}
final list = await candidates(item.vodName, item.author);
var ok = false;
for (final c in list.take(3)) {
if ((await applyToShelf(item, c)).isNotEmpty) {
ok = true;
break;
}
}
if (!ok) _failedAt[item.key] = DateTime.now();
} catch (_) {
_failedAt[item.key] = DateTime.now();
} finally {
_running--;
_inFlight.remove(item.key);
_pump();
}
}());
}
}


/// PDF 封面 = 首页渲染图，缓存进书文件夹。
static Future<bool> _pdfFirstPageCover(NovelShelfItem item) async {
PdfDocument? doc;
PdfPage? page;
try {
final pdfPath = NovelDownloadService.pdfFilePath(item.key);
final source = File(pdfPath).existsSync()
? pdfPath
: (item.localPath.isNotEmpty && File(item.localPath).existsSync()
? item.localPath
: '');
if (source.isEmpty) return false;
doc = await PdfDocument.openFile(source);
if (doc.pagesCount < 1) return false;
page = await doc.getPage(1);
const width = 480.0;
final height = page.width > 0 ? width * page.height / page.width : 640.0;
final image = await page.render(
width: width,
height: height,
format: PdfPageImageFormat.jpeg,
backgroundColor: '#FFFFFF',
);
final bytes = image?.bytes;
if (bytes == null || bytes.length < 100) return false;
final file = File(path.join(
NovelDownloadService.bookDir(item.key).path, 'cover.jpg'));
await file.writeAsBytes(bytes, flush: true);
item.vodPic = 'file://${file.path}';
NovelDownloadService.to.upsertShelfItem(item);
return true;
} catch (_) {
return false;
} finally {
try {
await page?.close();
} catch (_) {}
try {
await doc?.close();
} catch (_) {}
}
}

/// 详情页无封面：搜一张回来直接显示（不入书架也先有封面看），
/// 已在书架的顺手缓存落盘。返回封面地址，找不到返回空串。
static Future<String> fillBookCover(LegadoBook book) async {
if (book.coverUrl.isNotEmpty) return book.coverUrl;
final list = await candidates(book.name, book.author);
for (final c in list.take(3)) {
final got = await download(c.coverUrl);
if (got == null) continue;
book.coverUrl = c.coverUrl;
final item =
NovelDownloadService.to.items[LegadoBookService.shelfKeyOf(book)];
if (item!= null && item.vodPic.isEmpty) {
await applyToShelf(item, c);
}
return book.coverUrl;
}
return '';
}
}
