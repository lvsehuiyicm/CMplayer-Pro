import 'package:ds_player/services/book/legado_content_image.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;

part 'legado_rule_xpath.dart';

/// 规则执行上下文：基准地址、@put/@get 与 java.put/get 共享变量、
/// JS 求值回调（由 legado_js 注入，引擎本身不依赖 QuickJS）。
class RuleContext {
  RuleContext({
    required this.baseUrl,
    Map<String, String>? vars,
    this.jsVars = const {},
    this.jsEval,
  }) : vars = vars ?? <String, String>{};

  String baseUrl;
  Map<String, String> vars;

  /// 注入 JS 的变量（key/page/book/chapter/source 等）
  final Map<String, Object?> jsVars;

  /// JS 求值：入参脚本与当前 result，返回求值结果（字符串化前原值）。
  /// 可变字段：上层建好上下文后补挂（求值器需要当前页原文）。
  Future<Object?> Function(String js, Object? result, RuleContext ctx)?
      jsEval;

  RuleContext copyWith({String? baseUrl}) => RuleContext(
        baseUrl: baseUrl ?? this.baseUrl,
        vars: vars,
        jsVars: jsVars,
        jsEval: jsEval,
      );
}

/// 「阅读」规则引擎（自研子集，覆盖样本包绝大多数规则形态）：
/// 默认选择器（tag/class/id/text 段 + 索引）、@css:、@XPath: 子集、
/// @Json:/JSONPath 子集、@js:/`<js>` 段、##正则替换##、@put/@get、
/// && 合并 / || 或 / %% 交错、{{ }} 模板。
/// 不支持的形态返回空结果，由上层按源报错，不崩。
abstract final class LegadoRule {
  // ===== 对外入口 =====

  /// 取元素列表（bookList/chapterList 用）。元素可为 dom.Element、
  /// Map、List、String。
  static Future<List<Object?>> getElements(
    Object? content,
    String rule,
    RuleContext ctx,
  ) async {
    final r = rule.trim();
    if (r.isEmpty) return const [];
    final v = await _eval(content, r, ctx, wantList: true);
    if (v is List) return v;
    if (v == null || (v is String && v.isEmpty)) return const [];
    return [v];
  }

  /// 取字符串（字段用）。[isUrl] 时相对地址按 baseUrl 补全。
  static Future<String> getString(
    Object? content,
    String rule,
    RuleContext ctx, {
    bool isUrl = false,
  }) async {
    final r = rule.trim();
    if (r.isEmpty) return '';
    final v = await _eval(content, r, ctx, wantList: false);
    var s = _stringify(v);
    if (isUrl && s.isNotEmpty) s = resolveUrl(ctx.baseUrl, s);
    return s.trim();
  }

  static Future<List<String>> getStringList(
    Object? content,
    String rule,
    RuleContext ctx, {
    bool isUrl = false,
  }) async {
    final list = await getElements(content, rule, ctx);
    return [
      for (final e in list)
        if (_stringify(e).trim().isNotEmpty)
          isUrl
              ? resolveUrl(ctx.baseUrl, _stringify(e).trim())
              : _stringify(e).trim(),
    ];
  }

  /// 相对地址补全（协议相对、根相对、目录相对都认）。
  /// legado 地址尾部选项 `url,{headers:{...}}` 不是地址本体：
  /// 先剥选项只补全裸地址再原样拼回，否则 Uri.resolve 会把
  /// 选项的大括号/引号百分号编码成假地址（封面/章节/下载
  /// 地址全坏，审计严重项）。选项只认能解析成对象的后缀，
  /// 查询串里偶然的 `,{` 不误剥。magnet/ed2k 等非 http
  /// scheme 原样返回，不拿 base 去 resolve。
  static String resolveUrl(String base, String url) {
    final u = url.trim();
    if (u.isEmpty) return u;
    if (u.startsWith('data:') || u.startsWith('javascript:')) return u;
    final scheme = RegExp(r'^([a-zA-Z][a-zA-Z0-9+.-]*):').firstMatch(u);
    if (scheme != null &&
        scheme.group(1)!.toLowerCase() != 'http' &&
        scheme.group(1)!.toLowerCase() != 'https') {
      return u;
    }
    var bare = u;
    var suffix = '';
    var idx = u.lastIndexOf(',{');
    while (idx > 0) {
      final parsed = JsonUtils.parse(u.substring(idx + 1));
      if (parsed is Map) {
        bare = u.substring(0, idx);
        suffix = u.substring(idx);
        break;
      }
      idx = idx == 0 ? -1 : u.lastIndexOf(',{', idx - 1);
    }
    // base 本身也可能带选项（章地址当 base），剥掉再 resolve
    var cleanBase = base.trim();
    final baseIdx = cleanBase.lastIndexOf(',{');
    if (baseIdx > 0 &&
        JsonUtils.parse(cleanBase.substring(baseIdx + 1)) is Map) {
      cleanBase = cleanBase.substring(0, baseIdx);
    }
    try {
      return '${Uri.parse(cleanBase).resolve(bare)}$suffix';
    } catch (_) {
      return u;
    }
  }

  /// HTML 正文转纯文本：块级标签换行、去标签、实体还原。
  /// [keepImages] 时 <img> 保留成整行图片占位（imageStyle 样式，
  /// 地址按 [baseUrl] 补全，懒加载 data-src 优先），阅读器渲染；
  /// 不传则照旧丢弃（简介等纯文本场景）。
  static String htmlToText(
    String html, {
    bool keepImages = false,
    LegadoImageStyle imageStyle = LegadoImageStyle.standard,
    String baseUrl = '',
  }) {
    if (!html.contains('<')) return html.trim();
    final frag = html_parser.parseFragment(html);
    final buf = StringBuffer();
    void walk(dom.Node n) {
      if (n is dom.Text) {
        buf.write(n.text);
        return;
      }
      if (n is dom.Element) {
        final tag = n.localName ?? '';
        if (tag == 'br') {
          buf.write('\n');
          return;
        }
        if (tag == 'script' || tag == 'style') return;
        if (tag == 'img' && keepImages) {
          final src = (n.attributes['data-src'] ??
                  n.attributes['data-original'] ??
                  n.attributes['src'] ??
                  '')
              .trim();
          if (src.isNotEmpty && !src.startsWith('data:image/gif')) {
            final url = baseUrl.isEmpty ? src : resolveUrl(baseUrl, src);
            buf.write('\n${LegadoContentImage.encode(url, imageStyle)}\n');
          }
          return;
        }
        for (final c in n.nodes) {
          walk(c);
        }
        if (_blockTags.contains(tag)) buf.write('\n');
      }
    }

    for (final n in frag.nodes) {
      walk(n);
    }
    return buf
        .toString()
        .replaceAll(RegExp(r'[ \t\u00a0]+'), ' ')
        .replaceAll(RegExp(r'\n\s*\n+'), '\n')
        .trim();
  }

