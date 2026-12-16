import 'dart:async' show unawaited;

import 'package:ds_player/pages/book/book_theme.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_state_store.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart' as iaw;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';

/// 书源可见浏览器页（Pro 0.0.47 大件，自己写）：源脚本
/// startBrowser/startBrowserAwait 打开的真浏览器——过
/// Cloudflare 验证、站内登录、打开视频/外链页都靠它。
/// 加载中自动把 cookie 收进 [LegadoStateStore]（显式 cookie，
/// 后续 ajax/fetch 自动带上）；点完成取当前页渲染后 HTML
/// 返回给脚本，直接返回则返回 null 表示用户取消。
class LegadoBrowserPage extends StatefulWidget {
  const LegadoBrowserPage({
    super.key,
    required this.source,
    required this.url,
    this.title = '',
  });

  final LegadoSource source;
  final String url;
  final String title;

  @override
  State<LegadoBrowserPage> createState() => _LegadoBrowserPageState();
}

class _LegadoBrowserPageState extends State<LegadoBrowserPage> {
  // 与 legado_webview/legado_http 同一 UA（本页不能反向引用
  // services 层的渲染器，免得循环导入，改 UA 时三处一起改）
  static const _ua =
      'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36';

  iaw.InAppWebViewController? _controller;
  String _currentUrl = '';
  bool _loading = true;
  bool _finishing = false;

  LegadoSource get _source => widget.source;

  String get _title {
    if (widget.title.isNotEmpty) return widget.title;
    if (_source.name.isNotEmpty) return _source.name;
    return '浏览器';
  }

  /// 收 cookie 进书源罐（显式存）：当前页与源站都收，
  /// 登录跳转跨子域时登录态不丢。
  Future<void> _harvest(String url) async {
    for (final u in [url, _source.url]) {
      if (!u.startsWith('http')) continue;
      try {
        final list = await iaw.CookieManager.instance()
            .getCookies(url: iaw.WebUri(u))
            .timeout(const Duration(seconds: 3));
        final cookie = list
            .where((c) => c.name.isNotEmpty)
            .map((c) => '${c.name}=${c.value}')
            .join('; ');
        if (cookie.isNotEmpty) {
          LegadoStateStore.setCookie(_source.key, u, cookie);
        }
      } catch (_) {
        // 取不到 cookie 不拦页面，用户点完成时再试
      }
    }
  }

  /// 加载前把罐里 cookie 种进 WebView：之前登录/验证过的
  /// 状态直接带上，不用每次重新过一遍。
  Future<void> _seedAndLoad(iaw.InAppWebViewController controller) async {
    final url = widget.url;
    if (url.startsWith('http')) {
      final cookie = LegadoStateStore.cookieForUrl(
        _source.key,
        url,
        jarEnabled: _source.cookieJar,
      );
      final uri = Uri.tryParse(url);
      if (cookie.isNotEmpty && uri != null && uri.host.isNotEmpty) {
        final manager = iaw.CookieManager.instance();
        for (final pair in cookie.split(';')) {
          final i = pair.indexOf('=');
          if (i <= 0) continue;
          final name = pair.substring(0, i).trim();
          final value = pair.substring(i + 1).trim();
          if (name.isEmpty || value.isEmpty) continue;
          try {
            await manager.setCookie(
              url: iaw.WebUri(url),
              name: name,
              value: value,
              path: '/',
              isSecure: uri.scheme == 'https',
            );
          } catch (_) {
            // 单个 cookie 种不进去不拦打开页面
          }
        }
      }
    }
    try {
      await controller.loadUrl(
        urlRequest: iaw.URLRequest(url: iaw.WebUri(url)),
      );
    } catch (_) {
      if (mounted) {
        setState(() => _loading = false);
        SmartDialog.showToast('这个地址打不开：$url');
      }
    }
  }

  /// 点完成：收 cookie + 取当前页渲染后 HTML 返回给脚本。
  Future<void> _done() async {
    if (_finishing) return;
    _finishing = true;
    await _harvest(_currentUrl);
    var html = '';
    final controller = _controller;
    if (controller != null) {
      try {
        final v = await controller
            .evaluateJavascript(
              source: 'document.documentElement'
                  ' ? document.documentElement.outerHTML : ""',
            )
            .timeout(const Duration(seconds: 5));
        html = _jsString(v);
      } catch (_) {
        // 取不到正文也返回空串，脚本自己判空；
        // cookie 已经收好，过验证的收益不丢
      }
    }
    LegadoStateStore.flush();
    if (mounted) Navigator.of(context).pop(html);
  }

