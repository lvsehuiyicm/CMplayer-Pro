import 'dart:async' show TimeoutException;

import 'package:ds_player/pages/book/book_browser_page.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_state_store.dart';
import 'package:ds_player/services/t4/sniffer.dart' show SnifferService;
import 'package:ds_player/utils/json_utils.dart';
import 'package:flutter/widgets.dart' show PageRouteBuilder;
import 'package:flutter_inappwebview/flutter_inappwebview.dart' as iaw;

/// 书源真 WebView 渲染（Pro 0.0.47 大件，参考阅读做法、自己写）：
/// 地址选项 webView:true 的源（样本 188 个）、java.webView 与
/// startBrowserAwait 过验证/登录，都走这里真开浏览器引擎跑页面
/// JS，不再直连拉取假装。cookie 与 [LegadoStateStore] 同一罐：
/// 加载前把罐里 cookie 种进 WebView，渲染后把 WebView 收到的
/// cookie 显式存回罐，后续 ajax/fetch/cookie.getCookie 都带得上。
///
/// 注意本文件在 services 层却要推 pages 层的可见浏览器页
/// （openBrowser 契约），是刻意的一处反向引用。
abstract final class LegadoWebView {
  /// 与 legado_http 网络层一致的 UA（单一来源，网络层引用这里）。
  static const userAgent =
      'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36';

  /// 无头渲染全局串行队列：搜索并发 10 也不能同时开 10 个
  /// 无头 WebView（内存/引擎实例都扛不住），排队逐个渲染。
  static Future<void> _renderQueue = Future<void>.value();

  /// 可见浏览器串行队列：多个源同时要开浏览器时逐个推页，
  /// 不叠一摞页面让用户分不清在给哪个源过验证。
  static Future<void> _browserQueue = Future<void>.value();

  /// 无头渲染 [url] 并返回 (渲染后正文, 最终地址)。
  ///
  /// [html] 非空时把这段 HTML 装进 WebView（以 [url] 为 base，
  /// java.webView(script, baseUrl, js) 那类在页内跑脚本的源）；
  /// 否则真加载 [url]（带 [headers]，其中 Cookie 改走种 cookie
  /// 不重复带、User-Agent 走 WebView 全局设置）。
  /// [js] 非空时页面稳定后在页内求值，返回非空字符串就用它作
  /// 正文（如 document.cookie、result 变量），为空/异常重试几次
  /// 后回落 document.documentElement.outerHTML。
  /// 超时/无内容抛 [LegadoException]，上层走失败/回落路径。
  static Future<(String, String)> render(
    LegadoSource source,
    String url, {
    String? html,
    String? js,
    Map<String, String> headers = const {},
    Duration timeout = const Duration(seconds: 25),
  }) {
    final task = _renderQueue.then(
      (_) => _renderOnce(
        source,
        url,
        html: html,
        js: js,
        headers: headers,
        timeout: timeout,
      ),
    );
    // 队列链只等完成不传结果，单个渲染失败不能把队列卡死
    _renderQueue = task.then<void>((_) {}, onError: (Object _) {});
    return task;
  }

  /// 推可见浏览器页（startBrowser/startBrowserAwait 用）：
  /// 用户在页内过验证/登录/看视频，点完成返回渲染后 HTML，
  /// 直接返回则返回 null。没有导航上下文（后台/启动早期）
  /// 返回 null，调用方自行回落无头渲染。
  static Future<String?> openBrowser(
    LegadoSource source,
    String url, {
    String title = '',
  }) {
    final task = _browserQueue.then(
      (_) => _openBrowserOnce(source, url, title: title),
    );
    _browserQueue = task.then<void>((_) {}, onError: (Object _) {});
    return task;
  }

  static Future<String?> _openBrowserOnce(
    LegadoSource source,
    String url, {
    required String title,
  }) {
    final nav = SnifferService.navigatorKey.currentState;
    if (nav == null) return Future<String?>.value();
    // 书籍分区页面无过渡动画（xu 定过），浏览器页同款零时长
    return nav.push<String>(
      PageRouteBuilder<String>(
        transitionDuration: Duration.zero,
        reverseTransitionDuration: Duration.zero,
        pageBuilder: (context, animation, secondaryAnimation) =>
            LegadoBrowserPage(source: source, url: url, title: title),
      ),
    );
  }