  static const _blockTags = {
    'p', 'div', 'li', 'tr', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6',
    'blockquote', 'section', 'article',
  };

  // ===== 组合与分段 =====

  static Future<Object?> _eval(
    Object? content,
    String rule,
    RuleContext ctx, {
    required bool wantList,
  }) async {
    // @put:{...} 先摘出执行（值是规则），剩余继续
    var r = rule;
    final putMatch = RegExp(r'@put:\{([^}]*)\}').firstMatch(r);
    if (putMatch != null) {
      await _applyPut(content, putMatch.group(1)!, ctx);
      r = (r.substring(0, putMatch.start) + r.substring(putMatch.end)).trim();
      if (r.isEmpty) return wantList ? const [] : '';
    }
    // 组合符（顶层，不在括号/引号内）
    for (final op in ['%%', '&&', '||']) {
      final parts = _splitTop(r, op);
      if (parts.length > 1) {
        return _combine(content, parts, op, ctx, wantList: wantList);
      }
    }
    return _evalChain(content, r, ctx, wantList: wantList);
  }

  static Future<Object?> _combine(
    Object? content,
    List<String> parts,
    String op,
    RuleContext ctx, {
    required bool wantList,
  }) async {
    final results = <Object?>[];
    for (final p in parts) {
      final v = await _eval(content, p.trim(), ctx, wantList: wantList);
      if (op == '||') {
        final s = _stringify(v);
        final nonEmpty =
            v is List ? v.isNotEmpty : s.trim().isNotEmpty;
        if (nonEmpty) return v;
      } else {
        results.add(v);
      }
    }
    if (op == '||') return wantList ? const [] : '';
    if (wantList) {
      final lists = [
        for (final v in results) v is List ? v : [v],
      ];
      if (op == '%%') {
        final out = <Object?>[];
        var i = 0;
        var added = true;
        while (added) {
          added = false;
          for (final l in lists) {
            if (i < l.length) {
              out.add(l[i]);
              added = true;
            }
          }
          i++;
        }
        return out;
      }
      return [for (final l in lists) ...l];
    }
    return results
        .map(_stringify)
        .where((s) => s.trim().isNotEmpty)
        .join('\n');
  }

  /// 一条规则链：选择器段与 `<js>`/@js: 段交替，result 逐段传递；
  /// 末段可带 ##正则##替换。
  static Future<Object?> _evalChain(
    Object? content,
    String rule,
    RuleContext ctx, {
    required bool wantList,
  }) async {
    var current = content;
    final segments = _splitJsSegments(rule);
    for (var i = 0; i < segments.length; i++) {
      final (isJs, text) = segments[i];
      final last = i == segments.length - 1;
      if (isJs) {
        if (ctx.jsEval == null) return wantList ? const [] : '';
        current = await ctx.jsEval!(text, _jsResult(current), ctx);
      } else {
        // 选择器段后接 JS 且无提取器：result 应是元素集
        // （result.select/text/attr），不是首元素文本
        final nextIsJs =
            i + 1 < segments.length && segments[i + 1].$1;
        current = await _evalSelector(
          current,
          text,
          ctx,
          wantList: (wantList && last) ||
              (nextIsJs && _selectorReturnsElements(text)),
        );
      }
    }
    return current;
  }

  /// 切分 `<js>...</js>` 与 @js:（@js: 吞掉其后全部）。
  static List<(bool, String)> _splitJsSegments(String rule) {
    final out = <(bool, String)>[];
    var rest = rule;
    while (rest.isNotEmpty) {
      final jsTag = rest.indexOf('<js>');
      final jsAt = _indexOfJsAt(rest);
      if (jsTag < 0 && jsAt < 0) {
        out.add((false, rest));
        break;
      }
      if (jsAt >= 0 && (jsTag < 0 || jsAt < jsTag)) {
        if (jsAt > 0) out.add((false, rest.substring(0, jsAt)));
        out.add((true, rest.substring(jsAt + 4)));
        break;
      }
      if (jsTag > 0) out.add((false, rest.substring(0, jsTag)));
      final end = rest.indexOf('</js>', jsTag);
      if (end < 0) {
        out.add((true, rest.substring(jsTag + 4)));
        break;
      }
      out.add((true, rest.substring(jsTag + 4, end)));
      rest = rest.substring(end + 5);
    }
    return out.where((s) => s.$2.trim().isNotEmpty).toList();
  }

  static int _indexOfJsAt(String s) {
    final lower = s.toLowerCase();
    var i = lower.indexOf('@js:');
    // @@js 是默认选择器转义形态的一部分时不算（样本极少）
    while (i > 0 && s[i - 1] == '@') {
      i = lower.indexOf('@js:', i + 1);
    }
    return i;
  }

  // ===== 选择器段 =====

  static Future<Object?> _evalSelector(
    Object? content,
    String segment,
    RuleContext ctx, {
    required bool wantList,
  }) async {
    var seg = segment.trim();
    if (seg.isEmpty) return wantList ? const [] : _stringify(content);

    // ##正则##替换（可多组；以 ### 结尾 = 只替换第一个）
    var regexPart = '';
    final hashIdx = _regexSplitIndex(seg);
    if (hashIdx >= 0) {
      regexPart = seg.substring(hashIdx);
      seg = seg.substring(0, hashIdx);
    }

    Object? result;
    if (seg.isEmpty) {
      // 段首 ##：对原文（元素取 outerHtml）做正则替换
      result = content is dom.Element ? content.outerHtml : content;
      if (regexPart.isNotEmpty) result = _applyRegex(result, regexPart);
      return wantList ? [result] : result;
    }
    final lower = seg.toLowerCase();
    if (lower.startsWith('@css:')) {
      result = _evalCss(content, seg.substring(5).trim(), wantList);
    } else if (lower.startsWith('@xpath:')) {
      result = LegadoRuleXpath.evalXpath(content, seg.substring(7).trim(), wantList);
    } else if (lower.startsWith('@json:')) {
      result = LegadoRuleXpath.evalJsonPath(content, seg.substring(6).trim(), wantList);
    } else if (seg.startsWith(r'$.') || seg.startsWith(r'$[') || seg == r'$') {
      result = LegadoRuleXpath.evalJsonPath(content, seg, wantList);
    } else if (seg.startsWith('//') || seg.startsWith('/')) {
      result = LegadoRuleXpath.evalXpath(content, seg, wantList);
    } else if (seg.contains('{{')) {
      result = await _evalTemplate(content, seg, ctx);
      if (wantList) result = [result];
    } else if (seg.startsWith('@get:')) {
      final key = seg.substring(5).trim().replaceAll(RegExp(r'^\{|\}$'), '');
      result = ctx.vars[key] ?? '';
      if (wantList) result = [result];
    } else {
      result = _evalDefault(content, seg, ctx, wantList);
    }

    if (regexPart.isNotEmpty) {
      result = _applyRegex(result, regexPart);
    }
    return result;
  }

