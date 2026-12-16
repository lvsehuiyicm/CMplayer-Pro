import 'dart:convert' show utf8;
import 'dart:typed_data' show Uint8List;

import 'package:archive/archive.dart' show Archive, ArchiveFile, ZipDecoder;
import 'package:collection/collection.dart' show IterableExtension;
import 'package:ds_player/services/book/local_book_parse.dart';
import 'package:path/path.dart' as p;

/// EPUB 本地导入解析：container.xml 定位 OPF → metadata（书名/作者/
/// 封面）+ manifest + spine 顺序逐章 XHTML 转纯文本，章节名优先取
/// nav/ncx 目录，其次章内 title/h1。DRM 加密（META-INF/encryption.xml
/// 且正文不可读）与损坏包抛中文异常，调用方 toast。
abstract final class EpubImport {
  /// 解析 epub 字节。fallbackTitle = 文件名（OPF 无 dc:title 时用）
  static ParsedLocalBook parse(List<int> bytes, {required String fallbackTitle}) {
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes);
    } catch (_) {
      throw const LocalBookParseException('不是有效的 epub 文件（解压失败）');
    }
    final files = <String, ArchiveFile>{};
    for (final f in archive) {
      if (!f.isFile) continue;
      files[_normalize(f.name)] = f;
    }
    if (files.isEmpty) {
      throw const LocalBookParseException('epub 里没有文件');
    }
    final opfPath = _findOpfPath(files);
    final opf = _readText(files[opfPath]);
    if (opf == null) {
      throw const LocalBookParseException('epub 缺少 OPF 目录文件，无法导入');
    }
    final opfDir = p.posix.dirname(opfPath);

    final title = xmlElementText(opf, 'title');
    final author = xmlElementText(opf, 'creator');

    // manifest: id → (href, media-type, properties)
    final manifest = <String, ({String href, String type, String props})>{};
    for (final m in RegExp(r'<item\b[^>]*>', caseSensitive: false)
        .allMatches(opf)) {
      final tag = m.group(0)!;
      final id = xmlAttr(tag, 'id') ?? '';
      final href = xmlAttr(tag, 'href') ?? '';
      if (id.isEmpty || href.isEmpty) continue;
      manifest[id] = (
        href: href,
        type: xmlAttr(tag, 'media-type') ?? '',
        props: xmlAttr(tag, 'properties') ?? '',
      );
    }
    // spine: idref 顺序 = 阅读顺序；toc 属性指向 ncx
    final spineIds = <String>[];
    var ncxId = '';
    final spineTag =
        RegExp(r'<spine\b[^>]*>', caseSensitive: false).firstMatch(opf);
    if (spineTag != null) {
      ncxId = xmlAttr(spineTag.group(0)!, 'toc') ?? '';
    }
    for (final m in RegExp(r'<itemref\b[^>]*>', caseSensitive: false)
        .allMatches(opf)) {
      final idref = xmlAttr(m.group(0)!, 'idref') ?? '';
      if (idref.isNotEmpty) spineIds.add(idref);
    }
    if (spineIds.isEmpty) {
      throw const LocalBookParseException('epub 没有章节目录（spine 为空）');
    }

    // 目录：nav（epub3）优先，ncx（epub2）兜底；条目带层级与锚点，
    // 章序在 spine 映射后回填。tocNames 供章节命名（key = 包内路径）
    final rawToc = <({String title, String path, int level, String anchor})>[];
    for (final item in manifest.values) {
      if (!item.props.split(RegExp(r'\s+')).contains('nav')) continue;
      final navPath = _resolve(opfDir, item.href);
      final nav = _readText(files[navPath]);
      if (nav != null) _parseNav(nav, p.posix.dirname(navPath), rawToc);
    }
    if (rawToc.isEmpty && ncxId.isNotEmpty && manifest[ncxId] != null) {
      final ncxPath = _resolve(opfDir, manifest[ncxId]!.href);
      final ncx = _readText(files[ncxPath]);
      if (ncx != null) _parseNcx(ncx, p.posix.dirname(ncxPath), rawToc);
    }
    final tocNames = <String, String>{
      for (final e in rawToc) e.path: e.title,
    };

    final chapters = <({String title, String content})>[];
    final htmlChapters = <String>[];
    final chapterIndexByPath = <String, int>{};
    for (final id in spineIds) {
      final item = manifest[id];
      if (item == null) continue;
      if (!item.type.contains('html') && !item.type.contains('xml')) continue;
      final path = _resolve(opfDir, item.href);
      final html = _readText(files[path]);
      if (html == null) continue;
      final text = htmlToPlainText(html);
      if (text.trim().isEmpty && !html.contains('<img')) continue;
      var name = tocNames[path] ?? '';
      if (name.isEmpty) name = htmlChapterTitle(html);
      if (name.isEmpty) name = '第 ${chapters.length + 1} 章';
      chapterIndexByPath[path] = chapters.length;
      chapters.add((title: name, content: text));
      // 原版 XHTML：资源引用改写为 original/ 根相对路径（章文件落
      // original/<序>.html，资源落 original/<包内路径>），脚本剥除
      htmlChapters.add(_rewriteRefs(html, p.posix.dirname(path)));
    }
    if (chapters.isEmpty) {
      final encrypted = files.keys
          .any((k) => k.toLowerCase() == 'meta-inf/encryption.xml');
      throw LocalBookParseException(
        encrypted ? '该 epub 有 DRM 加密，无法导入' : 'epub 里没有可读的章节正文',
      );
    }

    final cover = _findCover(opf, manifest, spineIds, opfDir, files);
    // 原版资源：图片/CSS/字体（总量封顶防爆盘，超限的跳过该文件）
    final assets = <String, Uint8List>{};
    var assetBytes = 0;
    for (final entry in files.entries) {
      final lower = entry.key.toLowerCase();
      final isAsset = lower.endsWith('.css') ||
          lower.endsWith('.jpg') ||
          lower.endsWith('.jpeg') ||
          lower.endsWith('.png') ||
          lower.endsWith('.gif') ||
          lower.endsWith('.webp') ||
          lower.endsWith('.svg') ||
          lower.endsWith('.ttf') ||
          lower.endsWith('.otf') ||
          lower.endsWith('.woff') ||
          lower.endsWith('.woff2');
      if (!isAsset) continue;
      final bytes = entry.value.content as List<int>;
      if (bytes.isEmpty || assetBytes + bytes.length > 120 * 1024 * 1024) {
        continue;
      }
      assetBytes += bytes.length;
      assets[entry.key] = Uint8List.fromList(bytes);
    }
    final toc = <BookTocEntry>[
      for (final e in rawToc)
        if (chapterIndexByPath[e.path] != null)
          (
            title: e.title,
            chapterIndex: chapterIndexByPath[e.path]!,
            level: e.level,
            anchor: e.anchor,
          ),
    ];
    return ParsedLocalBook(
      title: title.isEmpty ? fallbackTitle : title,
      author: author,
      chapters: chapters,
      htmlChapters: htmlChapters,
      toc: toc,
      assets: assets,
      coverBytes: cover?.bytes,
      coverExt: cover?.ext ?? 'jpg',
    );
  }

  static String _normalize(String name) =>
      name.replaceAll('\\', '/').replaceFirst(RegExp(r'^\./'), '');

  /// container.xml 的 rootfile full-path；缺失时包内找第一个 .opf
  static String _findOpfPath(Map<String, ArchiveFile> files) {
    final container = _readText(files['META-INF/container.xml'] ??
        files['meta-inf/container.xml']);
    if (container != null) {
      for (final m in RegExp(r'<rootfile\b[^>]*>', caseSensitive: false)
          .allMatches(container)) {
        final full = xmlAttr(m.group(0)!, 'full-path') ?? '';
        if (full.isNotEmpty && files.containsKey(_normalize(full))) {
          return _normalize(full);
        }
      }
    }
    for (final name in files.keys) {
      if (name.toLowerCase().endsWith('.opf')) return name;
    }
    return '';
  }

  /// href（可能带 #fragment、百分号编码）→ 包内规范路径
  static String _resolve(String baseDir, String href) {
    var h = href.split('#').first;
    try {
      h = Uri.decodeComponent(h);
    } catch (_) {}
    final joined = (baseDir == '.' || baseDir.isEmpty) ? h : '$baseDir/$h';
    return p.posix.normalize(joined).replaceFirst(RegExp(r'^\./'), '');
  }

  static String? _readText(ArchiveFile? file) {
    if (file == null) return null;
    try {
      return utf8.decode(file.content as List<int>, allowMalformed: true);
    } catch (_) {
      return null;
    }
  }

  /// epub3 nav：a 标签 href → 链接文本；层级按嵌套 ol 深度近似
  /// （扫描标签流计 ol 开闭），锚点保留 fragment
  static void _parseNav(
    String nav,
    String navDir,
    List<({String title, String path, int level, String anchor})> out,
  ) {
    final tokenRe = RegExp(
      r'<ol\b[^>]*>|</ol\s*>|<a\b[^>]*href\s*=\s*(?:"([^"]*)"|' "'([^']*)'" r')[^>]*>(.*?)</a\s*>',
      caseSensitive: false,
      dotAll: true,
    );
    var depth = 0;
    for (final m in tokenRe.allMatches(nav)) {
      final token = m.group(0)!;
      final lower = token.toLowerCase();
      if (lower.startsWith('<ol')) {
        depth++;
        continue;
      }
      if (lower.startsWith('</ol')) {
        if (depth > 0) depth--;
        continue;
      }
      final href = m.group(1) ?? m.group(2) ?? '';
      final name = stripHtmlTags(m.group(3)!);
      if (href.isEmpty || name.isEmpty) continue;
      out.add((
        title: name,
        path: _resolve(navDir, href),
        level: (depth - 1).clamp(0, 4),
        anchor: href.contains('#') ? href.split('#').last : '',
      ));
    }
  }

  /// epub2 ncx：navPoint 嵌套层级（标签流计深度）+ text/content src
  static void _parseNcx(
    String ncx,
    String ncxDir,
    List<({String title, String path, int level, String anchor})> out,
  ) {
    final tokenRe = RegExp(
      r'<navPoint\b[^>]*>|</navPoint\s*>|<text>(.*?)</text\s*>|<content\b[^>]*>',
      caseSensitive: false,
      dotAll: true,
    );
    var depth = 0;
    var pendingName = '';
    var pendingLevel = 0;
    for (final m in tokenRe.allMatches(ncx)) {
      final token = m.group(0)!;
      final lower = token.toLowerCase();
      if (lower.startsWith('<navpoint')) {
        depth++;
        pendingLevel = (depth - 1).clamp(0, 4);
      } else if (lower.startsWith('</navpoint')) {
        if (depth > 0) depth--;
      } else if (lower.startsWith('<text')) {
        if (pendingName.isEmpty) {
          pendingName = stripHtmlTags(m.group(1) ?? '');
        }
      } else if (lower.startsWith('<content')) {
        final src = xmlAttr(token, 'src') ?? '';
        if (pendingName.isNotEmpty && src.isNotEmpty) {
          out.add((
            title: pendingName,
            path: _resolve(ncxDir, src),
            level: pendingLevel,
            anchor: src.contains('#') ? src.split('#').last : '',
          ));
        }
        pendingName = '';
      }
    }
  }

  /// 章内资源引用改写：src/href 的相对路径 → 包内规范路径（相对
  /// original/ 根）；外链/data:/锚点不动，脚本标签剥除防执行
  static String _rewriteRefs(String html, String chapterDir) {
    var out = html.replaceAll(
      RegExp(r'<script\b[^>]*>.*?</script\s*>',
          caseSensitive: false, dotAll: true),
      '',
    );
    final attrRe = RegExp(
      r'''(\b(?:src|href)\s*=\s*)(?:"([^"]*)"|'([^']*)')''',
      caseSensitive: false,
    );
    out = out.replaceAllMapped(attrRe, (m) {
      final ref = m.group(2) ?? m.group(3) ?? '';
      if (ref.isEmpty ||
          ref.startsWith('#') ||
          ref.startsWith('data:') ||
          ref.contains('://')) {
        return m.group(0)!;
      }
      final fragment = ref.contains('#') ? '#${ref.split('#').last}' : '';
      return '${m.group(1)}"${_resolve(chapterDir, ref)}$fragment"';
    });
    // CSS url(...) 同改（章内 style 与 style 属性）
    out = out.replaceAllMapped(
      RegExp(r'''url\(\s*["']?([^)"']+)["']?\s*\)'''),
      (m) {
        final ref = m.group(1)!;
        if (ref.startsWith('data:') || ref.contains('://')) {
          return m.group(0)!;
        }
        return 'url("${_resolve(chapterDir, ref)}")';
      },
    );
    return out;
  }

  /// 封面提取（照阅读R口径逐级兜底，xu 2026-12-16 本地书
  /// 在阅读有封面、Pro 没有）：cover-image 属性 → meta cover
  /// （content 可能是 id 也可能是路径）→ guide reference
  /// type=cover（多半指向封面页 xhtml，再从页里取图）→
  /// manifest 里 id/href 含 cover/封面 的条目 → spine 前几页
  /// （封面页/书名页）的首图 → 包内文件名含 cover 的图 →
  /// 包内最大的一张图。路径大小写不敏感、href 百分号编码、
  /// 封面页包图（img/image/background）都认；纯矢量 svg
  /// 渲染不了跳过继续找栅格图。
  static ({Uint8List bytes, String ext})? _findCover(
    String opf,
    Map<String, ({String href, String type, String props})> manifest,
    List<String> spineIds,
    String opfDir,
    Map<String, ArchiveFile> files,
  ) {
    final byLower = <String, String>{
      for (final k in files.keys) k.toLowerCase(): k,
    };
    ArchiveFile? lookup(String path) =>
        files[path] ?? files[byLower[path.toLowerCase()] ?? ''];

    ({Uint8List bytes, String ext})? asImage(List<int> bytes) {
      if (bytes.length < 100) return null;
      final ext = _imageExt(bytes);
      if (ext == null) return null;
      return (bytes: Uint8List.fromList(bytes), ext: ext);
    }

    ({Uint8List bytes, String ext})? fromHref(String href, [int depth = 0, String? baseDir]) {
      if (href.isEmpty || depth > 2) return null;
      final path = _resolve(baseDir ?? opfDir, href);
      final file = lookup(path);
      if (file == null) return null;
      final bytes = file.content as List<int>;
      final direct = asImage(bytes);
      if (direct != null) return direct;
      final lower = path.toLowerCase();
      if (!lower.endsWith('.xhtml') &&
          !lower.endsWith('.html') &&
          !lower.endsWith('.htm') &&
          !lower.endsWith('.svg') &&
          !lower.endsWith('.xml')) {
        return null;
      }
      final doc = _readText(file);
      if (doc == null) return null;
      final dir = p.posix.dirname(path);
      final imgRe = RegExp(
        "<(?:img|image)\\b[^>]*?(?:src|xlink:href|href)\\s*=\\s*"
        "(?:\"([^\"]*)\"|'([^']*)')",
        caseSensitive: false,
      );
      for (final m in imgRe.allMatches(doc)) {
        final ref = m.group(1) ?? m.group(2) ?? '';
        if (ref.isEmpty || ref.startsWith('data:') || ref.contains('://')) {
          continue;
        }
        final got = fromHref(ref, depth + 1, dir);
        if (got != null) return got;
      }
      for (final m
          in RegExp(r'''url\(\s*["']?([^)"']+)["']?\s*\)''').allMatches(doc)) {
        final ref = m.group(1)!;
        if (ref.startsWith('data:') || ref.contains('://')) continue;
        final got = fromHref(ref, depth + 1, dir);
        if (got != null) return got;
      }
      return null;
    }

    for (final item in manifest.values) {
      if (!item.props.split(RegExp(r'\s+')).contains('cover-image')) {
        continue;
      }
      final got = fromHref(item.href);
      if (got != null) return got;
    }
    for (final m
        in RegExp(r'<meta\b[^>]*>', caseSensitive: false).allMatches(opf)) {
      final tag = m.group(0)!;
      if ((xmlAttr(tag, 'name') ?? '').toLowerCase() != 'cover') continue;
      final content = xmlAttr(tag, 'content') ?? '';
      if (content.isEmpty) continue;
      final item = manifest[content] ??
          manifest.entries
              .where((e) => e.key.toLowerCase() == content.toLowerCase())
              .map((e) => e.value)
              .firstOrNull;
      final got = fromHref(item?.href ?? content);
      if (got != null) return got;
    }
    for (final m in RegExp(r'<reference\b[^>]*>', caseSensitive: false)
        .allMatches(opf)) {
      final tag = m.group(0)!;
      if (!(xmlAttr(tag, 'type') ?? '').toLowerCase().contains('cover')) {
        continue;
      }
      final got = fromHref(xmlAttr(tag, 'href') ?? '');
      if (got != null) return got;
    }
    for (final entry in manifest.entries) {
      final hay = '${entry.key} ${entry.value.href}'.toLowerCase();
      if (!hay.contains('cover') && !hay.contains('封面')) continue;
      final got = fromHref(entry.value.href);
      if (got != null) return got;
    }
    for (final id in spineIds.take(3)) {
      final item = manifest[id];
      if (item == null) continue;
      final got = fromHref(item.href);
      if (got != null) return got;
    }
    for (final entry in files.entries) {
      final lower = entry.key.toLowerCase();
      if (!lower.contains('cover') && !lower.contains('封面')) continue;
      final got = asImage(entry.value.content as List<int>);
      if (got != null) return got;
    }
    ({Uint8List bytes, String ext})? best;
    for (final entry in files.entries) {
      final bytes = entry.value.content as List<int>;
      if (best != null && bytes.length <= best.bytes.length) continue;
      final got = asImage(bytes);
      if (got != null) best = got;
    }
    return best;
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
    if (b.length > 2 && b[0] == 0x42 && b[1] == 0x4D) return 'bmp';
    return null;
  }

  /// 只提取封面（旧书补封面用，不拆全书）：解包定位 OPF 后
  /// 走与导入同一套 _findCover。失败返回 null 不抛。
  static ({Uint8List bytes, String ext})? extractCover(List<int> bytes) {
    try {
      final archive = ZipDecoder().decodeBytes(bytes);
      final files = <String, ArchiveFile>{};
      for (final f in archive) {
        if (f.isFile) files[_normalize(f.name)] = f;
      }
      final opfPath = _findOpfPath(files);
      final opf = _readText(files[opfPath]);
      if (opf == null) return null;
      final manifest = <String, ({String href, String type, String props})>{};
      for (final m
          in RegExp(r'<item\b[^>]*>', caseSensitive: false).allMatches(opf)) {
        final tag = m.group(0)!;
        final id = xmlAttr(tag, 'id') ?? '';
        final href = xmlAttr(tag, 'href') ?? '';
        if (id.isEmpty || href.isEmpty) continue;
        manifest[id] = (
          href: href,
          type: xmlAttr(tag, 'media-type') ?? '',
          props: xmlAttr(tag, 'properties') ?? '',
        );
      }
      final spineIds = <String>[
        for (final m in RegExp(r'<itemref\b[^>]*>', caseSensitive: false)
            .allMatches(opf))
          if ((xmlAttr(m.group(0)!, 'idref') ?? '').isNotEmpty)
            xmlAttr(m.group(0)!, 'idref')!,
      ];
      return _findCover(
          opf, manifest, spineIds, p.posix.dirname(opfPath), files);
    } catch (_) {
      return null;
    }
  }

}
