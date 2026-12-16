import 'package:ds_player/services/book/legado_js.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_rule.dart';
import 'package:ds_player/services/book/legado_state_store.dart';
import 'package:ds_player/services/book/legado_webview.dart';
import 'package:ds_player/utils/json_utils.dart';

/// 书源登录（Pro 0.0.46，参考阅读R做法、自己写）：
/// - loginUi：源作者声明的登录表单（账号/密码/按钮），
///   填的值存 loginInfo（按源落盘，JS 里
///   source.getLoginInfoMap() 取）。
/// - loginUrl 两种形态：JS（含 function login()，点登录
///   直接跑脚本，脚本自己发请求、putLoginHeader 存登录头）；
///   网页地址（开 WebView 让用户在站内登录，回来取 cookie
///   存进 cookie 罐，之后普通请求自动带）。
/// - loginCheckJs：登录后/检查时跑一遍，只认明确真值
///   （true/1/'true' 等），抛错/假值/空/错误页文本判未登录。
///
/// 登录假阳性修复（审计严重项）：以前 JS 脚本不抛错就标
/// 已登录（密码错脚本自己吞错也算成功）、浏览器页一打开
/// 收到任意访客 cookie 就标已登录、退出只清罐不清全局
/// WebView cookie 下次回收复活。现在 JS 登录必须有证据
/// （登录头/cookie 相对跑前新增或变化、或脚本明确返回
/// 真值、或 loginCheckJs 通过）；浏览器登录只认相对打开
/// 前基线变化的 cookie 且点完成才标；退出连全局库一起清。
abstract final class LegadoLoginService {
  /// loginUi 解析成字段表（容错：json5 写法、缺字段跳过）。
  static List<LegadoLoginField> parseLoginUi(String raw) {
    final parsed = JsonUtils.parse(raw.trim());
    if (parsed is! List) return const [];
    final out = <LegadoLoginField>[];
    for (final item in parsed) {
      if (item is! Map) continue;
      final name = item['name']?.toString() ?? '';
      if (name.isEmpty) continue;
      out.add(LegadoLoginField(
        name: name,
        type: item['type']?.toString() ?? 'text',
        action: item['action']?.toString() ?? '',
      ));
    }
    return out;
  }

  /// loginUrl 是不是 JS 形态（不是 http 地址就是脚本）。
  static bool loginUrlIsJs(LegadoSource source) {
    final url = source.loginUrl.trim();
    if (url.isEmpty) return false;
    return !url.startsWith('http://') && !url.startsWith('https://');
  }

  /// 浏览器登录地址：loginUrl 是网页用它，否则用源站首页。
  static String webLoginUrl(LegadoSource source) =>
      loginUrlIsJs(source) ? source.url : source.loginUrl.trim();

  /// 已存的登录信息（账号密码等，表单回填用）。
  static Map<String, String> loginInfo(LegadoSource source) {
    final raw = LegadoStateStore.varsFor(source.key)['__loginInfo'] ?? '';
    final parsed = JsonUtils.parse(raw);
    if (parsed is! Map) return {};
    return {
      for (final e in parsed.entries)
        e.key.toString(): e.value?.toString() ?? '',
    };
  }

  static void saveLoginInfo(
    LegadoSource source,
    Map<String, String> info,
  ) {
    final vars = LegadoStateStore.varsFor(source.key);
    vars['__loginInfo'] = JsonUtils.encode(info);
    // 验证码单独存一份，脚本 java.getVerificationCode() 直接取
    for (final e in info.entries) {
      if (e.key.contains('验证码')) vars['__verificationCode'] = e.value;
    }
    LegadoStateStore.flush();
  }

  /// 是否已有登录态：只认明确标记/登录头。罐里有任意
  /// cookie 不算（访客 cookie 打开站点就有，以前误报
  /// 已登录）；旧版浏览器登录存过标记，不受影响。
  static bool hasLoginState(LegadoSource source) {
    final vars = LegadoStateStore.varsFor(source.key);
    if ((vars['__loginHeader'] ?? '').isNotEmpty) return true;
    return vars['__loggedIn'] == '1';
  }