  /// ## 出现位置（模板/引号内的 ## 不算，样本里基本都在段尾）
  static int _regexSplitIndex(String seg) {
    var depth = 0;
    var quote = '';
    for (var i = 0; i + 1 < seg.length; i++) {
      final c = seg[i];
      if (quote.isNotEmpty) {
        if (c == quote) quote = '';
        continue;
      }
      if (c == '"' || c == "'") {
        quote = c;
      } else if (c == '[' || c == '(' || c == '{') {
        depth++;
      } else if (c == ']' || c == ')' || c == '}') {
        depth--;
      } else if (depth == 0 && c == '#' && seg[i + 1] == '#') {
        // #id 选择器是单个 #；## 才是正则分隔（段首 ## = 对原文替换）
        return i;
      }
    }
    return -1;
  }

  static Object? _applyRegex(Object? result, String regexPart) {
    final parts = regexPart.split('##');
    // parts[0] 为空（段首 ## 前无选择器时由调用方保留原文）
    var firstOnly = regexPart.endsWith('###');
    final pairs = <(String, String)>[];
    for (var i = 1; i + 1 < parts.length + 1 && i < parts.length; i += 2) {
      final pat = parts[i];
      var rep = i + 1 < parts.length ? parts[i + 1] : '';
      if (rep.endsWith('#') && i + 2 >= parts.length) {
        firstOnly = true;
        rep = rep.substring(0, rep.length - 1);
      }
      if (pat.isNotEmpty && pat != '#') pairs.add((pat, rep));
    }
    String apply(String s) {
      var out = s;
      for (final (pat, rep) in pairs) {
        try {
          final re = _javaRegExp(pat);
          out = firstOnly
              ? out.replaceFirstMapped(re, (m) => _expandRep(rep, m))
              : out.replaceAllMapped(re, (m) => _expandRep(rep, m));
        } catch (_) {
          // 坏正则跳过，不拖垮整源
        }
      }
      return out;
    }

    if (result is List) {
      return [for (final e in result) apply(_stringify(e))];
    }
    return apply(_stringify(result));
  }


  /// Java 正则转写（30 源）：内联标志 (?i)/(?s)/(?m) 与作用域
  /// (?i:...)、\p{...} Unicode 类、\Q...\E 字面、占有量词与
  /// 原子组降级，Dart RegExp 原生不认这些写法。
  static RegExp _javaRegExp(String pat) {
    var p = pat;
    var caseSensitive = true;
    var multiLine = false;
    // 作用域标志 (?i:...) / (?-i:...) -> (?:...)，标志作用全式近似
    p = p.replaceAllMapped(RegExp(r'\(\?([a-z]*)(?:-([a-z]*))?:'), (m) {
      final on = m.group(1) ?? '';
      if (on.contains('i')) caseSensitive = false;
      if (on.contains('m')) multiLine = true;
      return '(?:';
    });
    // 全局标志 (?i) (?is) (?i-m) 等，出现在式中任意处按全局处理
    p = p.replaceAllMapped(RegExp(r'\(\?([a-z]*)(?:-([a-z]*))?\)'), (m) {
      final on = m.group(1) ?? '';
      final off = m.group(2) ?? '';
      if (on.contains('i')) caseSensitive = false;
      if (off.contains('i')) caseSensitive = true;
      if (on.contains('m')) multiLine = true;
      if (off.contains('m')) multiLine = false;
      return '';
    });
    // \Q...\E 字面引用
    p = p.replaceAllMapped(RegExp(r'\\Q(.*?)\\E', dotAll: true),
        (m) => RegExp.escape(m.group(1) ?? ''));
    // 原子组 (?>...) 与占有量词 a++ a*+ a?+ a{n,m}+
    p = p.replaceAll('(?>', '(?:');
    p = p.replaceAllMapped(
        RegExp(r'([+*?]|\{\d+(?:,\d*)?\})\+'), (m) => m.group(1)!);
    final unicode = p.contains(r'\p{') || p.contains(r'\P{');
    return RegExp(
      p,
      dotAll: true,
      caseSensitive: caseSensitive,
      multiLine: multiLine,
      unicode: unicode,
    );
  }

  static String _expandRep(String rep, Match m) {
    return rep.replaceAllMapped(RegExp(r'\$(\d+)'), (mm) {
      final idx = int.parse(mm.group(1)!);
      if (idx <= m.groupCount) return m.group(idx) ?? '';
      return '';
    });
  }

  // ===== 模板 {{ }} =====

  static Future<String> _evalTemplate(
    Object? content,
    String seg,
    RuleContext ctx,
  ) async {
    final re = RegExp(r'\{\{(.*?)\}\}', dotAll: true);
    var out = seg;
    for (final m in re.allMatches(seg).toList().reversed) {
      final expr = m.group(1)!.trim();
      String value;
      if (expr.startsWith('@@')) {
        value = await getString(content, expr.substring(2), ctx);
      } else if (expr.startsWith(r'$.') || expr.startsWith(r'$[')) {
        value = _stringify(LegadoRuleXpath.evalJsonPath(content, expr, false));
      } else if (ctx.jsEval != null) {
        final v = await ctx.jsEval!(expr, _jsResult(content), ctx);
        value = _stringify(v);
      } else {
        value = '';
      }
      out = out.replaceRange(m.start, m.end, value);
    }
    return out;
  }

