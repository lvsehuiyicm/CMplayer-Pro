import 'dart:typed_data' show Uint8List;

/// 本地书解析结果（epub/mobi/azw3 共用）：与 txt 导入同一落盘管线
/// （NovelDownloadService.importLocalBook 按章切文件），此处只负责
/// 把各格式拆成「书名/作者/封面 + 章节表」。
/// 原版目录条目：层级 + 目标章序 + 章内锚点（可空）
typedef BookTocEntry = ({
  String title,
  int chapterIndex,
  int level,
  String anchor,
});

class ParsedLocalBook {
  final String title;
  final String author;
  final List<({String title, String content})> chapters;

  /// 原版排版章节 HTML（与 chapters 等长对齐；空 = 无原版，
  /// 阅读回落纯文本）。epub 为包内 XHTML（资源引用已改写为
  /// original/ 下相对路径），mobi 为切章 HTML 片段。
  final List<String> htmlChapters;

  /// 原版目录（层级可点跳章）；空 = 阅读器按章名生成平目录
  final List<BookTocEntry> toc;

  /// 原版资源（图片/CSS/字体）：original/ 下相对路径 → 字节
  final Map<String, Uint8List> assets;

  /// 封面图字节（无封面为 null）；落盘后 vodPic 走 file:// 管线
  final Uint8List? coverBytes;

  /// 封面扩展名（不带点，如 jpg/png）
  final String coverExt;

  const ParsedLocalBook({
    required this.title,
    this.author = '',
    required this.chapters,
    this.htmlChapters = const [],
    this.toc = const [],
    this.assets = const {},
    this.coverBytes,
    this.coverExt = 'jpg',
  });
}

/// 本地书解析失败（文案直接给用户看，中文）
class LocalBookParseException implements Exception {
  final String message;
  const LocalBookParseException(this.message);

  @override
  String toString() => message;
}

const Map<String, String> _namedEntities = {
  'amp': '&',
  'lt': '<',
  'gt': '>',
  'quot': '"',
  'apos': "'",
  'nbsp': ' ',
  'ensp': ' ',
  'emsp': '　',
  'thinsp': ' ',
  'hellip': '…',
  'mdash': '—',
  'ndash': '–',
  'ldquo': '“',
  'rdquo': '”',
  'lsquo': '‘',
  'rsquo': '’',
  'middot': '·',
  'bull': '•',
  'copy': '©',
  'reg': '®',
  'trade': '™',
  'deg': '°',
  'plusmn': '±',
  'times': '×',
  'divide': '÷',
  'laquo': '«',
  'raquo': '»',
  'sect': '§',
  'para': '¶',
  'dagger': '†',
  'permil': '‰',
  'prime': '′',
  'Prime': '″',
  'larr': '←',
  'rarr': '→',
  'uarr': '↑',
  'darr': '↓',
  'harr': '↔',
  'minus': '−',
  'infin': '∞',
  'ne': '≠',
  'le': '≤',
  'ge': '≥',
  'alpha': 'α',
  'beta': 'β',
  'gamma': 'γ',
  'delta': 'δ',
  'epsilon': 'ε',
  'lambda': 'λ',
  'mu': 'μ',
  'pi': 'π',
  'sigma': 'σ',
  'omega': 'ω',
  'Alpha': 'Α',
  'Beta': 'Β',
  'Gamma': 'Γ',
  'Delta': 'Δ',
  'Lambda': 'Λ',
  'Pi': 'Π',
  'Sigma': 'Σ',
  'Omega': 'Ω',
};

final RegExp _entityRe = RegExp(r'&(#x[0-9a-fA-F]+|#\d+|[a-zA-Z][a-zA-Z0-9]+);');

/// HTML 实体解码（命名实体常用集 + 数字/十六进制引用）
String decodeHtmlEntities(String text) {
  if (!text.contains('&')) return text;
  return text.replaceAllMapped(_entityRe, (m) {
    final body = m.group(1)!;
    if (body.startsWith('#x') || body.startsWith('#X')) {
      final code = int.tryParse(body.substring(2), radix: 16);
      return code == null ? m.group(0)! : String.fromCharCode(code);
    }
    if (body.startsWith('#')) {
      final code = int.tryParse(body.substring(1));
      return code == null ? m.group(0)! : String.fromCharCode(code);
    }
    return _namedEntities[body] ?? m.group(0)!;
  });
}

