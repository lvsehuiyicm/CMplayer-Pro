import 'package:ds_player/services/book/legado_content_image.dart';
import 'package:ds_player/utils/json_utils.dart';

/// 非小说正文的媒体地址提取（纯函数，单测覆盖）：
/// 音频/视频正文常是直链字符串、JSON 字段或带播放器标签的
/// 片段，文件正文是下载地址，漫画正文是图片占位行、图片
/// 标签或裸图片地址列表。提取只认正文里已有的地址，
/// 不猜域名、不拼路径（相对地址原样返回，调用方按章地址补全）。

const _audioExts = {
  'mp3', 'm4a', 'aac', 'flac', 'wav', 'ogg', 'opus', 'wma',
  'ape', 'mka', 'aiff', 'aif', 'amr', 'm3u8',
};

const _videoExts = {
  'm3u8', 'mp4', 'mkv', 'webm', 'mov', 'avi', 'flv', 'ts',
  'm4v', 'wmv', 'mpg', 'mpeg', '3gp',
};

const _fileExts = {
  'txt', 'epub', 'mobi', 'azw3', 'azw', 'pdf', 'zip', 'rar',
  '7z', 'tar', 'gz', 'doc', 'docx', 'xls', 'xlsx', 'ppt',
  'pptx', 'cbz', 'cbr', 'mp3', 'm4a', 'flac', 'mp4', 'mkv',
};