  // ===== @put =====

  static Future<void> _applyPut(
    Object? content,
    String body,
    RuleContext ctx,
  ) async {
    // 形态 {"k":"rule"} 或 {k:rule}（宽松切分）
    final parsed = JsonUtils.parse('{$body}');
    if (parsed is Map) {
      for (final e in parsed.entries) {
        ctx.vars[e.key.toString()] =
            await getString(content, e.value.toString(), ctx);
      }
      return;
    }
    for (final part in body.split(',')) {
      final i = part.indexOf(':');
      if (i <= 0) continue;
      final k = part.substring(0, i).trim().replaceAll(RegExp(r'''^["']|["']$'''), '');
      final v = part.substring(i + 1).trim().replaceAll(RegExp(r'''^["']|["']$'''), '');
      ctx.vars[k] = await getString(content, v, ctx);
    }
  }

  // ===== 内容归一 =====

  static dom.Element? _asElement(Object? content) {
    if (content is dom.Element) return content;
    if (content is dom.Document) return content.documentElement;
    if (content is String) {
      final t = content.trimLeft();
      if (t.startsWith('{') || t.startsWith('[')) return null;
      return html_parser.parse(content).documentElement;
    }
    return null;
  }

  static Object? _asJson(Object? content) {
    if (content is Map || content is List) return content;
    if (content is String) {
      final t = content.trimLeft();
      if (t.startsWith('{') || t.startsWith('[')) {
        return JsonUtils.parse(content);
      }
    }
    return null;
  }

  static String _stringify(Object? v) {
    if (v == null) return '';
    if (v is String) return v;
    if (v is dom.Element) return _elementText(v);
    if (v is List) {
      return v.map(_stringify).where((s) => s.isNotEmpty).join('\n');
    }
    if (v is Map) return JsonUtils.encode(v);
    return v.toString();
  }

  /// 传给 JS 的 result：元素打标记（垫片包成带 select/text/attr/
  /// html/ownText 的元素对象，String(result) 仍是 outerHtml），
  /// JSON/字符串原样，字符串列表不误包。
  static Object? _jsResult(Object? v) {
    if (v is dom.Element) return {'__legadoElement': v.outerHtml};
    if (v is List) return [for (final e in v) _jsResult(e)];
    return v;
  }

  /// 元素序列化为 HTML（java.getElements 预求值注入用）；
  /// JSON 元素给 JSON 文本，其余给字符串本身。
  static String elementToHtml(Object? v) {
    if (v is dom.Element) return v.outerHtml;
    if (v is Map || v is List) return JsonUtils.encode(v);
    return v?.toString() ?? '';
  }

  /// 选择器段是否返回元素集（无提取器尾巴）。
  static bool _selectorReturnsElements(String segment) {
    var seg = segment.trim();
    if (seg.isEmpty || seg.contains('##')) return false;
    final lower = seg.toLowerCase();
    if (lower.startsWith('@xpath:')) seg = seg.substring(7).trim();
    if (seg.startsWith('//') || seg.startsWith('/')) {
      return !RegExp(r'(?://|/)(text\(\)|html\(\)|@[\w-]+)$')
          .hasMatch(seg) &&
          !_hasExtractorTail(seg);
    }
    if (lower.startsWith('@css:')) seg = seg.substring(5).trim();
    if (seg.startsWith(r'$.') || seg.startsWith(r'$[') || seg == r'$') {
      return false;
    }
    if (lower.startsWith('@json:') ||
        seg.contains('{{') ||
        seg.startsWith('@get:')) {
      return false;
    }
    return !_hasExtractorTail(seg);
  }

  static bool _hasExtractorTail(String seg) {
    final parts = _splitAt(seg);
    if (parts.length == 1) return _isExtractor(parts.first.trim());
    return _isExtractor(parts.last.trim());
  }

  /// 自身直接文本（不含子元素），text.词 / text()='词' 用：
  /// 祖先元素因后代含词被误选会让 @href 取到空（下一页链接）。
  static String _ownText(dom.Element el) => el.nodes
      .whereType<dom.Text>()
      .map((t) => t.text.trim())
      .where((t) => t.isNotEmpty)
      .join(' ');

  static String _elementText(dom.Element el) {
    final buf = StringBuffer();
    void walk(dom.Node n) {
      if (n is dom.Text) {
        buf.write(n.text);
      } else if (n is dom.Element) {
        final tag = n.localName ?? '';
        if (tag == 'br') {
          buf.write('\n');
          return;
        }
        if (tag == 'script' || tag == 'style') return;
        for (final c in n.nodes) {
          walk(c);
        }
        if (_blockTags.contains(tag)) buf.write('\n');
      }
    }

    walk(el);
    return buf
        .toString()
        .replaceAll(RegExp(r'[ \t\u00a0]+'), ' ')
        .replaceAll(RegExp(r'\n\s*\n+'), '\n')
        .trim();
  }

  // ===== 默认选择器 =====

  static const _extractors = {
    'text', 'textnodes', 'owntext', 'html', 'all', 'href', 'src',
    'content', 'value', 'title', 'alt', 'data-src', 'data-original',
    'poster', 'action',
  };

  static Object? _evalDefault(
    Object? content,
    String seg,
    RuleContext ctx,
    bool wantList,
  ) {
    var s = seg;
    if (s.startsWith('@@')) s = s.substring(2);

    // JSON 内容 + 裸字段名/点路径
    final json = _asJson(content);
    if (json != null && !s.contains('@') && !s.contains(' ')) {
      final v = LegadoRuleXpath._jsonField(json, s);
      if (v != null) return wantList && v is! List ? [v] : v;
    }

    final root = _asElement(content);
    if (root == null) {
      // 纯文本内容：段本身是字面量（如 tocUrl 直接写地址）原样返回
      return wantList ? [seg] : seg;
    }

    final parts = _splitAt(s);
    var current = <dom.Element>[root];
    String? extractor;
    for (var i = 0; i < parts.length; i++) {
      final part = parts[i].trim();
      if (part.isEmpty) continue;
      final last = i == parts.length - 1;
      if (last && parts.length > 1 && _isExtractor(part)) {
        extractor = part;
        break;
      }
      if (last && parts.length == 1 && _isExtractor(part)) {
        extractor = part;
        break;
      }
      current = _selectSegment(current, part);
      if (current.isEmpty) break;
    }
    if (extractor != null) {
      final values = [for (final el in current) _extract(el, extractor)];
      return wantList
          ? values
          : values.firstWhere((e) => e.isNotEmpty, orElse: () => '');
    }
    if (wantList) return current;
    if (current.isEmpty) return '';
    // 无提取器取首元素文本；段是字面地址且无命中时回字面量
    return _elementText(current.first);
  }

