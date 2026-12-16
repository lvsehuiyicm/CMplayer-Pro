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
  final Map<String, String> vars;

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
  static String resolveUrl(String base, String url) {
    final u = url.trim();
    if (u.isEmpty) return u;
    if (u.startsWith('data:') || u.startsWith('javascript:')) return u;
    try {
      return Uri.parse(base).resolve(u).toString();
    } catch (_) {
      return u;
    }
  }

  /// HTML 正文转纯文本：块级标签换行、去标签、实体还原。
  static String htmlToText(String html) {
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
        current = await _evalSelector(
          current,
          text,
          ctx,
          wantList: wantList && last,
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

  /// 传给 JS 的 result：元素给 outerHtml，JSON 原样，字符串原样。
  static Object? _jsResult(Object? v) {
    if (v is dom.Element) return v.outerHtml;
    if (v is List) return [for (final e in v) _jsResult(e)];
    return v;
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

  /// 一段选择器：空格后代、> 子级、+ 相邻兄弟串联。
  static List<dom.Element> _selectSegment(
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
      } else if (depth == 0 && (c == '>' || c == '+')) {
        push(i);
        combinator = c;
        i++;
        start = i;
        continue;
      } else if (depth == 0 && c == ' ') {
        // 空格后跟 >/+ 时不单独成步
        var j = i;
        while (j < segment.length && segment[j] == ' ') {
          j++;
        }
        if (j < segment.length && (segment[j] == '>' || segment[j] == '+')) {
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

  /// 简单选择器：[tag|class|id|text].name[.index] / .cls / #id /
  /// tag.cls / [attr=val] / children，尾随索引 .N / [N] / [a:b] / [!N]。
  static List<dom.Element> _selectSimple(
    dom.Element root,
    String simple,
    String combinator,
  ) {
    var s = simple.trim();
    if (s.isEmpty) return const [];
    if (s == 'children') return root.children.toList();

    // 索引后缀
    List<int>? indexSpec;
    var exclude = false;
    final bracketIdx = RegExp(r'\[(!?-?\d+(?::[-\d]*)?(?:,[-\d]+)*)\]$')
        .firstMatch(s);
    if (bracketIdx != null && !s.contains('=')) {
      final body = bracketIdx.group(1)!;
      s = s.substring(0, bracketIdx.start);
      if (body.startsWith('!')) {
        exclude = true;
        indexSpec = [int.parse(body.substring(1))];
      } else if (body.contains(':')) {
        final ab = body.split(':');
        indexSpec = [
          int.tryParse(ab[0]) ?? 0,
          ab.length > 1 && ab[1].isNotEmpty ? int.parse(ab[1]) : 1 << 30,
        ];
      } else {
        indexSpec = body.split(',').map(int.parse).toList();
      }
    }

    // legado 段形态：class.name / tag.name / id.name / text.词，尾 .index
    String? tag;
    String? cls;
    String? id;
    String? textContains;
    final attrFilters = <(String, String, String)>[]; // name, op, value

    final legadoHead = RegExp(r'^(class|tag|id|text)\.(.+)$').firstMatch(s);
    if (legadoHead != null) {
      final kind = legadoHead.group(1)!;
      var rest = legadoHead.group(2)!;
      final idxMatch = RegExp(r'\.(-?\d+)$').firstMatch(rest);
      if (idxMatch != null && indexSpec == null) {
        indexSpec = [int.parse(idxMatch.group(1)!)];
        rest = rest.substring(0, idxMatch.start);
      }
      switch (kind) {
        case 'class':
          cls = rest;
        case 'tag':
          tag = rest.toLowerCase();
        case 'id':
          id = rest;
        case 'text':
          textContains = rest;
      }
    } else {
      // CSS 式简单选择器
      var rest = s;
      // 属性过滤 [attr] [attr=v] [attr$=v] [attr^=v] [attr*=v]
      rest = rest.replaceAllMapped(
        RegExp(r'''\[([\w-]+)\s*([*$^]?=)?\s*(?:"([^"]*)"|'([^']*)'|([^\]]*))?\]'''),
        (m) {
          attrFilters.add((
            m.group(1)!,
            m.group(2) ?? '',
            (m.group(3) ?? m.group(4) ?? m.group(5) ?? '').trim(),
          ));
          return '';
        },
      );
      // 尾随 .index（p.0 / a.-1 / .cls.2）
      final idxMatch = RegExp(r'\.(-?\d+)$').firstMatch(rest);
      if (idxMatch != null && indexSpec == null) {
        indexSpec = [int.parse(idxMatch.group(1)!)];
        rest = rest.substring(0, idxMatch.start);
      }
      final idMatch = RegExp(r'#([\w-]+)').firstMatch(rest);
      if (idMatch != null) {
        id = idMatch.group(1);
        rest = rest.replaceFirst(idMatch.group(0)!, '');
      }
      final classes = RegExp(r'\.([\w-]+)').allMatches(rest).toList();
      if (classes.isNotEmpty) {
        cls = classes.map((m) => m.group(1)!).join(' ');
        rest = rest.replaceAll(RegExp(r'\.[\w-]+'), '');
      }
      rest = rest.trim();
      if (rest.isNotEmpty && rest != '*') tag = rest.toLowerCase();
    }

    bool matches(dom.Element el) {
      if (tag != null && el.localName != tag) return false;
      if (id != null && el.id != id) return false;
      if (cls != null) {
        for (final c in cls.split(' ')) {
          if (!el.classes.contains(c)) return false;
        }
      }
      if (textContains != null && !_ownText(el).contains(textContains)) {
        return false;
      }
      for (final (name, op, value) in attrFilters) {
        final actual = el.attributes[name] ?? el.attributes[name.toLowerCase()];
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
        }
      }
      return true;
    }

    List<dom.Element> pool;
    switch (combinator) {
      case '>':
        pool = root.children.where(matches).toList();
      case '+':
        final parent = root.parent;
        if (parent == null) return const [];
        final siblings = parent.children;
        final idx = siblings.indexOf(root);
        pool = [
          if (idx >= 0 && idx + 1 < siblings.length && matches(siblings[idx + 1]))
            siblings[idx + 1],
        ];
      default:
        pool = root.querySelectorAll('*').where(matches).toList();
        // 根自身也可能命中（段首 class.x 时根是整页不命中；子段根是
        // 上一段元素，如 li@a 中 a 是子级，根不命中；text.下一页
        // 根自身文本含词时应命中自身）
        if (textContains != null && matches(root)) {
          pool = [root, ...pool];
        }
    }
    return _applyIndex(pool, indexSpec, exclude);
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

  // ===== @css: =====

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
    // jQuery 伪类子集：:eq(n) :lt(n) :gt(n) :contains(词)
    int? eq;
    int? lt;
    int? gt;
    String? contains;
    selector = selector.replaceAllMapped(
      RegExp(r':(eq|lt|gt)\((-?\d+)\)'),
      (m) {
        final n = int.parse(m.group(2)!);
        if (m.group(1) == 'eq') eq = n;
        if (m.group(1) == 'lt') lt = n;
        if (m.group(1) == 'gt') gt = n;
        return '';
      },
    );
    selector = selector.replaceAllMapped(
      RegExp(r''':contains\((?:"([^"]*)"|'([^']*)'|([^)]*))\)'''),
      (m) {
        contains = m.group(1) ?? m.group(2) ?? m.group(3);
        return '';
      },
    );
    if (selector.isEmpty) selector = '*';
    List<dom.Element> found;
    try {
      found = root.querySelectorAll(selector);
    } catch (_) {
      return wantList ? const [] : '';
    }
    if (contains != null) {
      found = found
          .where((e) => _elementText(e).contains(contains!))
          .toList();
    }
    if (eq != null) {
      final i = eq! < 0 ? found.length + eq! : eq!;
      found = i >= 0 && i < found.length ? [found[i]] : const [];
    }
    if (lt != null) found = found.take(lt!).toList();
    if (gt != null) found = found.skip(gt! + 1).toList();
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