const _imageExts = {'jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'avif'};

/// JSON 里优先认的地址字段（音频/视频/文件共用，按常见度排）。
const _urlKeys = [
  'url', 'playUrl', 'play_url', 'src', 'path', 'href', 'file',
  'downloadUrl', 'download_url', 'download', 'link', 'audio',
  'video', 'media', 'stream', 'm3u8', 'mp4', 'mp3',
];

Set<String> _extsForType(int type) => switch (type) {
      1 => _audioExts,
      4 => _videoExts,
      3 => _fileExts,
      _ => {..._audioExts, ..._videoExts, ..._fileExts},
    };

/// 地址的扩展名（剥查询串与片段，小写）；无扩展名返回空串。
String _extOf(String url) {
  var path = url.trim();
  final q = path.indexOf('?');
  if (q >= 0) path = path.substring(0, q);
  final h = path.indexOf('#');
  if (h >= 0) path = path.substring(0, h);
  final slash = path.lastIndexOf('/');
  if (slash >= 0) path = path.substring(slash + 1);
  final dot = path.lastIndexOf('.');
  if (dot <= 0 || dot == path.length - 1) return '';
  return path.substring(dot + 1).toLowerCase();
}

/// 清洗候选地址：还原转义斜杠与实体、剥尾部标点与选项后缀。
String _clean(String raw) {
  var s = raw
      .trim()
      .replaceAll(r'\/', '/')
      .replaceAll('&amp;', '&')
      .replaceAll('"', '')
      .replaceAll("'", '');
  // legado 地址尾部选项（逗号加大括号 JSON）不是地址本体
  final opt = s.indexOf(',{');
  if (opt > 0) s = s.substring(0, opt);
  while (s.isNotEmpty && '，。；、）)】]>'.contains(s[s.length - 1])) {
    s = s.substring(0, s.length - 1);
  }
  return s.trim();
}

bool _isHttp(String s) =>
    s.startsWith('http://') || s.startsWith('https://');

/// 整行裸地址判定：无空白、是 http 地址，或相对路径带媒体扩展名。
bool _isBareAddress(String s, Set<String> exts) {
  if (s.isEmpty || RegExp(r'\s').hasMatch(s)) return false;
  if (_isHttp(s)) return true;
  if (s.startsWith('//')) return true;
  // 相对路径只认纯路径字符，防「下载：https://…」整行误认
  return exts.contains(_extOf(s)) &&
      s.contains('/') &&
      RegExp(r'^[\w\-./%~?=&+]+$').hasMatch(s);
}

const _pageExts = {
  'html', 'htm', 'php', 'asp', 'aspx', 'jsp', 'jspx', 'shtml',
  'xhtml', 'xml', 'json', 'css', 'js',
};

/// 媒体地址合理性（防假阳性，审计项）：图片/网页后缀永不
/// 算媒体；带对应媒体后缀算；无后缀只认路径/查询带媒体
/// 语义段（play/stream/download/file/audio/video/live/get
/// 等）的地址，普通章节页/详情页地址不冒充直链。
/// [allowExtensionless] 给播放器标签/明确媒体字段用，
/// 这类声明本身就是媒体语义，只挡图片/网页后缀。
bool _isPlausibleMedia(
  String s,
  Set<String> exts, {
  bool allowExtensionless = false,
}) {
  final ext = _extOf(s);
  if (_imageExts.contains(ext) || _pageExts.contains(ext)) return false;
  if (exts.contains(ext)) return true;
  if (ext.isNotEmpty) return false;
  if (allowExtensionless) return true;
  final lower = s.toLowerCase();
  return RegExp(
    r'/(?:play|stream|download|file|files|audio|video|media|live|get|'
    r'listen|watch|dl|down)(?:[/?&#._-]|$)',
  ).hasMatch(lower) ||
      lower.contains('m3u8') ||
      lower.contains('download=') ||
      lower.contains('file=');
}

/// 从正文提取音频（type=1）/文件（type=3）/视频（type=4）地址。
/// 顺序：JSON 字段 → 整行裸地址 → 标签属性 → 文本中首个
/// 带对应媒体扩展名的地址。都找不到返回 null。
String? extractMediaUrl(String content, {required int type}) {
  final text = content.trim();
  if (text.isEmpty) return null;
  final exts = _extsForType(type);
  // 图片占位行不是媒体地址，先剥掉防误认漫画图
  final body = LegadoContentImage.strip(text).trim();
  if (body.isEmpty) return null;

  // 1) JSON 正文：字段优先，其次任意字符串值里的媒体地址
  final parsed = JsonUtils.parse(body);
  if (parsed is Map || parsed is List) {
    // JSON 错误响应（{code:403,msg:请登录,url:错误页}）
    // 里的地址不算媒体直链（审计：校验被 JSON 骗过）
    if (parsed is Map && _jsonLooksLikeError(parsed)) return null;
    final fromJson = _mediaFromJson(parsed, exts);
    if (fromJson != null) return fromJson;
  }

  // 2) 整行裸地址（音频脚本常直接返回一条直链，无扩展名也认）；
  // 双与号分隔的列表取第一个裸地址段
  for (final segment in body.split('&&')) {
    for (final line in segment.split('\n')) {
      final t = _clean(line);
      if (_isBareAddress(t, exts) && _isPlausibleMedia(t, exts)) {
        return t.startsWith('//') ? 'https:$t' : t;
      }
    }
  }

  // 3) 标签属性：只认播放器标签（audio/video/source/embed）
  // 的 src 与带 download 的 a href；普通链接/图片标签的
  // 地址不冒充媒体（以前任意 href 首个就认，假阳性）
  final tagRe = RegExp(
    r'''<(audio|video|source|embed|a)\b[^>]*>''',
    caseSensitive: false,
  );
  final attrRe = RegExp(
    r'''(?:src|href|data-src|data-url)\s*=\s*["']([^"']+)["']''',
    caseSensitive: false,
  );
  String? firstAttr;
  for (final tag in tagRe.allMatches(body)) {
    final tagText = tag.group(0)!;
    final tagName = tag.group(1)!.toLowerCase();
    final m = attrRe.firstMatch(tagText);
    if (m == null) continue;
    final v = _clean(m.group(1)!);
    if (v.isEmpty || v.startsWith('data:') || v.startsWith('javascript:')) {
      continue;
    }
    if (tagName == 'a' &&
        !tagText.toLowerCase().contains('download') &&
        !_isPlausibleMedia(v, exts)) {
      continue;
    }
    if (exts.contains(_extOf(v))) return _absolutize(v);
    if (_isPlausibleMedia(v, exts, allowExtensionless: tagName != 'a')) {
      firstAttr ??= _isHttp(v) || v.startsWith('//') ? v : null;
    }
  }
  if (firstAttr != null) return _absolutize(firstAttr);

  // 4) 文本中首个带媒体扩展名的地址（裸文本/脚本片段里埋的直链）
  final urlRe = RegExp(r'''https?://[^\s"'<>\]\)]+''');
  for (final m in urlRe.allMatches(body)) {
    final v = _clean(m.group(0)!);
    if (exts.contains(_extOf(v))) return v;
  }
  return null;
}

String _absolutize(String v) => v.startsWith('//') ? 'https:$v' : v;

bool _jsonLooksLikeError(Map<dynamic, dynamic> m) {
  if (m['success'] == false) return true;
  final code = m['code'] ?? m['status'];
  if (code is num && code >= 400) return true;
  final err = m['error'];
  if (err is String && err.trim().isNotEmpty) return true;
  final msg = '${m['msg'] ?? ''} ${m['message'] ?? ''}'.toLowerCase();
  const markers = [
    '请登录', '未登录', '无权', '没有权限', '失败', '错误',
    '不存在', 'unauthorized', 'forbidden', 'not found',
    'login required', 'access denied',
  ];
  // 有明确媒体字段时 msg 可能是正常提示，不误杀
  final hasMediaField = _urlKeys.any(
    (k) => m[k] is String && (m[k] as String).trim().isNotEmpty,
  );
  return !hasMediaField && markers.any(msg.contains);
}

/// 图标/logo/占位图判定：漫画校验数图时这类不算页图
/// （错误页凑几个图标就判可用，审计中等项）
bool _looksLikeIcon(String url) {
  final lower = url.toLowerCase();
  final ext = _extOf(lower);
  if (ext == 'ico' || ext == 'svg') return true;
  const markers = [
    'favicon', '/icon', 'icon_', '_icon', 'logo', 'avatar',
    'loading', 'placeholder', 'blank.', 'spacer', 'qrcode',
    'qr_code', 'default_avatar', 'noimage', 'no_image',
    'error.png', 'error.jpg', '404.png', '404.jpg',
  ];
  return markers.any(lower.contains);
}

/// JSON 递归找媒体地址：先按优先字段名整棵找，
/// 再找任意带媒体扩展名的字符串值。
String? _mediaFromJson(Object? node, Set<String> exts) {
  String? byKey(Object? n) {
    if (n is Map) {
      for (final key in _urlKeys) {
        final v = n[key];
        if (v is String) {
          final t = _clean(v);
          // 明确媒体字段（playUrl/download/audio 等）无后缀
          // 也认；url/path/href 通用字段必须像媒体地址，
          // 详情页/封面图字段不冒充直链
          const explicit = {
            'playUrl', 'play_url', 'downloadUrl', 'download_url',
            'download', 'audio', 'video', 'media', 'stream',
            'm3u8', 'mp4', 'mp3',
          };
          if (_isBareAddress(t, exts) &&
              _isPlausibleMedia(
                t,
                exts,
                allowExtensionless: explicit.contains(key),
              )) {
            return _absolutize(t);
          }
        }
      }
      for (final v in n.values) {
        final hit = byKey(v);
        if (hit != null) return hit;
      }
    } else if (n is List) {
      for (final v in n) {
        final hit = byKey(v);
        if (hit != null) return hit;
      }
    }
    return null;
  }

  final keyed = byKey(node);
  if (keyed != null) return keyed;

  String? byExt(Object? n) {
    if (n is String) {
      final t = _clean(n);
      if (_isBareAddress(t, exts) && exts.contains(_extOf(t))) {
        return _absolutize(t);
      }
      // 字符串值里埋着地址（如简介里带下载链接）
      final m = RegExp(r'''https?://[^\s"'<>\]\)]+''').firstMatch(t);
      if (m != null) {
        final v = _clean(m.group(0)!);
        if (exts.contains(_extOf(v))) return v;
      }
      return null;
    }
    if (n is Map) {
      for (final v in n.values) {
        final hit = byExt(v);
        if (hit != null) return hit;
      }
    } else if (n is List) {
      for (final v in n) {
        final hit = byExt(v);
        if (hit != null) return hit;
      }
    }
    return null;
  }

  return byExt(node);
}

/// 从漫画正文提取图片地址列表（保序去重）：
/// 图片占位行、图片标签、markdown 图片、双与号分隔列表、
/// 整行裸地址（无扩展名也认，漫画图床常无后缀）、
/// JSON 数组/字段里的图片地址。
List<String> extractImageUrls(String content) {
  final text = content.trim();
  if (text.isEmpty) return const [];
  final out = <String>[];
  final seen = <String>{};
  void add(String raw) {
    final v = _absolutize(_clean(raw));
    if (v.isEmpty || v.startsWith('data:')) return;
    if (_looksLikeIcon(v)) return;
    if (seen.add(v)) out.add(v);
  }

  // JSON 形态（图片数组或带 pics/images 字段的对象）整段先认
  final parsed = JsonUtils.parse(text);
  if (parsed is Map || parsed is List) {
    _imagesFromJson(parsed, add);
    if (out.isNotEmpty) return out;
  }

  // markdown 图片
  for (final m
      in RegExp(r'!\[[^\]]*\]\((https?://[^)\s]+)\)').allMatches(text)) {
    add(m.group(1)!);
  }
  // 图片标签（懒加载属性优先，与正文转占位同口径）
  final imgRe = RegExp(
    r'''<img\b[^>]*>''',
    caseSensitive: false,
  );
  final attrRe = RegExp(
    r'''(?:data-src|data-original|src)\s*=\s*["']([^"']+)["']''',
    caseSensitive: false,
  );
  for (final tag in imgRe.allMatches(text)) {
    // 属性按 data-src、data-original、src 顺序逐个找，
    // 不能取标签里第一个出现的（src 常是占位图）
    final tagText = tag.group(0)!;
    for (final name in const ['data-src', 'data-original', 'src']) {
      final m = RegExp(
        '$name\\s*=\\s*["\']([^"\']+)["\']',
        caseSensitive: false,
      ).firstMatch(tagText);
      if (m != null && m.group(1)!.trim().isNotEmpty) {
        add(m.group(1)!);
        break;
      }
    }
    if (out.isEmpty) {
      final m = attrRe.firstMatch(tagText);
      if (m != null) add(m.group(1)!);
    }
  }
  // 占位行 + 双与号分隔 + 整行裸地址，逐段逐行认
  for (final segment in text.split('&&')) {
    for (final line in segment.split('\n')) {
      final decoded = LegadoContentImage.decodeLine(line);
      if (decoded != null) {
        add(decoded.$1);
        continue;
      }
      final t = _clean(line);
      if (_isBareAddress(t, _imageExts)) add(t);
    }
  }
  return out;
}

/// 返回本次实际加入的图片数（供字段优先判定）。
int _imagesFromJson(Object? node, void Function(String) add) {
  if (node is String) {
    final t = _clean(node);
    if (!_isBareAddress(t, _imageExts)) return 0;
    add(t);
    return 1;
  }
  if (node is List) {
    var n = 0;
    for (final v in node) {
      n += _imagesFromJson(v, add);
    }
    return n;
  }
  if (node is Map) {
    // 图片列表字段优先；没有就整棵找裸地址字符串
    var n = 0;
    for (final key in const ['pics', 'images', 'imgs', 'pages', 'list']) {
      final v = node[key];
      if (v != null) n += _imagesFromJson(v, add);
    }
    if (n > 0) return n;
    for (final v in node.values) {
      n += _imagesFromJson(v, add);
    }
    return n;
  }
  return 0;
}

/// downloadUrls 文本切分（纯函数，单测覆盖）：多地址以换行、
/// 双与号或逗号分隔，但地址尾部的选项段 `url,{...}` 里的
/// 逗号不是分隔符——旧实现按逗号硬切把带 headers 选项的
/// 地址切碎、选项头全丢（审计小修）。逗号仅当其后紧跟的
/// 一段像新地址（http/https/magnet/ed2k 或相对路径）且不
/// 在选项大括号内时才算分隔；地址查询串里的逗号
/// （`?ids=1,2`）后段不像新地址，原样保留。
List<String> splitDownloadUrls(String text) {
  final out = <String>[];
  for (final chunk in text.split(RegExp(r'\n|&&'))) {
    var rest = chunk.trim();
    while (rest.isNotEmpty) {
      final cut = _downloadCommaCut(rest);
      if (cut < 0) {
        out.add(rest);
        break;
      }
      final head = rest.substring(0, cut).trim();
      if (head.isNotEmpty) out.add(head);
      rest = rest.substring(cut + 1).trim();
    }
  }
  return out;
}

/// [s] 里第一个可作分隔符的逗号下标，无则 -1：跳过选项
/// 大括号/引号内的逗号，后段须像新地址才切。
int _downloadCommaCut(String s) {
  var depth = 0;
  var inQuote = false;
  for (var i = 0; i < s.length; i++) {
    final c = s[i];
    if (inQuote) {
      if (c == r'\') i++;
      if (c == '"') inQuote = false;
      continue;
    }
    if (c == '"') {
      inQuote = true;
    } else if (c == '{') {
      depth++;
    } else if (c == '}') {
      if (depth > 0) depth--;
    } else if (c == ',' && depth == 0) {
      final tail = s.substring(i + 1).trimLeft();
      if (tail.startsWith('http://') ||
          tail.startsWith('https://') ||
          tail.startsWith('magnet:') ||
          tail.startsWith('ed2k://') ||
          tail.startsWith('//') ||
          tail.startsWith('/') ||
          tail.startsWith('./') ||
          tail.startsWith('../')) {
        return i;
      }
    }
  }
  return -1;
}

/// 大括号是否配平（选项段被切碎时后段拼回的判据，
/// 引号内的大括号不算）。
bool _bracesBalanced(String s) {
  var depth = 0;
  var inQuote = false;
  for (var i = 0; i < s.length; i++) {
    final c = s[i];
    if (inQuote) {
      if (c == r'\') i++;
      if (c == '"') inQuote = false;
      continue;
    }
    if (c == '"') {
      inQuote = true;
    } else if (c == '{') {
      depth++;
    } else if (c == '}') {
      depth--;
      if (depth < 0) return false;
    }
  }
  return depth == 0 && !inQuote;
}

/// downloadUrls 列表归一（纯函数，单测覆盖）：每项再按
/// [splitDownloadUrls] 切一遍；已被旧版按逗号切碎的选项
/// 碎片（以 `{`/`"` 开头、或上一项大括号未配平）拼回
/// 上一项；JSON 数组串展开；去空去重保序。书源详情赋值、
/// 书架存量条目、校验探活共用这一口径，带选项地址不再
/// 以碎片形态进下载/探活。
List<String> normalizeDownloadUrls(Iterable<String> raw) {
  final out = <String>[];
  void push(String piece) {
    final t = piece.trim();
    if (t.isEmpty) return;
    // 旧版切碎的选项碎片还被 resolveUrl 编码成假地址
    // （路径里 %7B…headers / %22%7D），拼不回原文，
    // 丢弃免得详情页多出点不开的假下载行；真地址本体
    // 在它前一项，选项头丢失只能等详情拉取侧修切分。
    final pathPart = t.split('?').first.toLowerCase();
    if (out.isNotEmpty &&
        ((pathPart.contains('%7b') && pathPart.contains('headers')) ||
            (pathPart.contains('%22') && pathPart.contains('%7d')))) {
      return;
    }
    final isFragment = t.startsWith('{') ||
        t.startsWith('"') ||
        (out.isNotEmpty && !_bracesBalanced(out.last));
    if (isFragment && out.isNotEmpty) {
      out[out.length - 1] = '${out.last},$t';
      return;
    }
    if (!out.contains(t)) out.add(t);
  }

  for (final entry in raw) {
    final t = entry.trim();
    if (t.isEmpty) continue;
    if (t.startsWith('[')) {
      final parsed = JsonUtils.parse(t);
      if (parsed is List) {
        for (final e in parsed) {
          for (final piece in splitDownloadUrls(e.toString())) {
            push(piece);
          }
        }
        continue;
      }
    }
    for (final piece in splitDownloadUrls(t)) {
      push(piece);
    }
  }
  // 拼回后可能与已有项重复，再去一次重
  final seen = <String>{};
  return [for (final u in out) if (seen.add(u)) u];
}