  static bool _isExtractor(String part) {
    final p = part.toLowerCase();
    if (_extractors.contains(p)) return true;
    // 裸属性名（无 .#[] 空格，且不是常见标签名后跟索引）
    if (RegExp(r'^[a-zA-Z][\w-]*$').hasMatch(part) &&
        !_htmlTags.contains(p)) {
      return true;
    }
    return false;
  }

  static const _htmlTags = {
    'a', 'p', 'div', 'span', 'li', 'ul', 'ol', 'td', 'tr', 'table',
    'img', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'dd', 'dt', 'dl',
    'section', 'article', 'header', 'footer', 'nav', 'body', 'html',
    'input', 'button', 'select', 'option', 'form', 'label', 'strong',
    'em', 'b', 'i', 'font', 'br', 'hr', 'pre', 'code', 'blockquote',
  };

  static String _extract(dom.Element el, String extractor) {
    switch (extractor.toLowerCase()) {
      case 'text':
        return _elementText(el);
      case 'owntext':
        return el.nodes
            .whereType<dom.Text>()
            .map((t) => t.text.trim())
            .where((t) => t.isNotEmpty)
            .join(' ');
      case 'textnodes':
        return el.nodes
            .whereType<dom.Text>()
            .map((t) => t.text.trim())
            .where((t) => t.isNotEmpty)
            .join('\n');
      case 'html':
        return el.innerHtml;
      case 'all':
        return el.outerHtml;
      default:
        return el.attributes[extractor] ??
            el.attributes[extractor.toLowerCase()] ??
            '';
    }
  }

  /// 按 @ 切分（括号/引号内不切）。
  static List<String> _splitAt(String s) => _splitTop(s, '@');

  static List<String> _splitTop(String s, String op) {
    final out = <String>[];
    var depth = 0;
    var quote = '';
    var start = 0;
    var i = 0;
    while (i < s.length) {
      final c = s[i];
      if (quote.isNotEmpty) {
        if (c == quote) quote = '';
        i++;
        continue;
      }
      if (c == '"' || c == "'") {
        quote = c;
      } else if (c == '[' || c == '(' || c == '{') {
        depth++;
      } else if (c == ']' || c == ')' || c == '}') {
        depth--;
      } else if (depth == 0 && s.startsWith(op, i)) {
        out.add(s.substring(start, i));
        i += op.length;
        start = i;
        continue;
      }
      i++;
    }
    out.add(s.substring(start));
    return out;
  }

  /// 一段选择器：逗号并集，空格后代、> 子级、+ 相邻、~ 后续兄弟。
  /// 默认段与 @css: 共用同一引擎，伪类口径统一（jsoup 子集）。
  static List<dom.Element> _selectSegment(
    List<dom.Element> roots,
    String segment,
  ) {
    final groups = _splitTop(segment, ',')
        .map((g) => g.trim())
        .where((g) => g.isNotEmpty)
        .toList();
    if (groups.length <= 1) {
      return _selectSteps(roots, segment);
    }
    final out = <dom.Element>[];
    for (final g in groups) {
      out.addAll(_selectSteps(roots, g));
    }
    final deduped = _dedupe(out);
    // 并集按文档序排（jsoup 口径），拿不到文档序就保持组序
    if (roots.isNotEmpty && deduped.length > 1) {
      var top = roots.first;
      while (top.parent != null) {
        top = top.parent!;
      }
      final order = <dom.Element, int>{top: -1};
      final all = top.querySelectorAll('*');
      for (var i = 0; i < all.length; i++) {
        order[all[i]] = i;
      }
      deduped.sort(
          (a, b) => (order[a] ?? 1 << 30).compareTo(order[b] ?? 1 << 30));
    }
    return deduped;
  }

  static List<dom.Element> _selectSteps(
    List<dom.Element> roots,
    String segment,
  ) {
    var current = roots;
    final steps = _splitCombinators(segment);
    for (final (combinator, simple) in steps) {
      final next = <dom.Element>[];
      for (final root in current) {
        next.addAll(_selectSimple(root, simple, combinator));
      }
      current = _dedupe(next);
      if (current.isEmpty) break;
    }
    return current;
  }

  static List<(String, String)> _splitCombinators(String segment) {
    final out = <(String, String)>[];
    var depth = 0;
    var quote = '';
    var combinator = ' ';
    var start = 0;
    var i = 0;
    void push(int end) {
      final simple = segment.substring(start, end).trim();
      if (simple.isNotEmpty) out.add((combinator, simple));
    }

    bool isComb(String c) => c == '>' || c == '+' || c == '~';
    while (i < segment.length) {
      final c = segment[i];
      if (quote.isNotEmpty) {
        if (c == quote) quote = '';
        i++;
        continue;
      }
      if (c == '"' || c == "'") {
        quote = c;
      } else if (c == '[' || c == '(') {
        depth++;
      } else if (c == ']' || c == ')') {
        depth--;
      } else if (depth == 0 && isComb(c)) {
        push(i);
        combinator = c;
        i++;
        start = i;
        continue;
      } else if (depth == 0 && c == ' ') {
        // 空格后跟 >/+/~ 时不单独成步
        var j = i;
        while (j < segment.length && segment[j] == ' ') {
          j++;
        }
        if (j < segment.length && isComb(segment[j])) {
          i = j;
          continue;
        }
        push(i);
        combinator = ' ';
        i = j;
        start = i;
        continue;
      }
      i++;
    }
    push(segment.length);
    return out;
  }

  // ===== 伪类（默认段 / @css: / :not / :has 共用） =====

  static const _pseudoNames = {
    'first', 'last', 'eq', 'lt', 'gt', 'even', 'odd',
    'nth-child', 'nth-last-child', 'nth-of-type', 'nth-last-of-type',
    'first-child', 'last-child', 'only-child',
    'first-of-type', 'last-of-type', 'only-of-type',
    'empty', 'parent', 'root', 'link',
    'contains', 'containsown', 'containsdata',
    'matches', 'matchesown', 'has', 'hasown', 'not',
    'is', 'where', 'any',
    // 状态类伪类静态页无从判定，按命中处理不误杀
    'hover', 'visited', 'active', 'focus', 'checked', 'disabled',
    'enabled', 'required', 'optional', 'read-only', 'read-write',
    'before', 'after', 'first-line', 'first-letter', 'selection',
    'lang', 'dir',
  };

