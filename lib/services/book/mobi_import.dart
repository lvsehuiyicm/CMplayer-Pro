import 'dart:convert' show utf8;
import 'dart:typed_data' show Uint8List;

import 'package:ds_player/services/book/local_book_parse.dart';

/// MOBI / AZW3 本地导入解析（务实子集）：
/// PalmDB 记录表 → PalmDOC 头 + MOBI 头 + EXTH（书名/作者/封面偏移）→
/// 正文记录逐条解压（无压缩 / PalmDOC LZ77）→ 按编码解码 HTML →
/// 按分页符/标题切章转纯文本。
/// 不支持并明确报错：HUFF/CDIC 压缩、DRM 加密、纯 KF8 的 azw3
/// （无 MOBI 回退正文记录时）；混合 azw3 走其中的 MOBI 正文。
abstract final class MobiImport {
  static ParsedLocalBook parse(
    List<int> bytes, {
    required String fallbackTitle,
    required bool isAzw3,
  }) {
    final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    if (data.length < 78) {
      throw const LocalBookParseException('文件太小，不是有效的 mobi/azw3');
    }
    // PalmDB：记录数在 76，记录表自 78 起每条 8 字节（偏移 4 + 属性/ID 4）
    final numRecords = _u16(data, 76);
    if (numRecords == 0 || 78 + numRecords * 8 > data.length) {
      throw const LocalBookParseException('mobi 记录表损坏，无法导入');
    }
    final offsets = <int>[
      for (var i = 0; i < numRecords; i++) _u32(data, 78 + i * 8),
    ];
    Uint8List record(int index) {
      if (index < 0 || index >= offsets.length) return Uint8List(0);
      final start = offsets[index];
      final end = index + 1 < offsets.length ? offsets[index + 1] : data.length;
      if (start < 0 || start >= data.length || end <= start) {
        return Uint8List(0);
      }
      return Uint8List.sublistView(data, start, end.clamp(0, data.length));
    }

    final rec0 = record(0);
    if (rec0.length < 16 + 24) {
      throw const LocalBookParseException('mobi 头损坏，无法导入');
    }
    final compression = _u16(rec0, 0);
    final textLength = _u32(rec0, 4);
    final textRecordCount = _u16(rec0, 8);
    final encryption = _u16(rec0, 12);
    if (encryption != 0) {
      throw const LocalBookParseException('该书有 DRM 加密，无法导入');
    }
    if (compression == 17480) {
      throw const LocalBookParseException(
        '该书是 HUFF/CDIC 压缩的 mobi，暂不支持导入（可先转成 epub/txt）',
      );
    }
    if (compression != 1 && compression != 2) {
      throw LocalBookParseException('不支持的 mobi 压缩方式（$compression）');
    }
    if (textRecordCount == 0 || textLength == 0) {
      throw LocalBookParseException(
        isAzw3
            ? '该 azw3 是纯 KF8 格式（无 MOBI 正文），暂不支持导入（可先转成 epub/txt）'
            : 'mobi 里没有正文记录，无法导入',
      );
    }
    if (String.fromCharCodes(rec0.sublist(16, 20)) != 'MOBI') {
      throw const LocalBookParseException('不是 MOBI 格式文件，无法导入');
    }
    final mobiHeaderLength = _u32(rec0, 20);
    final encoding = _u32(rec0, 28);
    final fullNameOffset = _u32(rec0, 84);
    final fullNameLength = _u32(rec0, 88);
    final firstImageIndex = _u32(rec0, 108);
    final exthFlags = _u32(rec0, 128);
    // 尾部附加数据标志（每条正文记录尾巴上的索引/多字节标记，解压前须剥掉）
    final extraDataFlags =
        (mobiHeaderLength >= 0xE4 && rec0.length > 0xF4) ? _u16(rec0, 0xF2) : 0;

    var title = '';
    if (fullNameOffset > 0 &&
        fullNameLength > 0 &&
        fullNameOffset + fullNameLength <= rec0.length) {
      title = _decode(
        Uint8List.sublistView(
            rec0, fullNameOffset, fullNameOffset + fullNameLength),
        encoding,
      ).trim();
    }

    var author = '';
    int? coverOffset;
    int? thumbOffset;
    if (exthFlags & 0x40 != 0) {
      final exthStart = 16 + mobiHeaderLength;
      if (exthStart + 12 <= rec0.length &&
          String.fromCharCodes(rec0.sublist(exthStart, exthStart + 4)) ==
              'EXTH') {
        final count = _u32(rec0, exthStart + 8);
        var pos = exthStart + 12;
        for (var i = 0; i < count && pos + 8 <= rec0.length; i++) {
          final type = _u32(rec0, pos);
          final length = _u32(rec0, pos + 4);
          if (length < 8 || pos + length > rec0.length) break;
          final value =
              Uint8List.sublistView(rec0, pos + 8, pos + length);
          switch (type) {
            case 100: // 作者
              author = _decode(value, encoding).trim();
            case 201: // 封面偏移（相对 firstImageIndex）
              if (value.length >= 4) coverOffset = _u32(value, 0);
            case 202: // 缩略图偏移（无 201 时的封面兜底）
              if (value.length >= 4) thumbOffset = _u32(value, 0);
            case 503: // 更新后书名（优先于 fullName）
              final updated = _decode(value, encoding).trim();
              if (updated.isNotEmpty) title = updated;
          }
          pos += length;
        }
      }
    }

    // 正文记录 1..textRecordCount 逐条剥尾 + 解压，拼满 textLength 截断
    final textBytes = <int>[];
    for (var i = 1; i <= textRecordCount; i++) {
      var rec = record(i);
      if (rec.isEmpty) continue;
      final trailing = _trailingSize(rec, extraDataFlags);
      if (trailing > 0 && trailing < rec.length) {
        rec = Uint8List.sublistView(rec, 0, rec.length - trailing);
      }
      textBytes.addAll(compression == 2 ? _palmdocDecompress(rec) : rec);
      if (textBytes.length >= textLength) break;
    }
    if (textBytes.isEmpty) {
      throw const LocalBookParseException('mobi 正文为空，无法导入');
    }
    final html = _decode(
      Uint8List.fromList(
        textBytes.length > textLength
            ? textBytes.sublist(0, textLength)
            : textBytes,
      ),
      encoding,
    );
    final chapters = _splitChapters(html);
    if (chapters.isEmpty) {
      throw const LocalBookParseException('mobi 里没有可读的正文');
    }

    final cover = _pickCover(record, firstImageIndex, numRecords,
        coverOffset, thumbOffset);
    final coverBytes = cover?.bytes;
    final coverExt = cover?.ext ?? 'jpg';
    // 原版资源：正文 recindex 引用的图片记录抽出落 assets，
    // 章 HTML 里 recindex 改写为 assets/img_<n>.<ext>
    final assets = <String, Uint8List>{};
    final htmlChapters = <String>[];
    for (final c in chapters) {
      htmlChapters.add(c.html.replaceAllMapped(
        RegExp(r'''recindex\s*=\s*["']?(\d+)["']?''', caseSensitive: false),
        (m) {
          final idx = int.tryParse(m.group(1)!) ?? 0;
          if (firstImageIndex > 0 && idx > 0) {
            final img = record(firstImageIndex + idx - 1);
            if (img.length > 100) {
              final name = 'assets/img_$idx.${_imageExt(img)}';
              assets[name] = Uint8List.fromList(img);
              return 'src="$name"';
            }
          }
          return 'src=""';
        },
      ));
    }
    return ParsedLocalBook(
      title: title.isEmpty ? fallbackTitle : title,
      author: author,
      chapters: [
        for (final c in chapters) (title: c.title, content: c.content),
      ],
      htmlChapters: htmlChapters,
      toc: [
        for (var i = 0; i < chapters.length; i++)
          (
            title: chapters[i].title,
            chapterIndex: i,
            level: 0,
            anchor: '',
          ),
      ],
      assets: assets,
      coverBytes: coverBytes,
      coverExt: coverExt,
    );
  }

