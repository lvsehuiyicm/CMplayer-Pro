part of 'legado_rule.dart';

/// @XPath 与 JSONPath 子集（规则引擎拆分文件，同 library 共享私有成员）。
extension LegadoRuleXpath on LegadoRule {
  // ===== @XPath: 子集 =====

  static Object? evalXpath(Object? content, String seg, bool wantList) {
    final root = LegadoRule._asElement(content);
    if (root == null) return wantList ? const [] : '';
    var expr = seg.trim();
    // 并集 a|b（顶层 |，引号/括号内不算）
    final unions = LegadoRule._splitTop(expr, '|');
    if (unions.length > 1) {
      final merged = <dom.Element>[];
      final values = <String>[];
      var hasExtractor = false;
      for (final u in unions) {
        final v = evalXpath(content, u.trim(), true);
        if (v is List) {
          for (final e in v) {
            if (e is dom.Element) {
              if (!merged.contains(e)) merged.add(e);
            } else {
              hasExtractor = true;
              values.add(e.toString());
            }
          }
        }
      }
      if (hasExtractor) {
        return wantList
            ? values
            : values.firstWhere((e) => e.isNotEmpty, orElse: () => '');
      }
      return wantList
          ? merged
          : (merged.isEmpty ? '' : LegadoRule._elementText(merged.first));
    }
    String? extractor;
    // 尾提取器：/text() //text() /html() /@attr，legado 式 @html/@href
    final suffix = RegExp(
      r'(?://|/)(text\(\)|html\(\)|@([\w-]+))$',
    ).firstMatch(expr);
    if (suffix != null) {
      extractor =
          suffix.group(2) ?? (suffix.group(1) == 'html()' ? 'html' : 'text');
      expr = expr.substring(0, suffix.start);
    } else {
      final at = RegExp(
        r'@(text|html|all|href|src|content|value|title|alt|data-src)$',
      ).firstMatch(expr);
      if (at != null && at.start > 0 && expr[at.start - 1] != '/') {
        extractor = at.group(1);
        expr = expr.substring(0, at.start);
      }
    }
    var current = <dom.Element>[root];
    for (final (descendant, step) in _xpathSteps(expr)) {
      final next = <dom.Element>[];
      for (final el in current) {
        next.addAll(_xpathStep(el, step, descendant));
      }
      current = LegadoRule._dedupe(next);
      if (current.isEmpty) break;
    }
    if (extractor != null) {
      final values = [
        for (final el in current) LegadoRule._extract(el, extractor),
      ];
      return wantList
          ? values
          : values.firstWhere((e) => e.isNotEmpty, orElse: () => '');
    }
    return wantList
        ? current
        : (current.isEmpty ? '' : LegadoRule._elementText(current.first));
  }

  static List<(bool, String)> _xpathSteps(String expr) {
    final out = <(bool, String)>[];
    var i = 0;
    var descendant = false;
    if (expr.startsWith('//')) {
      descendant = true;
      i = 2;
    } else if (expr.startsWith('/')) {
      i = 1;
    } else if (expr.startsWith('./')) {
      i = 2;
    }
    var depth = 0;
    var quote = '';
    var start = i;
    while (i < expr.length) {
      final c = expr[i];
      if (quote.isNotEmpty) {
        if (c == quote) quote = '';
      } else if (c == '"' || c == "'") {
        quote = c;
      } else if (c == '[') {
        depth++;
      } else if (c == ']') {
        depth--;
      } else if (c == '/' && depth == 0) {
        final step = expr.substring(start, i).trim();
        if (step.isNotEmpty) out.add((descendant, step));
        if (i + 1 < expr.length && expr[i + 1] == '/') {
          descendant = true;
          i += 2;
        } else {
          descendant = false;
          i += 1;
        }
        start = i;
        continue;
      }
      i++;
    }
    final last = expr.substring(start).trim();
    if (last.isNotEmpty) out.add((descendant, last));
    return out;
  }