  /// 脚本返回值是不是明确真值（登录/检查共用，单测覆盖）。
  static bool isTruthyResult(Object? result) {
    if (result == true) return true;
    if (result is num) return result != 0;
    if (result is String) {
      final s = result.trim().toLowerCase();
      return s == 'true' || s == '1' || s == 'ok' || s == 'success';
    }
    if (result is Map) {
      // {code:200} / {success:true} 形态；明确失败标记
      // 优先，{code:200, success:false} 不算成功
      if (result['success'] == false) return false;
      if (result['success'] == true) return true;
      final code = result['code'];
      if (code is num && code >= 200 && code < 300) {
        return !_looksLikeErrorText(
          '${result['msg'] ?? ''} ${result['message'] ?? ''} '
          '${result['error'] ?? ''}',
        );
      }
    }
    return false;
  }

  /// loginCheckJs 结果判定：明确真值算；返回页面文本的
  /// 脚本（取到用户名/个人页 HTML）文本非空且不带登录
  /// 表单标记才算，登录页 HTML/错误提示不算。
  /// 错误/未登录文本判定（登录脚本返回的提示、检查脚本
  /// 取到的页面文本共用）：命中即不是登录成功证据。
  static bool _looksLikeErrorText(String raw) {
    final s = raw.trim().toLowerCase();
    if (s.isEmpty) return false;
    const markers = [
      '请登录', '请先登录', '未登录', '登录失败', '密码错误',
      '密码不正确', '账号不存在', '用户不存在', '验证码错误',
      '验证码不正确', '登录过期', '会话过期', '无权访问',
      '没有权限', '操作失败', '请求失败', 'login required',
      'login failed', 'incorrect password', 'invalid password',
      'invalid credentials', 'unauthorized', 'access denied',
      'not logged in', 'session expired',
    ];
    return markers.any(s.contains);
  }

  static bool _checkOk(Object? result) {
    if (isTruthyResult(result)) return true;
    if (result is String) {
      final s = result.trim();
      if (s.isEmpty || s == '0' || s.toLowerCase() == 'false') {
        return false;
      }
      final lower = s.toLowerCase();
      final loginPage = lower.contains('type="password"') ||
          lower.contains("type='password'") ||
          _looksLikeErrorText(s);
      if (loginPage) return false;
      // 长 HTML 不是确证：个人页与错误页/首页都长这样，
      // 以前任意非登录页文本都算已登录（假阳性）。只认
      // 短文本（用户名/昵称类）或带明确退出/个人中心
      // 标记的页面
      if (s.length <= 64 && !s.contains('<')) return true;
      return lower.contains('退出登录') ||
          lower.contains('个人中心') ||
          lower.contains('我的书架') ||
          lower.contains('logout') ||
          lower.contains('sign out');
    }
    if (result is Map && result.isNotEmpty) {
      // 任意非空 Map 不算（{error:...}/{msg:密码错误}
      // 以前都判已登录）：只认成功码/成功标记/用户字段
      if (result['success'] == false) return false;
      final code = result['code'];
      if (code is num) return code >= 200 && code < 300;
      if (_looksLikeErrorText(
        '${result['msg'] ?? ''} ${result['message'] ?? ''} '
        '${result['error'] ?? ''}',
      )) {
        return false;
      }
      return result.containsKey('username') ||
          result.containsKey('userName') ||
          result.containsKey('nickname') ||
          result.containsKey('uid') ||
          result.containsKey('userId');
    }
    return false;
  }

  /// 登录证据快照：登录头 + cookie 名集合。只认登录头
  /// 变化或新增 cookie 名，存量 cookie 值轮换不算——
  /// 登录失败站点也常轮换访客 session（审计假阳性）。
  static ({String header, Set<String> cookieNames}) _loginSnapshot(
    LegadoSource source,
  ) {
    final vars = LegadoStateStore.varsFor(source.key);
    final names = <String>{};
    void absorb(String cookie) {
      for (final pair in cookie.split(';')) {
        final i = pair.indexOf('=');
        if (i > 0) names.add(pair.substring(0, i).trim());
      }
    }

    absorb(vars['__cookie'] ?? '');
    for (final cookie
        in LegadoStateStore.cookiesSnapshot(source.key).values) {
      absorb(cookie);
    }
    return (header: vars['__loginHeader'] ?? '', cookieNames: names);
  }