  static const _setPseudos = {'first', 'last', 'eq', 'lt', 'gt', 'even', 'odd'};

  /// 摘出顶层伪类（括号/属性/引号内的冒号不算），返回
  /// (剩余选择器, [(伪类名, 参数)...])，顺序保留。
  static (String, List<(String, String)>) _extractPseudos(String s) {
    final out = StringBuffer();
    final pseudos = <(String, String)>[];
    var bracket = 0;
    var quote = '';
    var i = 0;
    while (i < s.length) {
      final c = s[i];
      if (quote.isNotEmpty) {
        out.write(c);
        if (c == quote) quote = '';
        i++;
        continue;
      }
      if (c == '"' || c == "'") {
        quote = c;
        out.write(c);
        i++;
        continue;
      }
      if (c == '[') bracket++;
      if (c == ']') bracket--;
      if (c == ':' && bracket == 0) {
        var j = i + 1;
        if (j < s.length && s[j] == ':') j++;
        final nameMatch =
            RegExp(r'[a-zA-Z][a-zA-Z-]*').matchAsPrefix(s, j);
        if (nameMatch != null) {
          final name = nameMatch.group(0)!.toLowerCase();
          if (_pseudoNames.contains(name)) {
            var k = nameMatch.end;
            var arg = '';
            if (k < s.length && s[k] == '(') {
              var depth = 0;
              var q = '';
              final argStart = k + 1;
              while (k < s.length) {
                final ch = s[k];
                if (q.isNotEmpty) {
                  if (ch == q) q = '';
                } else if (ch == '"' || ch == "'") {
                  q = ch;
                } else if (ch == '(') {
                  depth++;
                } else if (ch == ')') {
                  depth--;
                  if (depth == 0) break;
                }
                k++;
              }
              arg = s.substring(argStart, k.clamp(argStart, s.length));
              if (k < s.length) k++;
            }
            pseudos.add((name, _unquote(arg.trim())));
            i = k;
            continue;
          }
        }
      }
      out.write(c);
      i++;
    }
    return (out.toString(), pseudos);
  }

  static String _unquote(String s) {
    if (s.length >= 2 &&
        ((s.startsWith('"') && s.endsWith('"')) ||
            (s.startsWith("'") && s.endsWith("'")))) {
      return s.substring(1, s.length - 1);
    }
    return s;
  }

  /// 按序施加伪类：集合类（eq/lt/gt/first/last/even/odd）切结果集，
  /// 其余逐元素判定。
  static List<dom.Element> _applyPseudos(
    List<dom.Element> pool,
    List<(String, String)> pseudos,
  ) {
    var cur = pool;
    for (final (name, arg) in pseudos) {
      if (cur.isEmpty) break;
      switch (name) {
        case 'first':
          cur = cur.take(1).toList();
        case 'last':
          cur = [cur.last];
        case 'even':
          cur = [
            for (var i = 0; i < cur.length; i++)
              if (i.isEven) cur[i],
          ];
        case 'odd':
          cur = [
            for (var i = 0; i < cur.length; i++)
              if (i.isOdd) cur[i],
          ];
        case 'eq' || 'lt' || 'gt':
          final n = int.tryParse(arg.trim()) ?? 0;
          final idx = n < 0 ? cur.length + n : n;
          if (name == 'eq') {
            cur = idx >= 0 && idx < cur.length ? [cur[idx]] : const [];
          } else if (name == 'lt') {
            cur = cur.take(idx.clamp(0, cur.length)).toList();
          } else {
            cur = cur.skip((idx + 1).clamp(0, cur.length)).toList();
          }
        default:
          cur = cur.where((el) => _pseudoMatches(el, name, arg)).toList();
      }
    }
    return cur;
  }

  static List<dom.Element> _siblingsOf(dom.Element el, {bool ofType = false}) {
    final parent = el.parent;
    if (parent == null) return [el];
    final sibs = parent.children;
    return ofType
        ? sibs.where((e) => e.localName == el.localName).toList()
        : sibs;
  }

  /// nth 公式 an+b（含 odd/even/整数/-n+3/n+2），pos 为 1 基位置。
  static bool _nthMatches(String arg, int pos) {
    final a = arg.trim().toLowerCase().replaceAll(' ', '');
    if (a == 'odd') return pos.isOdd;
    if (a == 'even') return pos.isEven;
    final plain = int.tryParse(a);
    if (plain != null) return pos == plain;
    final m = RegExp(r'^([+-]?\d*)n([+-]\d+)?$').firstMatch(a);
    if (m == null) return false;
    final coefRaw = m.group(1)!;
    final coef = coefRaw.isEmpty || coefRaw == '+'
        ? 1
        : coefRaw == '-'
            ? -1
            : int.parse(coefRaw);
    final offset = int.tryParse(m.group(2) ?? '0') ?? 0;
    if (coef == 0) return pos == offset;
    final diff = pos - offset;
    return diff % coef == 0 && diff ~/ coef >= 0;
  }

  static bool _pseudoMatches(dom.Element el, String name, String arg) {
    switch (name) {
      case 'nth-child':
        return _nthMatches(arg, _siblingsOf(el).indexOf(el) + 1);
      case 'nth-last-child':
        final sibs = _siblingsOf(el);
        return _nthMatches(arg, sibs.length - sibs.indexOf(el));
      case 'nth-of-type':
        return _nthMatches(
            arg, _siblingsOf(el, ofType: true).indexOf(el) + 1);
      case 'nth-last-of-type':
        final sibs = _siblingsOf(el, ofType: true);
        return _nthMatches(arg, sibs.length - sibs.indexOf(el));
      case 'first-child':
        return _siblingsOf(el).first == el;
      case 'last-child':
        return _siblingsOf(el).last == el;
      case 'only-child':
        return _siblingsOf(el).length == 1;
      case 'first-of-type':
        return _siblingsOf(el, ofType: true).first == el;
      case 'last-of-type':
        return _siblingsOf(el, ofType: true).last == el;
      case 'only-of-type':
        return _siblingsOf(el, ofType: true).length == 1;
      case 'empty':
        return el.children.isEmpty && _elementText(el).isEmpty;
      case 'parent':
        return el.children.isNotEmpty || _elementText(el).isNotEmpty;
      case 'root':
        return el.parent == null;
      case 'link':
        return el.localName == 'a' && el.attributes.containsKey('href');
      case 'contains' || 'containsdata':
        return _elementText(el).contains(arg);
      case 'containsown':
        return _ownText(el).contains(arg);
      case 'matches':
        try {
          return _javaRegExp(arg).hasMatch(_elementText(el));
        } catch (_) {
          return false;
        }
      case 'matchesown':
        try {
          return _javaRegExp(arg).hasMatch(_ownText(el));
        } catch (_) {
          return false;
        }
      case 'has':
        return _selectSegment([el], arg).isNotEmpty;
      case 'hasown':
        return el.children.any((c) => _matchesSelector(c, arg));
      case 'not':
        return !_matchesSelector(el, arg);
      case 'is' || 'where' || 'any':
        return _matchesSelector(el, arg);
      default:
        return true;
    }
  }