  /// 一步：[axis::]tag[谓词]…。谓词里的 position()/last()/[N]
  /// 按 XPath 语义在每个父节点（或轴上下文）内计数，如
  /// `//td[@id='text']/p[position() < last()-1]` 取除最后两段外
  /// 的全部段落（耽美小说正文规则，0.0.39 定罪修复）。
  static List<dom.Element> _xpathStep(
    dom.Element root,
    String step,
    bool descendant,
  ) {
    if (step == '..') {
      final p = root.parent;
      return p == null ? const [] : [p];
    }
    if (step == '.') return [root];
    var rest = step;
    String? axis;
    final axisMatch = RegExp(r'^([\w-]+)::').firstMatch(rest);
    if (axisMatch != null) {
      axis = axisMatch.group(1)!.toLowerCase();
      rest = rest.substring(axisMatch.end);
    }
    final tagMatch = RegExp(r'^([\w*-]+)').firstMatch(rest);
    if (tagMatch == null) return const [];
    final tag = tagMatch.group(1)!.toLowerCase();
    final predicates = _bracketGroups(rest.substring(tagMatch.end));
    bool tagOk(dom.Element el) => tag == '*' || el.localName == tag;

    // 上下文组：每组内部独立算 position/last/[N]
    final groups = <List<dom.Element>>[];
    if (axis != null) {
      final contexts =
          descendant ? [root, ...root.querySelectorAll('*')] : [root];
      for (final ctx in contexts) {
        groups.add(_axisPool(ctx, axis).where(tagOk).toList());
      }
    } else if (descendant) {
      // //tag = descendant-or-self::node()/child::tag，按父分组
      final byParent = <dom.Element?, List<dom.Element>>{};
      for (final el in root.querySelectorAll('*').where(tagOk)) {
        byParent.putIfAbsent(el.parent, () => []).add(el);
      }
      groups.addAll(byParent.values);
    } else {
      groups.add(root.children.where(tagOk).toList());
    }

    final out = <dom.Element>[];
    for (final group in groups) {
      var pool = group;
      for (final pred in predicates) {
        pool = _applyPredicate(pool, pred.trim());
        if (pool.isEmpty) break;
      }
      out.addAll(pool);
    }
    return LegadoRule._dedupe(out);
  }

  static List<dom.Element> _axisPool(dom.Element root, String axis) {
    switch (axis) {
      case 'child':
        return root.children.toList();
      case 'descendant':
        return root.querySelectorAll('*').toList();
      case 'descendant-or-self':
        return [root, ...root.querySelectorAll('*')];
      case 'self':
        return [root];
      case 'parent':
        final p = root.parent;
        return p == null ? const [] : [p];
      case 'ancestor':
        final out = <dom.Element>[];
        var p = root.parent;
        while (p != null) {
          out.add(p);
          p = p.parent;
        }
        return out;
      case 'ancestor-or-self':
        return [root, ..._axisPool(root, 'ancestor')];
      case 'following-sibling':
        final parent = root.parent;
        if (parent == null) return const [];
        final sibs = parent.children;
        final i = sibs.indexOf(root);
        return i < 0 ? const [] : sibs.sublist(i + 1);
      case 'preceding-sibling':
        final parent = root.parent;
        if (parent == null) return const [];
        final sibs = parent.children;
        final i = sibs.indexOf(root);
        // 轴序：最近的在前，[1] 是紧挨着的前一个兄弟
        return i <= 0 ? const [] : sibs.sublist(0, i).reversed.toList();
      case 'following':
      case 'preceding':
        var doc = root;
        while (doc.parent != null) {
          doc = doc.parent!;
        }
        final all = [doc, ...doc.querySelectorAll('*')];
        final i = all.indexOf(root);
        if (i < 0) return const [];
        if (axis == 'following') {
          final desc = root.querySelectorAll('*').toSet();
          return all.sublist(i + 1).where((e) => !desc.contains(e)).toList();
        }
        final anc = _axisPool(root, 'ancestor').toSet();
        return all.sublist(0, i).where((e) => !anc.contains(e)).toList();
      default:
        return const [];
    }
  }

