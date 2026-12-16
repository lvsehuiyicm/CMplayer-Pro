import 'dart:async' show unawaited;
import 'dart:typed_data' show Uint8List;

import 'package:dio/dio.dart' show Dio, Options, ResponseType;
import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/common/widgets/instant_route.dart';
import 'package:ds_player/pages/book/book_theme.dart';
import 'package:ds_player/services/book/legado_book_service.dart';
import 'package:ds_player/services/book/legado_login_service.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_state_store.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart' as iaw;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';

/// 书源登录页（Pro 0.0.46，参考阅读R做法、自己写）：
/// 源声明了 loginUi 就出表单（账号/密码/验证码/按钮），
/// 点登录跑源的登录脚本；也可以开浏览器在站内登录，
/// 回来自动取 cookie 保存，之后搜书读正文自动带登录态。
class BookSourceLoginPage extends StatefulWidget {
  const BookSourceLoginPage({super.key, required this.source});

  final LegadoSource source;

  @override
  State<BookSourceLoginPage> createState() => _BookSourceLoginPageState();
}

class _BookSourceLoginPageState extends State<BookSourceLoginPage> {
  late final List<LegadoLoginField> _fields;
  final _controllers = <String, TextEditingController>{};
  bool _busy = false;
  Uint8List? _captchaBytes;
  bool _captchaLoading = false;

  LegadoSource get _source => widget.source;
  bool get _loggedIn => LegadoLoginService.hasLoginState(_source);
  String get _captchaUrl =>
      LegadoLoginService.verificationImageUrl(_source);
  bool get _hasCaptchaField =>
      _fields.any((f) => f.name.contains('验证码'));

  @override
  void initState() {
    super.initState();
    _fields = LegadoLoginService.parseLoginUi(_source.loginUi);
    final saved = LegadoLoginService.loginInfo(_source);
    for (final f in _fields) {
      if (!f.isButton) {
        _controllers[f.name] =
            TextEditingController(text: saved[f.name] ?? '');
      }
    }
    if (_captchaUrl.isNotEmpty) unawaited(_loadCaptcha());
  }