  /// 封面挑选：EXTH 201 封面 → 202 缩略图 → 图片记录区最大图。
  /// 偏移哨兵 0xFFFFFFFF、firstImageIndex 为 0/越界、记录不是
  /// 栅格图（KF8 资源等）都跳过继续找，不拿坏图当封面。
  static ({Uint8List bytes, String ext})? _pickCover(
    Uint8List Function(int) record,
    int firstImageIndex,
    int numRecords,
    int? coverOffset,
    int? thumbOffset,
  ) {
    ({Uint8List bytes, String ext})? at(int index) {
      if (index < 0 || index >= numRecords) return null;
      final img = record(index);
      if (img.length < 100 || img.length > 16 * 1024 * 1024) return null;
      final ext = _imageExtOrNull(img);
      if (ext == null) return null;
      return (bytes: Uint8List.fromList(img), ext: ext);
    }

    for (final offset in [coverOffset, thumbOffset]) {
      if (offset == null || offset > 100000) continue;
      final got = at(firstImageIndex + offset);
      if (got != null) return got;
    }
    if (firstImageIndex <= 0 || firstImageIndex >= numRecords) return null;
    ({Uint8List bytes, String ext})? best;
    for (var i = firstImageIndex; i < numRecords; i++) {
      final got = at(i);
      if (got != null &&
          (best == null || got.bytes.length > best.bytes.length)) {
        best = got;
      }
    }
    return best;
  }