  static Future<(String, String)> _renderOnce(
    LegadoSource source,
    String url, {
    required String? html,
    required String? js,
    required Map<String, String> headers,
    required Duration timeout,
  }) async {
    final htmlText = html ?? '';
    final hasHtml = htmlText.isNotEmpty;
    final isHttp = url.startsWith('http://') || url.startsWith('https://');
    if (!hasHtml && !isHttp) {
      throw LegadoException('WebView 渲染地址无效：$url');
    }
    final deadline = DateTime.now().add(timeout);
    Duration remaining() => deadline.difference(DateTime.now());

    // 头拆分：UA 走全局设置，Cookie 改种进 CookieManager，
    // 其余（Referer/登录头/源显式头）随首载请求带上
    var ua = userAgent;
    var explicitCookie = '';
    final loadHeaders = <String, String>{};
    headers.forEach((k, v) {
      final lk = k.toLowerCase();
      if (lk == 'user-agent') {
        if (v.isNotEmpty) ua = v;
      } else if (lk == 'cookie') {
        explicitCookie = v;
      } else {
        loadHeaders[k] = v;
      }
    });
    if (isHttp) {
      await _seedCookies(source, url, explicitCookie);
    }

    iaw.HeadlessInAppWebView? headless;
    var currentUrl = url;
    var loadStopped = false;
    try {
      headless = iaw.HeadlessInAppWebView(
        initialSettings: iaw.InAppWebViewSettings(
          javaScriptEnabled: true,
          domStorageEnabled: true,
          thirdPartyCookiesEnabled: true,
          // 无头渲染禁自动播放出声（视频源靠可见浏览器页出画面）
          mediaPlaybackRequiresUserGesture: true,
          mixedContentMode:
              iaw.MixedContentMode.MIXED_CONTENT_ALWAYS_ALLOW,
          userAgent: ua,
          transparentBackground: true,
        ),
        onLoadStop: (controller, loadedUrl) {
          loadStopped = true;
          final u = loadedUrl?.toString() ?? '';
          if (u.startsWith('http')) currentUrl = u;
        },
      );
      await headless.run().timeout(
        remaining().isNegative
            ? const Duration(seconds: 1)
            : remaining(),
      );
      final controller = headless.webViewController;
      if (controller == null) {
        throw LegadoException('WebView 引擎没起来：$url');
      }
      if (hasHtml) {
        await controller.loadData(
          data: htmlText,
          mimeType: 'text/html',
          baseUrl: isHttp ? iaw.WebUri(url) : null,
        );
      } else {
        await controller.loadUrl(
          urlRequest: iaw.URLRequest(
            url: iaw.WebUri(url),
            headers: loadHeaders,
          ),
        );
      }

      // 等页面稳定：轮询 readyState 与 body 长度，SPA 前端渲染
      // 给几秒窗口；长度不再变且加载完成才取正文。挑战页
      // onLoadStop 可能长期不来，轮询本身也当等待用，
      // 总时长不超 timeout 并给取正文留尾巴。
      final startedAt = DateTime.now();
      var lastLen = -1;
      var stableRounds = 0;
      while (remaining() > const Duration(milliseconds: 1500)) {
        final probe = await _probe(controller, remaining());
        if (probe != null) {
          final href = probe['u']?.toString() ?? '';
          if (href.startsWith('http')) currentUrl = href;
          final len = (probe['l'] as num?)?.toInt() ?? 0;
          final ready = probe['r']?.toString() ?? '';
          if (ready == 'complete' && len > 0 && len == lastLen) {
            stableRounds++;
            // 稳定两轮（约 0.8 秒没变化）且主文档加载停过，
            // 或已经等满几秒，就不再耗队列时间
            if (stableRounds >= 2 && loadStopped) break;
            if (stableRounds >= 6) break;
          } else {
            stableRounds = 0;
          }
          lastLen = len;
        }
        final elapsed = DateTime.now().difference(startedAt);
        // 加载停了但页面一直变（广告/轮播）最多等 10 秒；
        // 加载一直不停（长轮询/挑战页）留三成预算给取正文
        if (loadStopped && elapsed > const Duration(seconds: 10)) {
          break;
        }
        if (!loadStopped &&
            remaining() <
                Duration(milliseconds: timeout.inMilliseconds * 3 ~/ 10)) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }

      // 取最终地址（重定向/SPA 路由后的真地址）
      try {
        final u = await controller
            .getUrl()
            .timeout(const Duration(seconds: 2));
        final s = u?.toString() ?? '';
        if (s.startsWith('http')) currentUrl = s;
      } catch (_) {
        // 取不到就用轮询/加载回调记下的地址
      }

      var body = '';
      final script = js?.trim() ?? '';
      if (script.isNotEmpty) {
        // 页内求值：元素/变量可能晚到，空/异常重试几次再回落
        for (var i = 0; i < 4 && body.isEmpty; i++) {
          if (i > 0) {
            await Future<void>.delayed(
              const Duration(milliseconds: 600),
            );
          }
          try {
            final v = await controller
                .evaluateJavascript(source: script)
                .timeout(const Duration(seconds: 5));
            body = _jsString(v);
          } catch (_) {
            // 求值异常（变量还没定义等）下一轮重试
          }
          if (DateTime.now().isAfter(deadline)) break;
        }
      }
      if (body.isEmpty) {
        for (var i = 0; i < 3 && body.isEmpty; i++) {
          if (i > 0) {
            await Future<void>.delayed(
              const Duration(milliseconds: 500),
            );
          }
          try {
            final v = await controller
                .evaluateJavascript(
                  source: 'document.documentElement'
                      ' ? document.documentElement.outerHTML : ""',
                )
                .timeout(const Duration(seconds: 5));
            body = _jsString(v);
          } catch (_) {
            // 页面还在跳转时求值会失败，稍等重试
          }
        }
      }

      // 收 cookie 回罐（显式存，后续 ajax/fetch 都带得上）：
      // 最终地址与源站地址都收，跨子域登录态不丢
      await _harvestCookies(source, [currentUrl, url, source.url]);

      if (body.isEmpty) {
        throw LegadoException('WebView 渲染无内容：$url');
      }
      return (body, currentUrl.isEmpty ? url : currentUrl);
    } on LegadoException {
      rethrow;
    } on TimeoutException {
      throw LegadoException('WebView 渲染超时：$url');
    } catch (e) {
      throw LegadoException('WebView 渲染失败：$e');
    } finally {
      try {
        await headless?.dispose().timeout(const Duration(seconds: 3));
      } catch (_) {
        // 引擎释放失败不拦结果，队列照常往下走
      }
    }
  }