  /// [..][..] 谓词组（嵌套括号按深度切）。
  static List<String> _bracketGroups(String s) {
    final out = <String>[];
    var i = 0;
    while (i < s.length) {
      if (s[i] != '[') {
        i++;
        continue;
      }
      var depth = 0;
      var quote = '';
      final start = i;
      while (i < s.length) {
        final c = s[i];
        if (quote.isNotEmpty) {
          if (c == quote) quote = '';
        } else if (c == '"' || c == "'") {
          quote = c;
        } else if (c == '[') {
          depth++;
        } else if (c == ']') {
          depth--;
          if (depth == 0) break;
        }
        i++;
      }
      if (i >= s.length) break;
      out.add(s.substring(start + 1, i));
      i++;
    }
    return out;
  }

  static List<dom.Element> _applyPredicate(
    List<dom.Element> pool,
    String p,
  ) {
    final pos = int.tryParse(p);
    if (pos != null) {
      final i = pos < 0 ? pool.length + pos : pos - 1;
      return i >= 0 && i < pool.length ? [pool[i]] : const [];
    }
    return [
      for (var i = 0; i < pool.length; i++)
        if (_xpathPredicate(pool[i], p, i + 1, pool.length)) pool[i],
    ];
  }

  static bool _xpathPredicate(
    dom.Element el,
    String p,
    int position,
    int total,
  ) {
    final s = p.trim();
    for (final op in [' or ', ' and ']) {
      final parts = _splitPredicateOp(s, op);
      if (parts.length > 1) {
        return op == ' or '
            ? parts.any((e) => _xpathPredicate(el, e, position, total))
            : parts.every((e) => _xpathPredicate(el, e, position, total));
      }
    }
    if (s.startsWith('not(') && s.endsWith(')')) {
      return !_xpathPredicate(
        el,
        s.substring(4, s.length - 1),
        position,
        total,
      );
    }
    // position()/last() 算术比较：position() < last()-1 等
    if (s.contains('position()') || s.contains('last()')) {
      final m = RegExp(r'^(.+?)(<=|>=|!=|=|<|>)(.+)$').firstMatch(s);
      if (m != null) {
        final a = _arith(m.group(1)!, position, total);
        final b = _arith(m.group(3)!, position, total);
        if (a != null && b != null) {
          return switch (m.group(2)) {
            '<' => a < b,
            '<=' => a <= b,
            '>' => a > b,
            '>=' => a >= b,
            '!=' => a != b,
            _ => a == b,
          };
        }
      }
      final v = _arith(s, position, total);
      if (v != null) return position == v;
      return false;
    }
    var m = RegExp(
      r'''^contains\(@([\w-]+)\s*,\s*(?:"([^"]*)"|'([^']*)')\)$''',
    ).firstMatch(s);
    if (m != null) {
      return (el.attributes[m.group(1)] ?? '')
          .contains(m.group(2) ?? m.group(3) ?? '');
    }
    m = RegExp(
      r'''^starts-with\(@([\w-]+)\s*,\s*(?:"([^"]*)"|'([^']*)')\)$''',
    ).firstMatch(s);
    if (m != null) {
      return (el.attributes[m.group(1)] ?? '')
          .startsWith(m.group(2) ?? m.group(3) ?? '');
    }
    m = RegExp(
      r'''^contains\((?:text\(\)|\.|normalize-space\(\.?\))\s*,\s*(?:"([^"]*)"|'([^']*)')\)$''',
    ).firstMatch(s);
    if (m != null) {
      return LegadoRule._elementText(el)
          .contains(m.group(1) ?? m.group(2) ?? '');
    }
    m = RegExp(r'''^@([\w-]+)\s*(!=|=)\s*(?:"([^"]*)"|'([^']*)')$''')
        .firstMatch(s);
    if (m != null) {
      final eq = el.attributes[m.group(1)] == (m.group(3) ?? m.group(4));
      return m.group(2) == '!=' ? !eq : eq;
    }
    m = RegExp(r'^@([\w-]+)$').firstMatch(s);
    if (m != null) return el.attributes.containsKey(m.group(1));
    m = RegExp(
      r'''^(?:text\(\)|\.|normalize-space\((?:text\(\)|\.)\))\s*(!=|=)\s*(?:"([^"]*)"|'([^']*)')$''',
    ).firstMatch(s);
    if (m != null) {
      final want = (m.group(2) ?? m.group(3) ?? '').trim();
      final eq = LegadoRule._ownText(el) == want ||
          LegadoRule._elementText(el) == want;
      return m.group(1) == '!=' ? !eq : eq;
    }
    // 子元素存在性：[img] [a[@href]] [./a]
    final childStep = s.startsWith('./') ? s.substring(2) : s;
    if (RegExp(r'^[\w*-]+(\[.*\])?$', dotAll: true).hasMatch(childStep)) {
      return _xpathStep(el, childStep, false).isNotEmpty;
    }
    return false;
  }