  /// 元素是否命中一个选择器（:not/:is 参数，支持逗号与组合符链）。
  static bool _matchesSelector(dom.Element el, String selector) {
    for (final group in _splitTop(selector, ',')) {
      final steps = _splitCombinators(group.trim());
      if (steps.isNotEmpty && _matchesChain(el, steps, steps.length - 1)) {
        return true;
      }
    }
    return false;
  }

  static bool _matchesChain(
    dom.Element el,
    List<(String, String)> steps,
    int idx,
  ) {
    final spec = _parseSimple(steps[idx].$2);
    if (!_matchesSpec(el, spec)) return false;
    final perElement = [
      for (final p in spec.pseudos)
        if (!_setPseudos.contains(p.$1)) p,
    ];
    if (_applyPseudos([el], perElement).isEmpty) return false;
    if (idx == 0) return true;
    final combinator = steps[idx].$1;
    switch (combinator) {
      case '>':
        final parent = el.parent;
        return parent != null && _matchesChain(parent, steps, idx - 1);
      case '+':
        final sibs = _siblingsOf(el);
        final i = sibs.indexOf(el);
        return i > 0 && _matchesChain(sibs[i - 1], steps, idx - 1);
      case '~':
        final sibs = _siblingsOf(el);
        final i = sibs.indexOf(el);
        for (var j = 0; j < i; j++) {
          if (_matchesChain(sibs[j], steps, idx - 1)) return true;
        }
        return false;
      default:
        var parent = el.parent;
        while (parent != null) {
          if (_matchesChain(parent, steps, idx - 1)) return true;
          parent = parent.parent;
        }
        return false;
    }
  }

  // ===== 简单选择器解析 =====

  static _SimpleSpec _parseSimple(String simple) {
    var (s, pseudos) = _extractPseudos(simple.trim());
    s = s.trim();
    final spec = _SimpleSpec(pseudos: pseudos);
    if (s == 'children') {
      spec.isChildren = true;
      return spec;
    }

    // 索引后缀 [N] / [!N] / [a:b] / [a,b]
    final bracketIdx = RegExp(r'\[(!?-?\d+(?::[-\d]*)?(?:,[-\d]+)*)\]$')
        .firstMatch(s);
    if (bracketIdx != null) {
      final body = bracketIdx.group(1)!;
      s = s.substring(0, bracketIdx.start);
      if (body.startsWith('!')) {
        spec
          ..exclude = true
          ..indexSpec = [int.parse(body.substring(1))];
      } else if (body.contains(':')) {
        final ab = body.split(':');
        spec.indexSpec = [
          int.tryParse(ab[0]) ?? 0,
          ab.length > 1 && ab[1].isNotEmpty ? int.parse(ab[1]) : 1 << 30,
        ];
      } else {
        spec.indexSpec = body.split(',').map(int.parse).toList();
      }
    }

    // legado 段形态：class.name / tag.name / id.name / text.词，尾 .index
    final legadoHead = RegExp(r'^(class|tag|id|text)\.(.+)$').firstMatch(s);
    if (legadoHead != null) {
      final kind = legadoHead.group(1)!;
      var rest = legadoHead.group(2)!;
      final idxMatch = RegExp(r'\.(-?\d+)$').firstMatch(rest);
      if (idxMatch != null && spec.indexSpec == null) {
        spec.indexSpec = [int.parse(idxMatch.group(1)!)];
        rest = rest.substring(0, idxMatch.start);
      }
      switch (kind) {
        case 'class':
          spec.cls = rest;
        case 'tag':
          spec.tag = rest.toLowerCase();
        case 'id':
          spec.id = rest;
        case 'text':
          spec.textContains = rest;
      }
      return spec;
    }

    // CSS 式简单选择器
    var rest = s;
    // 属性过滤 [attr] [attr=v/$=/^=/*=/~=正则/!=/|=/=词]；
    // 手动扫括号，~= 正则值里带 [23] 字符类不被 ] 截断
    final attrRe = RegExp(
        r'''^([\w:-]+)\s*([~|^$*!]?=)?\s*(?:"([^"]*)"|'([^']*)'|(.*?))?\s*[isIS]?$''',
        dotAll: true);
    final buf = StringBuffer();
    var i = 0;
    while (i < rest.length) {
      if (rest[i] == '[') {
        var depth = 0;
        var quote = '';
        var j = i;
        while (j < rest.length) {
          final ch = rest[j];
          if (quote.isNotEmpty) {
            if (ch == quote) quote = '';
          } else if (ch == '"' || ch == "'") {
            quote = ch;
          } else if (ch == '[') {
            depth++;
          } else if (ch == ']') {
            depth--;
            if (depth == 0) break;
          }
          j++;
        }
        if (j < rest.length) {
          final m = attrRe.firstMatch(rest.substring(i + 1, j));
          if (m != null) {
            spec.attrFilters.add((
              m.group(1)!,
              m.group(2) ?? '',
              (m.group(3) ?? m.group(4) ?? m.group(5) ?? '').trim(),
            ));
            i = j + 1;
            continue;
          }
        }
      }
      buf.write(rest[i]);
      i++;
    }
    rest = buf.toString();
    // 尾随 .index（p.0 / a.-1 / .cls.2）
    final idxMatch = RegExp(r'\.(-?\d+)$').firstMatch(rest);
    if (idxMatch != null && spec.indexSpec == null) {
      spec.indexSpec = [int.parse(idxMatch.group(1)!)];
      rest = rest.substring(0, idxMatch.start);
    }
    final idMatch = RegExp(r'#([\w-]+)').firstMatch(rest);
    if (idMatch != null) {
      spec.id = idMatch.group(1);
      rest = rest.replaceFirst(idMatch.group(0)!, '');
    }
    final classes = RegExp(r'\.([\w-]+)').allMatches(rest).toList();
    if (classes.isNotEmpty) {
      spec.cls = classes.map((m) => m.group(1)!).join(' ');
      rest = rest.replaceAll(RegExp(r'\.[\w-]+'), '');
    }
    rest = rest.trim();
    if (rest.isNotEmpty && rest != '*') spec.tag = rest.toLowerCase();
    return spec;
  }