  @override
  void dispose() {
    for (final c in _controllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  Map<String, String> _formValues() => {
        for (final e in _controllers.entries) e.key: e.value.text.trim(),
      };

  Future<void> _loadCaptcha() async {
    if (_captchaLoading) return;
    _captchaLoading = true;
    try {
      final url = _captchaUrl;
      // 源 header/登录头/cookie 合并口径（静态 Cookie 不挡罐）
      final headers = await LegadoBookService.downloadHeaders(
        _source,
        url,
        referer: _source.url,
      );
      final resp = await Dio().get<List<int>>(
        url,
        options: Options(
          responseType: ResponseType.bytes,
          connectTimeout: const Duration(seconds: 10),
          receiveTimeout: const Duration(seconds: 15),
          headers: headers,
        ),
      );
      if ((resp.data?.length ?? 0) > 2 * 1024 * 1024) {
        throw '验证码图过大';
      }
      final setCookie = resp.headers['set-cookie'];
      if (setCookie != null && setCookie.isNotEmpty) {
        LegadoStateStore.absorbSetCookie(_source.key, url, setCookie);
      }
      if (mounted && resp.data != null) {
        setState(() => _captchaBytes = Uint8List.fromList(resp.data!));
      }
    } catch (_) {
      if (mounted) SmartDialog.showToast('验证码图加载失败，点图重试');
    } finally {
      _captchaLoading = false;
    }
  }

  Future<void> _login() async {
    if (_busy) return;
    LegadoLoginService.saveLoginInfo(_source, _formValues());
    if (!LegadoLoginService.loginUrlIsJs(_source)) {
      await _webLogin();
      return;
    }
    setState(() => _busy = true);
    try {
      final ok = await LegadoLoginService.runLoginJs(_source);
      if (!mounted) return;
      // 脚本不抛错不算登录成功：要有真值/cookie 变化/
      // 检查通过的证据才报成功（审计假阳性）
      SmartDialog.showToast(
        ok ? '登录成功' : '登录脚本跑完了，但没确证登录上，看账号密码对不对',
      );
      setState(() {});
    } catch (e) {
      if (mounted) SmartDialog.showToast('登录失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _webLogin() async {
    LegadoLoginService.saveLoginInfo(_source, _formValues());
    final done =
        await goInstant<bool>(() => _BookWebLoginPage(source: _source));
    if (!mounted) return;
    if (done == true) {
      final checked = await LegadoLoginService.checkLogin(_source);
      if (!mounted) return;
      SmartDialog.showToast(
        checked == false ? 'cookie 已保存，但检查没通过，可能还没登录上' : '登录状态已保存',
      );
    }
    setState(() {});
  }

  Future<void> _buttonAction(LegadoLoginField field) async {
    final action = field.action.trim();
    if (action.startsWith('http://') || action.startsWith('https://')) {
      await _webLogin();
      return;
    }
    if (action.isEmpty) return;
    LegadoLoginService.saveLoginInfo(_source, _formValues());
    setState(() => _busy = true);
    try {
      // 按钮 action 是 JS（发验证码等）：单独通道跑，
      // 绝不标已登录，跑完刷新验证码图
      await LegadoLoginService.runActionJs(_source, action);
      if (_captchaUrl.isNotEmpty) await _loadCaptcha();
    } catch (e) {
      if (mounted) SmartDialog.showToast('执行失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _check() async {
    setState(() => _busy = true);
    final checked = await LegadoLoginService.checkLogin(_source);
    if (!mounted) return;
    setState(() => _busy = false);
    SmartDialog.showToast(switch (checked) {
      true => '已登录',
      false => '还没登录上',
      null => _loggedIn ? '本地有登录状态（源没写检查脚本）' : '还没登录',
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: BookTheme.scaffoldColor,
      appBar: AppBar(title: Text('${_source.name} · 登录')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          Text(
            _loggedIn ? '当前已有登录状态' : '当前还没登录',
            style: TextStyle(
              fontSize: 13,
              color: _loggedIn ? Colors.green : BookTheme.text3,
            ),
          ),
          const SizedBox(height: 12),
          if (_fields.isEmpty)
            Text(
              '这个源没声明登录表单，点下边浏览器登录，在站内登完点完成即可。',
              style: TextStyle(fontSize: 13, color: BookTheme.text3),
            ),
          for (final f in _fields)
            if (f.isButton)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: OutlinedButton(
                  onPressed: _busy ? null : () => _buttonAction(f),
                  child: Text(f.name),
                ),
              )
            else
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: ClearableTextField(
                  controller: _controllers[f.name],
                  obscureText: f.isPassword,
                  decoration: InputDecoration(
                    labelText: f.name,
                    border: const OutlineInputBorder(),
                  ),
                ),
              ),
          if (_captchaUrl.isNotEmpty) ...[
            Row(
              children: [
                const Text('验证码图（点图换一张）'),
                const SizedBox(width: 12),
                InkWell(
                  onTap: _loadCaptcha,
                  child: _captchaBytes == null
                      ? const SizedBox(
                          width: 110,
                          height: 40,
                          child: Center(child: Text('加载中…')),
                        )
                      : Image.memory(_captchaBytes!, height: 40),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (!_hasCaptchaField)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: ClearableTextField(
                  controller: _controllers.putIfAbsent(
                    '验证码',
                    TextEditingController.new,
                  ),
                  decoration: const InputDecoration(
                    labelText: '验证码',
                    border: OutlineInputBorder(),
                  ),
                ),
              ),
          ],
          FilledButton(
            onPressed: _busy ? null : _login,
            child: Text(_busy ? '正在登录…' : '登录'),
          ),
          const SizedBox(height: 10),
          OutlinedButton(
            onPressed: _busy ? null : _webLogin,
            child: const Text('浏览器登录（在站内登，自动保存）'),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: _busy ? null : _check,
                  child: const Text('检查登录状态'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton(
                  onPressed: _busy
                      ? null
                      : () async {
                          // 退出清全局 WebView cookie，防复活串源
                          await LegadoLoginService.logout(_source);
                          if (!mounted) return;
                          setState(() {});
                          SmartDialog.showToast('已退出登录');
                        },
                  child: const Text('退出登录'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 浏览器登录：在站内页面登录（含验证码/扫码都行），
/// 点完成取当前站 cookie 存进书源 cookie 罐。
class _BookWebLoginPage extends StatefulWidget {
  const _BookWebLoginPage({required this.source});

  final LegadoSource source;

  @override
  State<_BookWebLoginPage> createState() => _BookWebLoginPageState();
}

class _BookWebLoginPageState extends State<_BookWebLoginPage> {
  String _currentUrl = '';
  bool _saving = false;
  // 打开页前全局 cookie 库基线（按 host）：完成时只存
  // 新增/变化的，打开页面收到的访客 cookie 不算登录
  // （审计假阳性：以前每页加载就 harvest 标已登录）
  final _baseline = <String, Map<String, String>>{};
  bool _baselineReady = false;

  @override
  void initState() {
    super.initState();
    unawaited(_captureBaseline());
  }

  /// 取 cookie 现状：失败返回 null 与空库区分——基线
  /// 没取到时不能把访客 cookie 当登录证据（假阳性）
  Future<Map<String, String>?> _cookiesOf(String url) async {
    try {
      final list = await iaw.CookieManager.instance()
          .getCookies(url: iaw.WebUri(url))
          .timeout(const Duration(seconds: 3));
      return {
        for (final c in list)
          if (c.name.isNotEmpty) c.name: c.value.toString(),
      };
    } catch (_) {
      return null;
    }
  }

  Future<void> _captureBaseline() async {
    for (final url in {
      LegadoLoginService.webLoginUrl(widget.source),
      widget.source.url,
    }) {
      final host = Uri.tryParse(url)?.host ?? '';
      if (host.isEmpty || _baseline.containsKey(host)) continue;
      final snapshot = await _cookiesOf(url);
      if (snapshot != null) _baseline[host] = snapshot;
    }
    if (mounted) setState(() => _baselineReady = true);
  }

  Future<bool> _harvest(String url) async {
    if (url.isEmpty) return false;
    final current = await _cookiesOf(url);
    if (current == null || current.isEmpty) return false;
    final host = Uri.tryParse(url)?.host ?? '';
    final cookie =
        current.entries.map((e) => '${e.key}=${e.value}').join('; ');
    return LegadoLoginService.saveWebCookies(
      widget.source,
      url,
      cookie,
      baseline: _baseline[host] ?? const {},
      baselineKnown: _baseline.containsKey(host),
    );
  }

  Future<void> _done() async {
    if (_saving) return;
    _saving = true;
    var changed = await _harvest(_currentUrl);
    changed = await _harvest(widget.source.url) || changed;
    if (!mounted) return;
    if (!changed) {
      SmartDialog.showToast('没检测到新的登录状态，先在站内登录再点完成');
      _saving = false;
      return;
    }
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final url = LegadoLoginService.webLoginUrl(widget.source);
    return Scaffold(
      appBar: AppBar(
        title: Text('${widget.source.name} · 浏览器登录'),
        actions: [
          TextButton(onPressed: _done, child: const Text('完成')),
        ],
      ),
      body: !_baselineReady
          ? const Center(child: CircularProgressIndicator())
          : iaw.InAppWebView(
              initialUrlRequest: iaw.URLRequest(url: iaw.WebUri(url)),
              initialSettings: iaw.InAppWebViewSettings(
                javaScriptEnabled: true,
                domStorageEnabled: true,
                thirdPartyCookiesEnabled: true,
              ),
              onLoadStop: (controller, loadedUrl) {
                _currentUrl = loadedUrl?.toString() ?? _currentUrl;
              },
        onUpdateVisitedHistory: (controller, visitedUrl, isReload) {
          _currentUrl = visitedUrl?.toString() ?? _currentUrl;
        },
      ),
    );
  }
}