final RegExp _scriptStyleRe = RegExp(
  r'<(script|style|head)\b[^>]*>.*?</\1\s*>',
  caseSensitive: false,
  dotAll: true,
);
final RegExp _commentRe = RegExp(r'<!--.*?-->', dotAll: true);
final RegExp _breakRe = RegExp(r'<br\s*/?>', caseSensitive: false);
final RegExp _blockEndRe = RegExp(
  r'</(p|div|h[1-6]|li|tr|blockquote|section|article|header|footer|figure|figcaption|table|ul|ol|pre)\s*>',
  caseSensitive: false,
);
final RegExp _tagRe = RegExp(r'<[^>]+>');
final RegExp _titleTagRe = RegExp(
  r'<title[^>]*>(.*?)</title\s*>',
  caseSensitive: false,
  dotAll: true,
);
final RegExp _headingRe = RegExp(
  r'<h[1-3][^>]*>(.*?)</h[1-3]\s*>',
  caseSensitive: false,
  dotAll: true,
);
final RegExp _wsRunRe = RegExp(r'[ \t\u00a0]+');
final RegExp _blankLinesRe = RegExp(r'\n{3,}');

/// 去标签取纯文本（单行化空白）
String stripHtmlTags(String html) {
  final noTags = html.replaceAll(_tagRe, ' ');
  return decodeHtmlEntities(noTags).replaceAll(_wsRunRe, ' ').trim();
}

/// XHTML/HTML 正文转纯文本：块级标签断段、br 断行、实体解码、
/// 段落以空行分隔（阅读器按段排版，与 txt 章节正文同格式）。
String htmlToPlainText(String html) {
  var text = html
      .replaceAll(_commentRe, '')
      .replaceAll(_scriptStyleRe, '')
      .replaceAll(_breakRe, '\n')
      .replaceAll(_blockEndRe, '\n\n')
      .replaceAll(_tagRe, '');
  text = decodeHtmlEntities(text);
  final lines = <String>[];
  for (final raw in text.split('\n')) {
    final line = raw.replaceAll(_wsRunRe, ' ').trim();
    if (line.isEmpty) {
      if (lines.isNotEmpty && lines.last.isNotEmpty) lines.add('');
    } else {
      lines.add(line);
    }
  }
  while (lines.isNotEmpty && lines.last.isEmpty) {
    lines.removeLast();
  }
  return lines.join('\n').replaceAll(_blankLinesRe, '\n\n');
}

/// 从 XHTML/HTML 里取章节标题：title 标签优先，其次首个 h1-h3
String htmlChapterTitle(String html) {
  final title = _titleTagRe.firstMatch(html);
  if (title != null) {
    final t = stripHtmlTags(title.group(1)!);
    if (t.isNotEmpty) return t;
  }
  final heading = _headingRe.firstMatch(html);
  if (heading != null) {
    final t = stripHtmlTags(heading.group(1)!);
    if (t.isNotEmpty && t.length <= 80) return t;
  }
  return '';
}

/// XML 属性值读取（epub container/OPF/nav 的轻量解析，不引完整 XML 树）：
/// 在一段标签文本里取 attr="..." 或 attr='...'
String? xmlAttr(String tagText, String attr) {
  final re = RegExp(
    '${RegExp.escape(attr)}\\s*=\\s*(?:"([^"]*)"|\'([^\']*)\')',
    caseSensitive: false,
  );
  final m = re.firstMatch(tagText);
  if (m == null) return null;
  return decodeHtmlEntities(m.group(1) ?? m.group(2) ?? '');
}

/// 取 XML 元素文本（如 dc:title），支持命名空间前缀任意
String xmlElementText(String xml, String localName) {
  final re = RegExp(
    '<(?:[a-zA-Z0-9_-]+:)?${RegExp.escape(localName)}(?:\\s[^>]*)?>(.*?)</(?:[a-zA-Z0-9_-]+:)?${RegExp.escape(localName)}\\s*>',
    dotAll: true,
  );
  final m = re.firstMatch(xml);
  if (m == null) return '';
  return stripHtmlTags(m.group(1)!);
}