  void _cancel() {
    if (_finishing) return;
    _finishing = true;
    // 直接返回也先收一遍 cookie：用户可能已经过完验证，
    // 只是没点完成，登录态不该白过
    unawaited(_harvest(_currentUrl));
    Navigator.of(context).pop();
  }

  Future<void> _goBackInPage() async {
    final controller = _controller;
    if (controller != null && await controller.canGoBack()) {
      await controller.goBack();
    }
  }

  static String _jsString(Object? v) {
    if (v == null) return '';
    if (v is String) {
      if (v.length >= 2 && v.startsWith('"') && v.endsWith('"')) {
        final parsed = JsonUtils.parse(v);
        if (parsed is String) return parsed;
      }
      return v;
    }
    return v.toString();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // 返回键直接退出并返回 null（用户取消），
      // 页内后退走顶栏后退钮，不跟系统返回抢
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) _cancel();
      },
      child: Scaffold(
        backgroundColor: BookTheme.scaffoldColor,
        appBar: AppBar(
          leading: IconButton(
            tooltip: '返回',
            icon: const Icon(Icons.arrow_back),
            onPressed: _cancel,
          ),
          titleSpacing: 0,
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _title,
                style: const TextStyle(fontSize: 16),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              if (_currentUrl.isNotEmpty)
                Text(
                  _currentUrl,
                  style: TextStyle(
                    fontSize: 11,
                    color: BookTheme.text3,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
            ],
          ),
          actions: [
            IconButton(
              tooltip: '页内后退',
              icon: const Icon(Icons.undo),
              onPressed: _goBackInPage,
            ),
            IconButton(
              tooltip: '刷新',
              icon: const Icon(Icons.refresh),
              onPressed: () {
                final controller = _controller;
                if (controller != null) unawaited(controller.reload());
              },
            ),
            TextButton(onPressed: _done, child: const Text('完成')),
          ],
        ),
        body: Column(
          children: [
            if (_loading) const LinearProgressIndicator(minHeight: 2),
            Expanded(
              child: iaw.InAppWebView(
                initialSettings: iaw.InAppWebViewSettings(
                  javaScriptEnabled: true,
                  domStorageEnabled: true,
                  thirdPartyCookiesEnabled: true,
                  // 可见页允许自动播放：视频源靠它出播放画面
                  mediaPlaybackRequiresUserGesture: false,
                  mixedContentMode:
                      iaw.MixedContentMode.MIXED_CONTENT_ALWAYS_ALLOW,
                  userAgent: _ua,
                ),
                onWebViewCreated: (controller) {
                  _controller = controller;
                  unawaited(_seedAndLoad(controller));
                },
                shouldOverrideUrlLoading: (controller, action) async {
                  final u = action.request.url?.toString() ?? '';
                  // 站内跳转放行；intent/打开外部 App 的 scheme
                  // 拦下，免得把用户甩出应用回不来
                  final ok = u.startsWith('http://') ||
                      u.startsWith('https://') ||
                      u.startsWith('about:') ||
                      u.startsWith('data:') ||
                      u.startsWith('blob:');
                  return ok
                      ? iaw.NavigationActionPolicy.ALLOW
                      : iaw.NavigationActionPolicy.CANCEL;
                },
                onLoadStart: (controller, loadedUrl) {
                  final u = loadedUrl?.toString() ?? '';
                  if (mounted) {
                    setState(() {
                      _loading = true;
                      if (u.isNotEmpty) _currentUrl = u;
                    });
                  }
                },
                onLoadStop: (controller, loadedUrl) {
                  final u = loadedUrl?.toString() ?? '';
                  if (u.isNotEmpty) _currentUrl = u;
                  if (mounted) setState(() => _loading = false);
                  // 每页加载完自动收 cookie，过验证/登录的
                  // 新 cookie 不用等用户点完成才落罐
                  unawaited(_harvest(_currentUrl));
                },
                onUpdateVisitedHistory:
                    (controller, visitedUrl, isReload) {
                  final u = visitedUrl?.toString() ?? '';
                  if (u.isNotEmpty && u != _currentUrl && mounted) {
                    setState(() => _currentUrl = u);
                  }
                },
                onReceivedError: (controller, request, error) {
                  if (request.isForMainFrame == true && mounted) {
                    setState(() => _loading = false);
                  }
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
