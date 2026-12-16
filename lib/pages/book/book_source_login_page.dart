import 'dart:async' show unawaited;
import 'dart:typed_data' show Uint8List;

import 'package:dio/dio.dart' show Dio, Options, ResponseType;
import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/common/widgets/instant_route.dart';
import 'package:ds_player/pages/book/book_theme.dart';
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
      final cookie = LegadoStateStore.cookieForUrl(
        _source.key,
        url,
        jarEnabled: true,
      );
      final resp = await Dio().get<List<int>>(
        url,
        options: Options(
          responseType: ResponseType.bytes,
          receiveTimeout: const Duration(seconds: 15),
          headers: {
            if (cookie.isNotEmpty) 'Cookie': cookie,
            'Referer': _source.url,
          },
        ),
      );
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
      await LegadoLoginService.runLoginJs(_source);
      final checked = await LegadoLoginService.checkLogin(_source);
      if (!mounted) return;
      SmartDialog.showToast(
        checked == false ? '登录脚本跑完了，但检查没通过，看账号密码对不对' : '登录成功',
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
      // 按钮 action 是 JS：借登录脚本通道跑（getVerificationCode
      // 等垫片都在），跑完刷新验证码图
      await LegadoLoginService.runLoginJs(
        LegadoSource({..._source.raw, 'loginUrl': action}),
      );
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
                      : () {
                          LegadoLoginService.logout(_source);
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

  Future<void> _harvest(String url) async {
    if (url.isEmpty) return;
    try {
      final list =
          await iaw.CookieManager.instance().getCookies(url: iaw.WebUri(url));
      final cookie = list
          .where((c) => c.name.isNotEmpty)
          .map((c) => '${c.name}=${c.value}')
          .join('; ');
      LegadoLoginService.saveWebCookies(widget.source, url, cookie);
    } catch (_) {
      // 取不到 cookie 不拦页面，用户点完成时再试
    }
  }

  Future<void> _done() async {
    if (_saving) return;
    _saving = true;
    await _harvest(_currentUrl);
    await _harvest(widget.source.url);
    if (mounted) Navigator.of(context).pop(true);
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
      body: iaw.InAppWebView(
        initialUrlRequest: iaw.URLRequest(url: iaw.WebUri(url)),
        initialSettings: iaw.InAppWebViewSettings(
          javaScriptEnabled: true,
          domStorageEnabled: true,
          thirdPartyCookiesEnabled: true,
        ),
        onLoadStop: (controller, loadedUrl) {
          _currentUrl = loadedUrl?.toString() ?? _currentUrl;
          unawaited(_harvest(_currentUrl));
        },
        onUpdateVisitedHistory: (controller, visitedUrl, isReload) {
          _currentUrl = visitedUrl?.toString() ?? _currentUrl;
        },
      ),
    );
  }
}