  static List<String> _splitPredicateOp(String s, String op) {
    final out = <String>[];
    var depth = 0;
    var quote = '';
    var start = 0;
    var i = 0;
    while (i < s.length) {
      final c = s[i];
      if (quote.isNotEmpty) {
        if (c == quote) quote = '';
      } else if (c == '"' || c == "'") {
        quote = c;
      } else if (c == '(' || c == '[') {
        depth++;
      } else if (c == ')' || c == ']') {
        depth--;
      } else if (depth == 0 && s.startsWith(op, i)) {
        out.add(s.substring(start, i));
        i += op.length;
        start = i;
        continue;
      }
      i++;
    }
    if (out.isEmpty) return [s];
    out.add(s.substring(start));
    return out;
  }

  /// position()/last()/数字的四则小表达式求值，非法返回 null。
  static double? _arith(String expr, int position, int total) {
    final s = expr
        .replaceAll('position()', '$position')
        .replaceAll('last()', '$total')
        .trim();
    if (!RegExp(r'^[\d\s+\-*/().]+$').hasMatch(s)) return null;
    var i = 0;
    late final double? Function() parseExpr;
    double? parseFactor() {
      while (i < s.length && s[i] == ' ') {
        i++;
      }
      if (i >= s.length) return null;
      if (s[i] == '(') {
        i++;
        final v = parseExpr();
        while (i < s.length && s[i] == ' ') {
          i++;
        }
        if (i >= s.length || s[i] != ')') return null;
        i++;
        return v;
      }
      if (s[i] == '-') {
        i++;
        final v = parseFactor();
        return v == null ? null : -v;
      }
      final m = RegExp(r'^\d+(\.\d+)?').firstMatch(s.substring(i));
      if (m == null) return null;
      i += m.group(0)!.length;
      return double.parse(m.group(0)!);
    }

    double? parseTerm() {
      var v = parseFactor();
      if (v == null) return null;
      while (i < s.length) {
        while (i < s.length && s[i] == ' ') {
          i++;
        }
        if (i >= s.length || (s[i] != '*' && s[i] != '/')) break;
        final op = s[i++];
        final r = parseFactor();
        if (r == null) return null;
        v = op == '*' ? v! * r : v! / r;
      }
      return v;
    }

    parseExpr = () {
      var v = parseTerm();
      if (v == null) return null;
      while (i < s.length) {
        while (i < s.length && s[i] == ' ') {
          i++;
        }
        if (i >= s.length || (s[i] != '+' && s[i] != '-')) break;
        final op = s[i++];
        final r = parseTerm();
        if (r == null) return null;
        v = op == '+' ? v! + r : v! - r;
      }
      return v;
    };

    final v = parseExpr();
    while (i < s.length && s[i] == ' ') {
      i++;
    }
    return i == s.length ? v : null;
  }

  // ===== JSONPath 子集 =====

  static Object? evalJsonPath(Object? content, String seg, bool wantList) {
    final json = LegadoRule._asJson(content) ?? content;
    final values = _jsonPath(json, seg.trim());
    if (wantList) return values;
    return values.isEmpty ? '' : values.first;
  }