  static bool _matchesSpec(dom.Element el, _SimpleSpec spec) {
    if (spec.tag != null && el.localName != spec.tag) return false;
    if (spec.id != null && el.id != spec.id) return false;
    if (spec.cls != null) {
      for (final c in spec.cls!.split(' ')) {
        if (!el.classes.contains(c)) return false;
      }
    }
    if (spec.textContains != null &&
        !_ownText(el).contains(spec.textContains!)) {
      return false;
    }
    for (final (name, op, value) in spec.attrFilters) {
      final actual =
          el.attributes[name] ?? el.attributes[name.toLowerCase()];
      if (op == '!=') {
        if (actual == value) return false;
        continue;
      }
      if (actual == null) return false;
      switch (op) {
        case '=':
          if (actual != value) return false;
        case r'$=':
          if (!actual.endsWith(value)) return false;
        case '^=':
          if (!actual.startsWith(value)) return false;
        case '*=':
          if (!actual.contains(value)) return false;
        case '~=':
          // jsoup 口径：~= 是正则匹配（[href~=book2]）
          var ok = false;
          try {
            ok = _javaRegExp(value).hasMatch(actual);
          } catch (_) {
            ok = actual.contains(value);
          }
          if (!ok) return false;
        case '|=':
          if (actual != value && !actual.startsWith('$value-')) {
            return false;
          }
      }
    }
    return true;
  }

  /// 简单选择器：[tag|class|id|text].name[.index] / .cls / #id /
  /// tag.cls / [attr=val] / children / 伪类，尾随索引同旧。
  static List<dom.Element> _selectSimple(
    dom.Element root,
    String simple,
    String combinator,
  ) {
    if (simple.trim().isEmpty) return const [];
    final spec = _parseSimple(simple);
    if (spec.isChildren) {
      return _applyIndex(
        _applyPseudos(root.children.toList(), spec.pseudos),
        spec.indexSpec,
        spec.exclude,
      );
    }

    List<dom.Element> pool;
    switch (combinator) {
      case '>':
        pool = root.children.where((el) => _matchesSpec(el, spec)).toList();
      case '+':
        final sibs = _siblingsOf(root);
        final idx = sibs.indexOf(root);
        pool = [
          if (idx >= 0 &&
              idx + 1 < sibs.length &&
              _matchesSpec(sibs[idx + 1], spec))
            sibs[idx + 1],
        ];
      case '~':
        final sibs = _siblingsOf(root);
        final idx = sibs.indexOf(root);
        pool = [
          for (var i = idx + 1; i < sibs.length; i++)
            if (_matchesSpec(sibs[i], spec)) sibs[i],
        ];
      default:
        pool = root
            .querySelectorAll('*')
            .where((el) => _matchesSpec(el, spec))
            .toList();
        // 根自身也可能命中（text.下一页 根自身文本含词、:root）
        final rootItself = spec.textContains != null ||
            spec.pseudos.any((p) => p.$1 == 'root');
        if (rootItself && _matchesSpec(root, spec)) {
          pool = [root, ...pool];
        }
    }
    pool = _applyPseudos(pool, spec.pseudos);
    return _applyIndex(pool, spec.indexSpec, spec.exclude);
  }

  static List<dom.Element> _applyIndex(
    List<dom.Element> pool,
    List<int>? spec,
    bool exclude,
  ) {
    if (spec == null || pool.isEmpty) return pool;
    int norm(int i) => i < 0 ? pool.length + i : i;
    if (exclude) {
      final drop = norm(spec.first);
      return [
        for (var i = 0; i < pool.length; i++)
          if (i != drop) pool[i],
      ];
    }
    if (spec.length == 2 && spec[1] > 1000) {
      final from = norm(spec[0]).clamp(0, pool.length);
      return pool.sublist(from);
    }
    if (spec.length == 2) {
      final from = norm(spec[0]).clamp(0, pool.length);
      final to = norm(spec[1]).clamp(from, pool.length);
      return pool.sublist(from, to);
    }
    return [
      for (final i in spec)
        if (norm(i) >= 0 && norm(i) < pool.length) pool[norm(i)],
    ];
  }

  static List<dom.Element> _dedupe(List<dom.Element> list) {
    final seen = <dom.Element>{};
    return [for (final e in list) if (seen.add(e)) e];
  }

  // ===== @css:（与默认段同一选择器引擎，伪类口径统一） =====

  static Object? _evalCss(Object? content, String seg, bool wantList) {
    final root = _asElement(content);
    if (root == null) return wantList ? const [] : '';
    final parts = _splitAt(seg);
    var selector = parts.first.trim();
    String? extractor;
    if (parts.length > 1 && _isExtractor(parts.last.trim())) {
      extractor = parts.last.trim();
      selector = parts.sublist(0, parts.length - 1).join('@').trim();
    }
    if (selector.isEmpty) selector = '*';
    final found = _selectSegment([root], selector);
    if (extractor != null) {
      final values = [for (final el in found) _extract(el, extractor)];
      return wantList
          ? values
          : values.firstWhere((e) => e.isNotEmpty, orElse: () => '');
    }
    return wantList
        ? found
        : (found.isEmpty ? '' : _elementText(found.first));
  }
}

/// 简单选择器解析产物（_parseSimple）。
class _SimpleSpec {
  _SimpleSpec({required this.pseudos});

  final List<(String, String)> pseudos;
  final List<(String, String, String)> attrFilters = [];
  String? tag;
  String? cls;
  String? id;
  String? textContains;
  List<int>? indexSpec;
  bool exclude = false;
  bool isChildren = false;
}