  /// 跑 loginUrl 的 JS 登录脚本（function login() 形态补调用）。
  /// 返回是否有登录证据：脚本明确真值、登录头/cookie 相对
  /// 跑前变化、或 loginCheckJs 通过，三者居一才标已登录；
  /// 都没有清标记返回 false（调用方如实提示，不假装成功）。
  static Future<bool> runLoginJs(LegadoSource source) async {
    final before = _loginSnapshot(source);
    final result = await _eval(source, _loginScript(source.loginUrl));
    // 脚本明确返回错误文本：直接判失败，不看 cookie 变化
    final errorText =
        result is String && _looksLikeErrorText(result);
    final after = _loginSnapshot(source);
    var ok = !errorText &&
        (isTruthyResult(result) ||
            (after.header.isNotEmpty && after.header != before.header) ||
            after.cookieNames.difference(before.cookieNames).isNotEmpty);
    if (source.loginCheckJs.trim().isNotEmpty) {
      // 源写了检查脚本就以它为准：cookie 新增/轮换只是
      // 访客态时检查会拦下，不再绕过检查标已登录
      ok = await checkLogin(source) ?? false;
      return ok;
    }
    final vars = LegadoStateStore.varsFor(source.key);
    vars['__loggedIn'] = ok ? '1' : '';
    await LegadoStateStore.flushAsync();
    return ok;
  }

  /// 跑 loginUi 按钮 action 的 JS（发验证码/注册跳转等）：
  /// 不是登录动作，绝不标已登录（以前借 runLoginJs 跑，
  /// 点发验证码就显示已登录）。
  static Future<void> runActionJs(LegadoSource source, String action) async {
    await _eval(source, _loginScript(action, callLogin: false));
  }

  static String _loginScript(String raw, {bool callLogin = true}) {
    var js = raw.trim();
    js = js
        .replaceFirst(RegExp(r'^@js:', caseSensitive: false), '')
        .replaceFirst(RegExp(r'^<js>', caseSensitive: false), '')
        .replaceFirst(RegExp(r'</js>$', caseSensitive: false), '');
    if (callLogin &&
        RegExp(r'function\s+login\s*\(').hasMatch(js) &&
        !RegExp(r'(^|[;\n}])\s*login\s*\(\s*\)').hasMatch(js)) {
      js = '$js\nlogin();';
    }
    return js;
  }

  /// 跑 loginCheckJs 判登录态；没写检查脚本时返回 null
  /// （无法确证，只看本地状态）。只认明确真值：脚本返回
  /// 错误页 HTML/空串/false 都判未登录，不再「不抛错就算」。
  static Future<bool?> checkLogin(LegadoSource source) async {
    final js = source.loginCheckJs.trim();
    if (js.isEmpty) return null;
    try {
      final result = await _eval(source, _stripJsTag(js));
      final ok = _checkOk(result);
      LegadoStateStore.varsFor(source.key)['__loggedIn'] = ok ? '1' : '';
      await LegadoStateStore.flushAsync();
      return ok;
    } catch (_) {
      LegadoStateStore.varsFor(source.key)['__loggedIn'] = '';
      await LegadoStateStore.flushAsync();
      return false;
    }
  }

  /// 浏览器登录完成：只存相对打开前基线新增/变化的
  /// cookie（[baseline] 为打开页前全局库该 host 存量），
  /// 有变化才标已登录；打开页面收到的访客 cookie 与基线
  /// 相同不算登录。返回是否标了已登录。
  /// 地址 host 是否属于这个源（源站/登录页同域或子域）：
  /// 登录跳转到陌生域名（广告/统计/第三方）收到的访客
  /// cookie 不能标成本源已登录（审计假阳性）。
  static bool _hostBelongsToSource(LegadoSource source, String url) {
    final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
    if (host.isEmpty) return false;
    bool related(String other) =>
        other.isNotEmpty &&
        (host == other ||
            host.endsWith('.$other') ||
            other.endsWith('.$host'));
    if (related(Uri.tryParse(source.url)?.host.toLowerCase() ?? '')) {
      return true;
    }
    final login = source.loginUrl.trim();
    if (login.startsWith('http')) {
      return related(Uri.tryParse(login)?.host.toLowerCase() ?? '');
    }
    return false;
  }