  static Object? _jsonField(Object? json, String field) {
    Object? cur = json;
    for (final part in field.split('.')) {
      if (cur is Map) {
        cur = cur[part];
      } else if (cur is List) {
        final i = int.tryParse(part);
        if (i == null) return null;
        final idx = i < 0 ? cur.length + i : i;
        if (idx < 0 || idx >= cur.length) return null;
        cur = cur[idx];
      } else {
        return null;
      }
    }
    return cur;
  }

  static List<Object?> _jsonPath(Object? root, String expr) {
    var e = expr;
    if (e.startsWith(r'$')) e = e.substring(1);
    var current = <Object?>[root];
    var i = 0;
    while (i < e.length) {
      if (e.startsWith('..', i)) {
        // 递归下降 ..field / ..*（全部后代值）/ ..['field']
        i += 2;
        String? field;
        var all = false;
        if (i < e.length && e[i] == '*') {
          all = true;
          i++;
        } else if (i < e.length && e[i] == '[') {
          final end = e.indexOf(']', i);
          if (end < 0) break;
          var body = e.substring(i + 1, end).trim();
          if (body.length >= 2 &&
              (body.startsWith("'") || body.startsWith('"'))) {
            body = body.substring(1, body.length - 1);
          }
          field = body;
          i = end + 1;
        } else {
          final m = RegExp(r'^[\w-]+').firstMatch(e.substring(i));
          if (m == null) break;
          field = m.group(0)!;
          i += field.length;
        }
        final next = <Object?>[];
        void walk(Object? v) {
          if (v is Map) {
            if (all) {
              next.addAll(v.values);
            } else if (v.containsKey(field)) {
              next.add(v[field]);
            }
            v.values.forEach(walk);
          } else if (v is List) {
            if (all) next.addAll(v);
            v.forEach(walk);
          }
        }

        current.forEach(walk);
        current = next;
      } else if (e[i] == '.') {
        i++;
        if (i < e.length && e[i] == '*') {
          i++;
          current = [
            for (final v in current)
              if (v is Map) ...v.values else if (v is List) ...v,
          ];
          continue;
        }
        final m = RegExp(r'^[\w-]+').firstMatch(e.substring(i));
        if (m == null) break;
        final field = m.group(0)!;
        i += field.length;
        current = [
          for (final v in current)
            if (v is Map && v.containsKey(field))
              v[field]
            else if (v is List)
              for (final item in v)
                if (item is Map && item.containsKey(field)) item[field],
        ];
      } else if (e[i] == '[') {
        final end = e.indexOf(']', i);
        if (end < 0) break;
        final body = e.substring(i + 1, end).trim();
        i = end + 1;
        if (body == '*') {
          current = [
            for (final v in current)
              if (v is List) ...v else if (v is Map) ...v.values,
          ];
        } else if (body.startsWith('?')) {
          current = _jsonFilter(current, body);
        } else if (body.contains(':') &&
            !body.startsWith("'") &&
            !body.startsWith('"')) {
          // 切片 [a:b] / [a:b:step]（负数从尾算）
          current = _jsonSlice(current, body);
        } else if (body.contains(',')) {
          // 并集 [0,2] / ['a','b']
          final next = <Object?>[];
          for (final part in body.split(',')) {
            final t = part.trim();
            if (t.startsWith("'") || t.startsWith('"')) {
              final field = t.substring(1, t.length - 1);
              next.addAll([
                for (final v in current)
                  if (v is Map && v.containsKey(field)) v[field],
              ]);
            } else {
              final idx = int.tryParse(t);
              if (idx != null) next.addAll(_jsonIndex(current, idx));
            }
          }
          current = next;
        } else if (body.startsWith("'") || body.startsWith('"')) {
          final field = body.substring(1, body.length - 1);
          current = [
            for (final v in current)
              if (v is Map && v.containsKey(field)) v[field],
          ];
        } else {
          final idx = int.tryParse(body);
          current = idx == null ? const [] : _jsonIndex(current, idx);
        }
      } else {
        break;
      }
      if (current.isEmpty) break;
    }
    return current.where((v) => v != null).toList();
  }

