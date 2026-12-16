/// 正文插图占位：在线正文缓存成纯文本文件，图片以一整行占位标记
/// 保留（私有区字符打头，正常正文不会撞），阅读器两模式识别后
/// 渲染图片，听书/字数统计剥掉。样式来自 ruleContent.imageStyle：
/// FULL=满版心宽，TEXT=行内小图（约一行高），其余/空=默认
/// （居中、限宽限高）。
enum LegadoImageStyle { full, text, standard }

abstract final class LegadoContentImage {
  static const _prefix = '\uE000IMG|';
  static const _suffix = '\uE001';

  static LegadoImageStyle parseStyle(String? raw) {
    switch ((raw ?? '').trim().toUpperCase()) {
      case 'FULL':
        return LegadoImageStyle.full;
      case 'TEXT':
        return LegadoImageStyle.text;
      default:
        return LegadoImageStyle.standard;
    }
  }

  static String encode(String url, LegadoImageStyle style) =>
      '$_prefix${style.name}|${Uri.encodeComponent(url)}$_suffix';

  /// 整行是图片占位时解出 (地址, 样式)，否则 null。
  static (String, LegadoImageStyle)? decodeLine(String line) {
    final t = line.trim();
    if (!t.startsWith(_prefix) || !t.endsWith(_suffix)) return null;
    final body = t.substring(_prefix.length, t.length - _suffix.length);
    final i = body.indexOf('|');
    if (i <= 0) return null;
    final style = LegadoImageStyle.values.firstWhere(
      (s) => s.name == body.substring(0, i),
      orElse: () => LegadoImageStyle.standard,
    );
    try {
      final url = Uri.decodeComponent(body.substring(i + 1));
      if (url.isEmpty) return null;
      return (url, style);
    } catch (_) {
      return null;
    }
  }

  static bool isImageLine(String line) => decodeLine(line) != null;

  /// 纯文本形态的图片引用转占位：markdown ![](url) 与整行裸图片
  /// 地址（JSON 正文/漫画源常见），其余行原样。
  static String normalizeTextImages(
    String content,
    LegadoImageStyle style,
  ) {
    var out = content.replaceAllMapped(
      RegExp(r'!\[[^\]]*\]\((https?://[^)\s]+)\)'),
      (m) => '\n${encode(m.group(1)!, style)}\n',
    );
    out = out
        .split('\n')
        .map((line) {
          final t = line.trim();
          if (RegExp(
            r'^https?://\S+\.(?:jpe?g|png|gif|webp|bmp)(?:\?\S*)?$',
            caseSensitive: false,
          ).hasMatch(t)) {
            return encode(t, style);
          }
          return line;
        })
        .join('\n');
    return out.replaceAll(RegExp(r'\n{3,}'), '\n\n');
  }

  /// 剥掉占位（听书朗读、校验字数用）。
  static String strip(String content) => content
      .split('\n')
      .where((line) => !isImageLine(line))
      .join('\n');
}