  static String? _imageExtOrNull(Uint8List img) {
    if (img.length > 3 && img[0] == 0xFF && img[1] == 0xD8 && img[2] == 0xFF) {
      return 'jpg';
    }
    if (img.length > 4 &&
        img[0] == 0x89 &&
        img[1] == 0x50 &&
        img[2] == 0x4E &&
        img[3] == 0x47) {
      return 'png';
    }
    if (img.length > 12 &&
        String.fromCharCodes(img.sublist(0, 4)) == 'RIFF' &&
        String.fromCharCodes(img.sublist(8, 12)) == 'WEBP') {
      return 'webp';
    }
    if (img.length > 4 && String.fromCharCodes(img.sublist(0, 4)) == 'GIF8') {
      return 'gif';
    }
    if (img.length > 2 && img[0] == 0x42 && img[1] == 0x4D) return 'bmp';
    return null;
  }

  /// 只提取封面（旧书补封面用）：只读 PalmDB 表 + rec0 头 +
  /// EXTH，不解正文。失败返回 null 不抛。
  static ({Uint8List bytes, String ext})? extractCover(List<int> bytes) {
    try {
      final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
      if (data.length < 78) return null;
      final numRecords = _u16(data, 76);
      if (numRecords == 0 || 78 + numRecords * 8 > data.length) return null;
      final offsets = <int>[
        for (var i = 0; i < numRecords; i++) _u32(data, 78 + i * 8),
      ];
      Uint8List record(int index) {
        if (index < 0 || index >= offsets.length) return Uint8List(0);
        final start = offsets[index];
        final end =
            index + 1 < offsets.length ? offsets[index + 1] : data.length;
        if (start < 0 || start >= data.length || end <= start) {
          return Uint8List(0);
        }
        return Uint8List.sublistView(data, start, end.clamp(0, data.length));
      }

      final rec0 = record(0);
      if (rec0.length < 16 + 24) return null;
      if (String.fromCharCodes(rec0.sublist(16, 20)) != 'MOBI') return null;
      final mobiHeaderLength = _u32(rec0, 20);
      final firstImageIndex = _u32(rec0, 108);
      final exthFlags = _u32(rec0, 128);
      int? coverOffset;
      int? thumbOffset;
      if (exthFlags & 0x40 != 0) {
        final exthStart = 16 + mobiHeaderLength;
        if (exthStart + 12 <= rec0.length &&
            String.fromCharCodes(rec0.sublist(exthStart, exthStart + 4)) ==
                'EXTH') {
          final count = _u32(rec0, exthStart + 8);
          var pos = exthStart + 12;
          for (var i = 0; i < count && pos + 8 <= rec0.length; i++) {
            final type = _u32(rec0, pos);
            final length = _u32(rec0, pos + 4);
            if (length < 8 || pos + length > rec0.length) break;
            if ((type == 201 || type == 202) && length >= 12) {
              if (type == 201) {
                coverOffset = _u32(rec0, pos + 8);
              } else {
                thumbOffset = _u32(rec0, pos + 8);
              }
            }
            pos += length;
          }
        }
      }
      return _pickCover(
          record, firstImageIndex, numRecords, coverOffset, thumbOffset);
    } catch (_) {
      return null;
    }
  }

  static int _u16(Uint8List b, int offset) =>
      offset + 2 <= b.length ? (b[offset] << 8) | b[offset + 1] : 0;

  static int _u32(Uint8List b, int offset) => offset + 4 <= b.length
      ? (b[offset] << 24) |
          (b[offset + 1] << 16) |
          (b[offset + 2] << 8) |
          b[offset + 3]
      : 0;

  /// 正文记录尾部附加数据字节数（extraDataFlags 驱动，KindleUnpack 同款算法）
  static int _trailingSize(Uint8List rec, int flags) {
    if (flags == 0 || rec.isEmpty) return 0;
    int varLengthSize(int size) {
      var bitpos = 0;
      var result = 0;
      while (size > 0) {
        final v = rec[size - 1];
        result |= (v & 0x7F) << bitpos;
        bitpos += 7;
        size--;
        if (v & 0x80 != 0 || bitpos >= 28) break;
      }
      return result;
    }

    var total = 0;
    var test = flags >> 1;
    while (test != 0) {
      if (test & 1 != 0) total += varLengthSize(rec.length - total);
      test >>= 1;
    }
    if (flags & 1 != 0 && rec.length - total > 0) {
      total += (rec[rec.length - total - 1] & 0x3) + 1;
    }
    return total;
  }