  static List<Object?> _jsonIndex(List<Object?> current, int idx) {
    return [
      for (final v in current)
        if (v is List)
          if ((idx < 0 ? v.length + idx : idx) >= 0 &&
              (idx < 0 ? v.length + idx : idx) < v.length)
            v[idx < 0 ? v.length + idx : idx],
    ];
  }

  static List<Object?> _jsonSlice(List<Object?> current, String body) {
    final parts = body.split(':');
    int? num(String t) => t.trim().isEmpty ? null : int.tryParse(t.trim());
    final start = parts.isNotEmpty ? num(parts[0]) : null;
    final end = parts.length > 1 ? num(parts[1]) : null;
    var step = parts.length > 2 ? num(parts[2]) ?? 1 : 1;
    if (step == 0) step = 1;
    final out = <Object?>[];
    for (final v in current) {
      if (v is! List) continue;
      final len = v.length;
      int norm(int? n, int fallback) {
        if (n == null) return fallback;
        final x = n < 0 ? len + n : n;
        return x.clamp(0, len);
      }

      if (step > 0) {
        for (var i = norm(start, 0); i < norm(end, len); i += step) {
          out.add(v[i]);
        }
      } else {
        final from = start == null
            ? len - 1
            : (start < 0 ? len + start : start).clamp(-1, len - 1);
        final to = end == null
            ? -1
            : (end < 0 ? len + end : end).clamp(-1, len - 1);
        for (var i = from; i > to; i += step) {
          out.add(v[i]);
        }
      }
    }
    return out;
  }

  static List<Object?> _jsonFilter(List<Object?> current, String body) {
    // [?(@.a.b op 'v')]：== != > < >= <= =~（正则）与存在性
    final m = RegExp(
      r"^\(\s*@((?:\.[\w-]+|\['[^']+'\]|\[" + '"' + r'[^"]+"\])+)'
      r'\s*(?:(==|!=|>=|<=|>|<|=~)\s*'
      r'''(?:"([^"]*)"|'([^']*)'|(-?[\d.]+)))?\s*\)$''',
    ).firstMatch(body.substring(1));
    if (m == null) return const [];
    final path = m.group(1)!;
    final op = m.group(2);
    final expected = m.group(3) ?? m.group(4) ?? m.group(5);
    Object? actualOf(Object? item) {
      var cur = item;
      final segRe =
          RegExp(r"\.([\w-]+)|\['([^']+)'\]|\[" + '"' + r'([^"]+)"\]');
      for (final seg in segRe.allMatches(path)) {
        final field = seg.group(1) ?? seg.group(2) ?? seg.group(3)!;
        if (cur is Map) {
          cur = cur[field];
        } else {
          return null;
        }
      }
      return cur;
    }

    bool hit(Object? actual) {
      if (op == null) {
        return actual != null && actual != false && actual != '';
      }
      if (actual == null) return op == '!=';
      if (op == '=~') {
        try {
          return RegExp(expected ?? '').hasMatch(actual.toString());
        } catch (_) {
          return false;
        }
      }
      final aNum =
          actual is num ? actual.toDouble() : double.tryParse('$actual');
      final eNum = double.tryParse(expected ?? '');
      if (aNum != null && eNum != null) {
        return switch (op) {
          '==' => aNum == eNum,
          '!=' => aNum != eNum,
          '>' => aNum > eNum,
          '<' => aNum < eNum,
          '>=' => aNum >= eNum,
          '<=' => aNum <= eNum,
          _ => false,
        };
      }
      final a = actual.toString();
      final e = expected ?? '';
      return switch (op) {
        '==' => a == e,
        '!=' => a != e,
        '>' => a.compareTo(e) > 0,
        '<' => a.compareTo(e) < 0,
        '>=' => a.compareTo(e) >= 0,
        '<=' => a.compareTo(e) <= 0,
        _ => false,
      };
    }

    final out = <Object?>[];
    for (final v in current) {
      final items = v is List ? v : [v];
      for (final item in items) {
        if (item is Map && hit(actualOf(item))) out.add(item);
      }
    }
    return out;
  }
}