  /// 页面探针：readyState + body 长度 + 当前地址。
  static Future<Map<String, dynamic>?> _probe(
    iaw.InAppWebViewController controller,
    Duration budget,
  ) async {
    if (budget <= Duration.zero) return null;
    try {
      final v = await controller
          .evaluateJavascript(
            source: 'JSON.stringify({r:document.readyState,'
                'l:document.body?document.body.innerHTML.length:0,'
                'u:location.href})',
          )
          .timeout(
            budget < const Duration(seconds: 3)
                ? budget
                : const Duration(seconds: 3),
          );
      return JsonUtils.parseMap(_jsString(v));
    } catch (_) {
      return null;
    }
  }

  /// 加载前种 cookie：罐里该地址应带的 + 调用方显式 Cookie 头
  /// 合并（显式优先），逐个 setCookie 进 WebView 的 cookie 库。
  static Future<void> _seedCookies(
    LegadoSource source,
    String url,
    String explicitCookie,
  ) async {
    final fromJar = LegadoStateStore.cookieForUrl(
      source.key,
      url,
      jarEnabled: source.cookieJar,
    );
    final merged = LegadoStateStore.mergeCookieString(
      fromJar,
      explicitCookie,
    );
    if (merged.isEmpty) return;
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return;
    final manager = iaw.CookieManager.instance();
    for (final pair in merged.split(';')) {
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
        // 单个 cookie 种不进去不拦渲染，其余照种
      }
    }
  }

  /// 渲染后收 cookie：逐地址取 WebView cookie 库显式存回罐。
  static Future<void> _harvestCookies(
    LegadoSource source,
    List<String> urls,
  ) async {
    final seen = <String>{};
    for (final u in urls) {
      if (!u.startsWith('http') || !seen.add(u)) continue;
      try {
        final list = await iaw.CookieManager.instance()
            .getCookies(url: iaw.WebUri(u))
            .timeout(const Duration(seconds: 3));
        final cookie = list
            .where((c) => c.name.isNotEmpty)
            .map((c) => '${c.name}=${c.value}')
            .join('; ');
        if (cookie.isNotEmpty) {
          LegadoStateStore.setCookie(source.key, u, cookie);
        }
      } catch (_) {
        // 取不到 cookie 不拦正文返回
      }
    }
  }

  /// 页内求值结果归一成字符串：字符串原样（带引号的 JSON 串
  /// 形态解一层），数字/布尔转文本，对象/数组转 JSON，
  /// null/undefined 给空串。
  static String _jsString(Object? v) {
    if (v == null) return '';
    if (v is String) {
      if (v.length >= 2 && v.startsWith('"') && v.endsWith('"')) {
        final parsed = JsonUtils.parse(v);
        if (parsed is String) return parsed;
      }
      return v;
    }
    if (v is num || v is bool) return v.toString();
    return JsonUtils.encode(v);
  }
}
