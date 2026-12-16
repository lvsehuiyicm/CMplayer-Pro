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
/// 加载中自动把 cookie 按种前快照 diff 收进
/// [LegadoStateStore]（用户主动登录标显式，后续 ajax/fetch
/// 自动带上，全局库存量不串入）；点完成取当前页渲染后
/// HTML 返回给脚本，直接返回先收完 cookie 再返回 null。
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

  /// 种 cookie 前全局库快照基线（host -> name/value，含
  /// 种入值）：回收只认相对基线的新增/改动/删除，全局库
  /// 里别的源/旧登录残留不整份搬进本源罐。每次回收后
  /// 基线推进到现状，重复回收不重复存。
  final _cookieBaselines = <String, Map<String, String>>{};

  /// 回收串行链：onLoadStop 自动回收与点完成回收并发时
  /// 基线推进会互相踩（旧快照后完成把基线倒退、重复
  /// 存/漏存），排队逐个收
  Future<void> _harvestChain = Future<void>.value();

  LegadoSource get _source => widget.source;

  String get _title {
    if (widget.title.isNotEmpty) return widget.title;
    if (_source.name.isNotEmpty) return _source.name;
    return '浏览器';
  }

  /// 全局 cookie 库某地址现状（name -> value），取不到
  /// 返回 null（与空库区分）。
  Future<Map<String, String>?> _cookieMap(String url) async {
    try {
      final list = await iaw.CookieManager.instance()
          .getCookies(url: iaw.WebUri(url))
          .timeout(const Duration(seconds: 3));
      return {
        for (final c in list)
          if (c.name.isNotEmpty) c.name: c.value?.toString() ?? '',
      };
    } catch (_) {
      return null;
    }
  }

  /// 收 cookie 进书源罐：当前页与源站并行收（总时长约
  /// 一个 getCookies 上限，不再串行叠加），只存相对种前
  /// 基线的新增/改动/删除。用户在可见页主动登录/过验证，
  /// 回收标显式，enabledCookieJar 关着的源后续请求也带。
  /// 没有基线的 host（登录跳转到的陌生域）先把现状立为
  /// 基线不存，之后的变化才收，免得全局库存量整份串入。
  Future<void> _harvest(String url) {
    final run = _harvestChain.then((_) => _harvestOnce(url));
    _harvestChain = run.then<void>((_) {}, onError: (Object _) {});
    return run;
  }

  Future<void> _harvestOnce(String url) async {
    final urls = <String>[];
    final seenHosts = <String>{};
    for (final u in [url, _source.url]) {
      if (!u.startsWith('http')) continue;
      final host = Uri.tryParse(u)?.host.toLowerCase() ?? '';
      if (host.isEmpty || !seenHosts.add(host)) continue;
      urls.add(u);
    }
    await Future.wait([
      for (final u in urls)
        () async {
          final current = await _cookieMap(u);
          if (current == null) return;
          final host = Uri.tryParse(u)?.host.toLowerCase() ?? '';
          final baseline = _cookieBaselines[host];
          if (baseline != null) {
            LegadoStateStore.absorbWebViewCookies(
              _source.key,
              u,
              baseline,
              current,
              explicit: true,
            );
          }
          _cookieBaselines[host] = current;
        }(),
    ]);
  }

  /// 加载前把罐里 cookie 种进 WebView：之前登录/验证过的
  /// 状态直接带上，不用每次重新过一遍。种前先拍初始地址
  /// 与源站的全局库快照作回收基线；每个 await 都套超时，
  /// 种不进去不拦打开页面。
  Future<void> _seedAndLoad(iaw.InAppWebViewController controller) async {
    final url = widget.url;
    if (url.startsWith('http')) {
      final seeded = <String, String>{};
      final snapshot = await _cookieMap(url);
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
            await manager
                .setCookie(
                  url: iaw.WebUri(url),
                  name: name,
                  value: value,
                  path: '/',
                  isSecure: uri.scheme == 'https',
                )
                .timeout(const Duration(seconds: 2));
            seeded[name] = value;
          } catch (_) {
            // 单个 cookie 种不进去不拦打开页面
          }
        }
      }
      final host = uri?.host.toLowerCase() ?? '';
      if (snapshot != null && host.isNotEmpty) {
        _cookieBaselines[host] = {...snapshot, ...seeded};
      }
      final sourceHost =
          Uri.tryParse(_source.url)?.host.toLowerCase() ?? '';
      if (_source.url.startsWith('http') &&
          sourceHost.isNotEmpty &&
          sourceHost != host) {
        final sourceSnapshot = await _cookieMap(_source.url);
        if (sourceSnapshot != null) {
          _cookieBaselines[sourceHost] = sourceSnapshot;
        }
      }
    }
    try {
      await controller
          .loadUrl(urlRequest: iaw.URLRequest(url: iaw.WebUri(url)))
          .timeout(const Duration(seconds: 10));
    } catch (_) {
      if (mounted) {
        setState(() => _loading = false);
        SmartDialog.showToast('这个地址打不开：$url');
      }
    }
  }

  /// 点完成：收 cookie 与取当前页渲染后 HTML 并行做
  /// （最长约一个求值上限，不再串行叠到十来秒没反应），
  /// 期间顶栏进度条转着，用户知道在收尾。
  Future<void> _done() async {
    if (_finishing) return;
    _finishing = true;
    if (mounted) setState(() => _loading = true);
    var html = '';
    final controller = _controller;
    await Future.wait([
      _harvest(_currentUrl),
      () async {
        if (controller == null) return;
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
      }(),
    ]);
    await LegadoStateStore.flushAsync();
    if (mounted) Navigator.of(context).pop(html);
  }

  /// 直接返回：先把 cookie 收完落罐再 pop（不再 unawaited
  /// 就走，页面销毁后回收可能被打断/与下一源串扰）。
  /// 用户可能已经过完验证只是没点完成，登录态不该白过。
  Future<void> _cancel() async {
    if (_finishing) return;
    _finishing = true;
    if (mounted) setState(() => _loading = true);
    await _harvest(_currentUrl);
    await LegadoStateStore.flushAsync();
    if (mounted) Navigator.of(context).pop();
  }

  Future<void> _goBackInPage() async {
    final controller = _controller;
    if (controller == null) return;
    try {
      final canGoBack = await controller
          .canGoBack()
          .timeout(const Duration(seconds: 3));
      if (canGoBack) {
        await controller.goBack().timeout(const Duration(seconds: 3));
      }
    } catch (_) {
      // 页内后退失败不拦页面，用户可直接返回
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
        if (!didPop) unawaited(_cancel());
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
                if (controller != null) {
                  unawaited(
                    controller
                        .reload()
                        .timeout(const Duration(seconds: 5))
                        .catchError((Object _) {}),
                  );
                }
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
