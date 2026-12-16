import 'package:ds_player/services/book/legado_js.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_rule.dart';
import 'package:ds_player/services/book/legado_state_store.dart';
import 'package:ds_player/utils/json_utils.dart';

/// 书源登录（Pro 0.0.46，参考阅读R做法、自己写）：
/// - loginUi：源作者声明的登录表单（账号/密码/按钮），
///   填的值存 loginInfo（按源落盘，JS 里
///   source.getLoginInfoMap() 取）。
/// - loginUrl 两种形态：JS（含 function login()，点登录
///   直接跑脚本，脚本自己发请求、putLoginHeader 存登录头）；
///   网页地址（开 WebView 让用户在站内登录，回来取 cookie
///   存进 cookie 罐，之后普通请求自动带）。
/// - loginCheckJs：登录后/检查时跑一遍，抛错或返回 false
///   判未登录，其余判已登录。
/// - 验证码：loginUi 里名为验证码的字段或脚本里
///   java.getVerificationCode(图片地址)，登录页出图让用户填，
///   值存 vars，脚本 getVerificationCode() 取得到。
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
      for (final e in parsed.entries) e.key.toString(): e.value?.toString() ?? '',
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

  /// 是否已有登录态（登录头 / 站点 cookie / 登录成功标记）。
  static bool hasLoginState(LegadoSource source) {
    final vars = LegadoStateStore.varsFor(source.key);
    if ((vars['__loginHeader'] ?? '').isNotEmpty) return true;
    if (vars['__loggedIn'] == '1') return true;
    return LegadoStateStore.cookieForUrl(
      source.key,
      source.url,
      jarEnabled: true,
    ).isNotEmpty;
  }

  /// 跑 loginUrl 的 JS 登录脚本（function login() 形态补调用）。
  static Future<void> runLoginJs(LegadoSource source) async {
    var js = source.loginUrl.trim();
    js = js
        .replaceFirst(RegExp(r'^@js:', caseSensitive: false), '')
        .replaceFirst(RegExp(r'^<js>', caseSensitive: false), '')
        .replaceFirst(RegExp(r'</js>$', caseSensitive: false), '');
    if (RegExp(r'function\s+login\s*\(').hasMatch(js) &&
        !RegExp(r'(^|[;\n}])\s*login\s*\(\s*\)').hasMatch(js)) {
      js = '$js\nlogin();';
    }
    await _eval(source, js);
    LegadoStateStore.varsFor(source.key)['__loggedIn'] = '1';
    LegadoStateStore.flush();
  }

  /// 跑 loginCheckJs 判登录态；没写检查脚本时按已有登录态判。
  /// 返回 null = 源没写检查脚本、无法确证（只看本地状态）。
  static Future<bool?> checkLogin(LegadoSource source) async {
    final js = source.loginCheckJs.trim();
    if (js.isEmpty) return null;
    try {
      final result = await _eval(source, _stripJsTag(js));
      final ok = result != false &&
          result?.toString().toLowerCase() != 'false';
      LegadoStateStore.varsFor(source.key)['__loggedIn'] = ok ? '1' : '';
      LegadoStateStore.flush();
      return ok;
    } catch (_) {
      LegadoStateStore.varsFor(source.key)['__loggedIn'] = '';
      LegadoStateStore.flush();
      return false;
    }
  }

  /// 浏览器登录回来：WebView cookie 存进罐（显式 cookie，
  /// enabledCookieJar 关着的源普通请求也带），标已登录。
  static void saveWebCookies(
    LegadoSource source,
    String url,
    String cookie,
  ) {
    if (cookie.trim().isEmpty) return;
    LegadoStateStore.setCookie(source.key, url, cookie);
    LegadoStateStore.varsFor(source.key)['__loggedIn'] = '1';
    LegadoStateStore.flush();
  }

  /// 退出登录：清登录头、站点 cookie 与标记，账号密码保留
  /// （下次登录不用重填，要清在表单里删）。
  static void logout(LegadoSource source) {
    final vars = LegadoStateStore.varsFor(source.key);
    vars['__loginHeader'] = '';
    vars['__loggedIn'] = '';
    LegadoStateStore.removeCookie(source.key);
    LegadoStateStore.flush();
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
    )..jsEval = LegadoJs.evaluator(source: source, content: '');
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