  static bool saveWebCookies(
    LegadoSource source,
    String url,
    String cookie, {
    Map<String, String> baseline = const {},
    bool baselineKnown = true,
  }) {
    if (cookie.trim().isEmpty) return false;
    if (!_hostBelongsToSource(source, url)) return false;
    // 基线没取到（快照失败）时分不清访客 cookie 与登录
    // cookie，不标已登录也不整份存入
    if (!baselineKnown) return false;
    final current = <String, String>{};
    for (final pair in cookie.split(';')) {
      final i = pair.indexOf('=');
      if (i > 0) {
        current[pair.substring(0, i).trim()] =
            pair.substring(i + 1).trim();
      }
    }
    final changed = <String, String>{
      for (final e in current.entries)
        if (baseline[e.key] != e.value && e.value.isNotEmpty)
          e.key: e.value,
    };
    if (changed.isEmpty) return false;
    LegadoStateStore.absorbWebViewCookies(
      source.key,
      url,
      baseline,
      current,
      explicit: true,
    );
    LegadoStateStore.varsFor(source.key)['__loggedIn'] = '1';
    LegadoStateStore.flush();
    return true;
  }

  /// 退出登录：清登录头、站点 cookie 与标记，并清全局
  /// WebView cookie 库里该源各 host 的 cookie（不清下次
  /// 打开浏览器/渲染又回收复活、串给同站其它源）。
  /// 账号密码保留（下次登录不用重填，要清在表单里删）。
  static Future<void> logout(LegadoSource source) async {
    // 只清全局库里值与本源罐一致的 cookie，同 host
    // 其它源的登录态不连坐（审计中等项）
    final owned = LegadoStateStore.cookiePairsByHost(source.key);
    final vars = LegadoStateStore.varsFor(source.key);
    vars['__loginHeader'] = '';
    vars['__loggedIn'] = '';
    LegadoStateStore.removeCookie(source.key);
    await LegadoStateStore.flushAsync();
    await LegadoWebView.clearOwnedCookies(owned);
  }

  /// 脚本里 java.getVerificationCode('图片地址') 的字面量地址，
  /// 登录页据此出验证码图；没有返回空串。
  static String verificationImageUrl(LegadoSource source) {
    final m = RegExp(
      r'''getVerificationCode\(\s*(?:"([^"]+)"|'([^']+)')''',
    ).firstMatch(source.loginUrl);
    final raw = m?.group(1) ?? m?.group(2) ?? '';
    if (raw.isEmpty) return '';
    return Uri.tryParse(source.url)?.resolve(raw).toString() ?? raw;
  }

  static String _stripJsTag(String js) => js
      .replaceFirst(RegExp(r'^@js:', caseSensitive: false), '')
      .replaceFirst(RegExp(r'^<js>', caseSensitive: false), '')
      .replaceFirst(RegExp(r'</js>$', caseSensitive: false), '');

  static Future<Object?> _eval(LegadoSource source, String js) {
    final ctx = RuleContext(
      baseUrl: source.url,
      vars: LegadoStateStore.varsFor(source.key),
    )..jsEval = LegadoJs.evaluator(
        source: source,
        content: '',
        // 登录脚本是用户单点动作，可弹浏览器过验证
        interactive: true,
      );
    return ctx.jsEval!(js, '', ctx);
  }
}

/// loginUi 一项：text/password 输入框，button 按钮（action
/// 是网页地址就开浏览器、是 JS 就跑脚本）。
class LegadoLoginField {
  const LegadoLoginField({
    required this.name,
    required this.type,
    this.action = '',
  });

  final String name;
  final String type;
  final String action;

  bool get isButton => type == 'button';
  bool get isPassword => type == 'password';
}