  /// PalmDOC LZ77 解压
  static List<int> _palmdocDecompress(Uint8List data) {
    final out = <int>[];
    var i = 0;
    while (i < data.length) {
      final byte = data[i++];
      if (byte >= 1 && byte <= 8) {
        // 后续 byte 个字节原样拷贝
        for (var j = 0; j < byte && i < data.length; j++) {
          out.add(data[i++]);
        }
      } else if (byte <= 0x7F) {
        out.add(byte);
      } else if (byte <= 0xBF) {
        // 长度-距离对：14 位距离 + 3 位长度（+3）
        if (i >= data.length) break;
        final pair = (byte << 8) | data[i++];
        final distance = (pair >> 3) & 0x7FF;
        final length = (pair & 0x7) + 3;
        if (distance == 0 || distance > out.length) break;
        var from = out.length - distance;
        for (var j = 0; j < length; j++) {
          out.add(out[from++]);
        }
      } else {
        // 空格 + (byte ^ 0x80)
        out
          ..add(0x20)
          ..add(byte ^ 0x80);
      }
    }
    return out;
  }

  static String _decode(Uint8List bytes, int encoding) {
    if (encoding == 65001) {
      return utf8.decode(bytes, allowMalformed: true);
    }
    // 1252（及其它单字节编码按 cp1252 近似）：0x80-0x9F 查表，其余 latin1
    const cp1252High = <int>[
      0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
      0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
      0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
      0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
    ];
    final units = <int>[
      for (final b in bytes)
        (b >= 0x80 && b <= 0x9F) ? cp1252High[b - 0x80] : b,
    ];
    return String.fromCharCodes(units);
  }

  static String _imageExt(Uint8List img) {
    if (img.length >= 3 && img[0] == 0xFF && img[1] == 0xD8) return 'jpg';
    if (img.length >= 4 &&
        img[0] == 0x89 &&
        img[1] == 0x50 &&
        img[2] == 0x4E &&
        img[3] == 0x47) {
      return 'png';
    }
    if (img.length >= 3 && img[0] == 0x47 && img[1] == 0x49) return 'gif';
    return 'jpg';
  }

  static final RegExp _splitRe = RegExp(
    r'<mbp:pagebreak[^>]*>|<pagebreak[^>]*>|(?=<h[12][\s>])',
    caseSensitive: false,
  );

  /// HTML 切章：分页符 / h1 / h2 为界；小碎片（封面页、目录页残片）
  /// 并入下一章或上一章；整本无切分点时按约 3 万字分段。
  static List<({String title, String content, String html})> _splitChapters(
      String html) {
    final chunks = html.split(_splitRe);
    final chapters = <({String title, String content, String html})>[];
    var pendingPrefix = '';
    var pendingHtml = '';
    for (final chunk in chunks) {
      final text = htmlToPlainText(chunk);
      if (text.trim().isEmpty && !chunk.contains('recindex')) continue;
      if (text.length < 120 && chapters.isEmpty) {
        // 开头小碎片（书名页等）攒着并入第一章
        pendingPrefix = pendingPrefix.isEmpty ? text : '$pendingPrefix\n\n$text';
        pendingHtml = '$pendingHtml$chunk';
        continue;
      }
      if (text.length < 120 && chapters.isNotEmpty) {
        final last = chapters.removeLast();
        chapters.add((
          title: last.title,
          content: '${last.content}\n\n$text',
          html: '${last.html}$chunk',
        ));
        continue;
      }
      var name = htmlChapterTitle(chunk);
      if (name.isEmpty) {
        final firstLine = text.split('\n').first.trim();
        name = firstLine.length <= 60 ? firstLine : '';
      }
      if (name.isEmpty) name = '第 ${chapters.length + 1} 章';
      final content =
          pendingPrefix.isEmpty ? text : '$pendingPrefix\n\n$text';
      final chapterHtml = '$pendingHtml$chunk';
      pendingPrefix = '';
      pendingHtml = '';
      chapters.add((title: name, content: content, html: chapterHtml));
    }
    if (chapters.isEmpty && pendingPrefix.isNotEmpty) {
      chapters.add((title: '正文', content: pendingPrefix, html: pendingHtml));
    }
    // 单章超长（无分页符/标题的整本）：按段落边界分段，防一章几十万字卡排版
    if (chapters.length == 1 && chapters.first.content.length > 60000) {
      final whole = chapters.first.content;
      final parts = <({String title, String content, String html})>[];
      var start = 0;
      while (start < whole.length) {
        var end = (start + 30000).clamp(0, whole.length);
        if (end < whole.length) {
          final cut = whole.lastIndexOf('\n\n', end);
          if (cut > start) end = cut;
        }
        parts.add((
          title: '第 ${parts.length + 1} 部分',
          content: whole.substring(start, end).trim(),
          html: '',
        ));
        start = end;
      }
      return parts;
    }
    return chapters;
  }
}
