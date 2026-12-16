import 'dart:async' show Completer, TimeoutException, Timer, unawaited;

import 'package:ds_player/pages/book/book_browser_page.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_state_store.dart';
import 'package:ds_player/services/t4/sniffer.dart' show SnifferService;
import 'package:ds_player/utils/json_utils.dart';
import 'package:flutter/widgets.dart' show PageRouteBuilder;
import 'package:flutter_inappwebview/flutter_inappwebview.dart' as iaw;

/// 渲染/浏览器取消令牌：调用方放弃等待时 cancel()，排队中的
/// 任务出队即跳过（不种 cookie、不起引擎），运行中的任务在
/// 下一个 await 边界中止并释放队列，不再占着串行队列跑满。
class LegadoWebViewCancelToken {
  bool _cancelled = false;
  Completer<void>? _completer;

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final completer = _completer;
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }

  Future<void> get _onCancel =>
      (_completer ??= Completer<void>()).future;

  /// 取消通知（HTTP/JS 链路挂 dio CancelToken 用）：
  /// 已取消时立即完成。
  Future<void> get onCancel =>
      _cancelled ? Future<void>.value() : _onCancel;

  void throwIfCancelled() {
    if (_cancelled) throw LegadoException('已取消');
  }
}

/// 单次渲染的总预算：deadline 在出队开跑时起算（排队
/// 不吃预算，阶段超时由调用方令牌管），种 cookie、起
/// 引擎、加载、探针、页内求值、收 cookie、dispose 全部
/// 共用同一份 remaining，每个 await 都套有界等待——任何
/// 一步挂起都不会把串行队列永久卡死。
class _RenderBudget {
  _RenderBudget(this.deadline, this.token, this.url);

  final DateTime deadline;
  final LegadoWebViewCancelToken? token;
  final String url;

  Duration get remaining => deadline.difference(DateTime.now());

  bool get cancelled => token?.isCancelled ?? false;

  LegadoException get _cancelError =>
      LegadoException('WebView 渲染已取消：$url');

  /// 过期/已取消直接抛，调用方走失败/回落路径。
  void check() {
    if (cancelled) throw _cancelError;
    if (remaining <= Duration.zero) {
      throw LegadoException('WebView 渲染超时：$url');
    }
  }

  /// 有界等待：上限取 [cap] 与 remaining 的较小者，并与
  /// 取消令牌竞速。超时抛 [TimeoutException]，取消抛
  /// [LegadoException]；输掉竞速的底层 future 后续报错被
  /// 吞掉，不成未处理异常。
  Future<T> awaitBounded<T>(Future<T> future, {Duration? cap}) async {
    check();
    var limit = remaining;
    if (cap != null && cap < limit) limit = cap;
    final completer = Completer<T>();
    unawaited(
      future.then(
        (value) {
          if (!completer.isCompleted) completer.complete(value);
        },
        onError: (Object e, StackTrace s) {
          if (!completer.isCompleted) completer.completeError(e, s);
        },
      ),
    );
    final timer = Timer(limit, () {
      if (!completer.isCompleted) {
        completer.completeError(
          TimeoutException('WebView 渲染超时：$url', limit),
        );
      }
    });
    final token = this.token;
    if (token != null) {
      unawaited(
        token._onCancel.then((_) {
          if (!completer.isCompleted) {
            completer.completeError(_cancelError);
          }
        }),
      );
    }
    try {
      return await completer.future;
    } finally {
      timer.cancel();
    }
  }

  /// 重试间隔也吃预算：最多睡 [duration]，预算不够就睡到
  /// deadline 为止，下一步 check 自然抛超时。
  Future<void> pause(Duration duration) async {
    check();
    final rest = remaining;
    await awaitBounded(
      Future<void>.delayed(duration < rest ? duration : rest),
    );
  }

  /// 收尾等待（dispose/恢复 cookie）：永不抛错，但必须
  /// 真等到底（上限 [cap]，不吃 remaining）——预算耗尽
  /// 就发起不等会让旧引擎 dispose/cookie 恢复与下一源
  /// 渲染并发串扰（审计严重项）。队列多等这几秒换隔离。
  Future<void> settle(Future<void> future, Duration cap) async {
    try {
      await future.timeout(cap);
    } catch (_) {
      // 收尾失败/超时不拦结果（上限已给足，属极端情况）
    }
  }
}

/// 一次种 cookie 的快照：全局 cookie 库是全应用共享的，
/// 种前先拍该 host 存量，回收只认相对快照的变化，收尾把
/// 种入的恢复成快照原样，防跨源串扰与旧登录态复活。
class _CookieSeed {
  _CookieSeed({
    required this.url,
    required this.preSeed,
    required this.expected,
    required this.seeded,
    required this.snapshotOk,
    required this.otherBaselines,
  });

  /// 种入地址（初始地址）。
  final String url;

  /// 种前全局库该 host 的存量（快照失败时为空）。
  final Map<String, String> preSeed;

  /// 回收基线：preSeed 合并种入值，页面没改动的都不算新。
  final Map<String, String> expected;

  /// 本次种入的 name -> value，收尾按它恢复全局库。
  final Map<String, String> seeded;

  /// 种前快照是否取到；没取到时回收不存（分不清是谁的）。
  final bool snapshotOk;

  /// 其它候选 host（源站）的种前基线，host -> 存量。
  final Map<String, Map<String, String>> otherBaselines;
}

/// 书源真 WebView 渲染（Pro 0.0.47 大件，参考阅读做法、自己写）：
/// 地址选项 webView:true 的源（样本 188 个）、java.webView 与
/// startBrowserAwait 过验证/登录，都走这里真开浏览器引擎跑页面
/// JS，不再直连拉取假装。cookie 与 [LegadoStateStore] 同一罐：
/// 加载前把罐里 cookie 种进 WebView，渲染后按种前快照 diff
/// 把页面新增/改动的 cookie 存回罐（不标显式、尊重罐开关），
/// 后续 ajax/fetch/cookie.getCookie 都带得上。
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
  /// [js] 非空时页面稳定后在页内求值，返回非空字符串作正文
  /// （如 document.cookie、result 变量）；求值为空/异常重试后
  /// 仍无结果就抛错让上层回落直连，不拿 outerHTML 假装成功。
  /// [timeout] 是渲染本身的预算：出队真正开跑才起算，
  /// 排队时间不吃预算（审计项：入队起算排队即过期，
  /// 后面的源还没跑就被判超时）；排队期间被取消的任务
  /// 出队直接跳过。调用方等任务真退场才拿到结果，
  /// 不提前放弃等待让并发超设计。
  /// 超时/取消/无内容/停在验证页抛 [LegadoException]。
  static Future<(String, String)> render(
    LegadoSource source,
    String url, {
    String? html,
    String? js,
    Map<String, String> headers = const {},
    Duration timeout = const Duration(seconds: 25),
    LegadoWebViewCancelToken? cancelToken,
  }) {
    final task = _renderQueue.then(
      (_) => _renderOnce(
        source,
        url,
        html: html,
        js: js,
        headers: headers,
        timeout: timeout,
        deadline: DateTime.now().add(timeout),
        cancelToken: cancelToken,
      ),
    );
    // 队列链只等完成不传结果，单个渲染失败不能把队列卡死
    _renderQueue = task.then<void>((_) {}, onError: (Object _) {});
    return task;
  }

  /// 推可见浏览器页（startBrowser/startBrowserAwait 用）：
  /// 用户在页内过验证/登录/看视频，点完成返回渲染后 HTML，
  /// 直接返回则返回 null。没有导航上下文（后台/启动早期）
  /// 返回 null，调用方自行回落无头渲染。[cancelToken] 在
  /// 推页前取消则不推页直接返回 null；页已打开后取消只
  /// 让调用方先拿到 null，页面等用户自己关。
  static Future<String?> openBrowser(
    LegadoSource source,
    String url, {
    String title = '',
    LegadoWebViewCancelToken? cancelToken,
  }) {
    final task = _browserQueue.then(
      (_) => _openBrowserOnce(
        source,
        url,
        title: title,
        cancelToken: cancelToken,
      ),
    );
    _browserQueue = task.then<void>((_) {}, onError: (Object _) {});
    if (cancelToken == null) return task;
    final completer = Completer<String?>();
    unawaited(
      task.then(
        (value) {
          if (!completer.isCompleted) completer.complete(value);
        },
        onError: (Object e, StackTrace s) {
          if (!completer.isCompleted) completer.completeError(e, s);
        },
      ),
    );
    unawaited(
      cancelToken._onCancel.then((_) {
        if (!completer.isCompleted) completer.complete(null);
      }),
    );
    return completer.future;
  }

  /// 清全局 WebView cookie 库里属于本源的 cookie（退出
  /// 登录/删源用）：[owned] 为 host -> {name: 本源罐值}，
  /// 只删全局库里值与本源一致的——同 host 其它源的登录
  /// 态值不同不连坐（审计中等项）；值已被页面轮换的
  /// 不删（分不清是谁的，宁留勿误删）。排进渲染队列
  /// 串行执行，不与正在渲染的源抢全局 cookie 库。
  static Future<void> clearOwnedCookies(
    Map<String, Map<String, String>> owned,
  ) {
    final task = _renderQueue.then((_) => _clearOwnedCookies(owned));
    _renderQueue = task.then<void>((_) {}, onError: (Object _) {});
    return task;
  }

  static Future<void> _clearOwnedCookies(
    Map<String, Map<String, String>> owned,
  ) async {
    final manager = iaw.CookieManager.instance();
    for (final entry in owned.entries) {
      final host = entry.key.trim().toLowerCase();
      if (host.isEmpty || entry.value.isEmpty) continue;
      for (final scheme in const ['https', 'http']) {
        final url = '$scheme://$host/';
        try {
          final list = await manager
              .getCookies(url: iaw.WebUri(url))
              .timeout(const Duration(seconds: 3));
          for (final c in list) {
            if (c.name.isEmpty) continue;
            if (entry.value[c.name] != c.value?.toString()) continue;
            try {
              await manager
                  .deleteCookie(url: iaw.WebUri(url), name: c.name)
                  .timeout(const Duration(seconds: 2));
            } catch (_) {}
          }
        } catch (_) {}
      }
    }
  }

  static Future<String?> _openBrowserOnce(
    LegadoSource source,
    String url, {
    required String title,
    required LegadoWebViewCancelToken? cancelToken,
  }) {
    // 排队期间被取消的任务不推页，免得用户退出校验/搜索后
    // 还被逐个弹浏览器拦住
    if (cancelToken?.isCancelled ?? false) {
      return Future<String?>.value();
    }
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
    required DateTime deadline,
    required LegadoWebViewCancelToken? cancelToken,
  }) async {
    // 排队已过期/已取消：直接跳过，不种 cookie 不起引擎
    final budget = _RenderBudget(deadline, cancelToken, url)..check();
    final htmlText = html ?? '';
    final hasHtml = htmlText.isNotEmpty;
    final isHttp = url.startsWith('http://') || url.startsWith('https://');
    if (!hasHtml && !isHttp) {
      throw LegadoException('WebView 渲染地址无效：$url');
    }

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

    iaw.HeadlessInAppWebView? headless;
    _CookieSeed? seed;
    var currentUrl = url;
    var loadStopped = false;
    try {
      // 种 cookie 在 try 内且套预算：挂起/失败都走统一
      // 失败路径，不再裸 await 卡死整个队列
      if (isHttp) {
        seed = await _seedCookies(source, url, explicitCookie, budget,
            onSeed: (s) => seed = s);
      }
      budget.check();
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
      await budget.awaitBounded(headless.run());
      final controller = headless.webViewController;
      if (controller == null) {
        throw LegadoException('WebView 引擎没起来：$url');
      }
      if (hasHtml) {
        await budget.awaitBounded(
          controller.loadData(
            data: htmlText,
            mimeType: 'text/html',
            baseUrl: isHttp ? iaw.WebUri(url) : null,
          ),
        );
      } else {
        await budget.awaitBounded(
          controller.loadUrl(
            urlRequest: iaw.URLRequest(
              url: iaw.WebUri(url),
              headers: loadHeaders,
            ),
          ),
        );
      }

      // 等页面稳定：轮询 readyState 与 body 长度，SPA 前端渲染
      // 给几秒窗口；长度不再变且加载完成才取正文。挑战页
      // onLoadStop 可能长期不来，轮询本身也当等待用，
      // 总时长不超预算并给取正文留尾巴。
      final startedAt = DateTime.now();
      var lastLen = -1;
      var stableRounds = 0;
      while (budget.remaining > const Duration(milliseconds: 1500)) {
        final probe = await _probe(controller, budget);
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
            budget.remaining <
                Duration(milliseconds: timeout.inMilliseconds * 3 ~/ 10)) {
          break;
        }
        await budget.pause(const Duration(milliseconds: 400));
      }
      budget.check();

      // 取最终地址（重定向/SPA 路由后的真地址）
      try {
        final u = await budget.awaitBounded(
          controller.getUrl(),
          cap: const Duration(seconds: 2),
        );
        final s = u?.toString() ?? '';
        if (s.startsWith('http')) currentUrl = s;
      } on LegadoException {
        rethrow;
      } catch (_) {
        // 取不到就用轮询/加载回调记下的地址
      }

      var body = '';
      final script = js?.trim() ?? '';
      if (script.isNotEmpty) {
        // 页内求值：元素/变量可能晚到，空/异常重试几次；
        // 每次求值与间隔都吃同一份 remaining
        for (var i = 0; i < 4 && body.isEmpty; i++) {
          if (i > 0) {
            await budget.pause(const Duration(milliseconds: 600));
          }
          try {
            final v = await budget.awaitBounded(
              controller.evaluateJavascript(source: script),
              cap: const Duration(seconds: 5),
            );
            body = _jsString(v);
          } on LegadoException {
            rethrow;
          } catch (_) {
            // 求值异常（变量还没定义等）下一轮重试
          }
        }
        if (body.isEmpty) {
          // 脚本无结果不拿 outerHTML 假装成功：抛错让上层
          // 回落直连/脚本自己判空，验证页 HTML 也不会被
          // 当正文喂给规则
          await _harvestCookies(source, [currentUrl, url], seed,
              _harvestBudget(budget));
          throw LegadoException('WebView 页内脚本无结果：$url');
        }
      } else {
        for (var i = 0; i < 3 && body.isEmpty; i++) {
          if (i > 0) {
            await budget.pause(const Duration(milliseconds: 500));
          }
          try {
            final v = await budget.awaitBounded(
              controller.evaluateJavascript(
                source: 'document.documentElement'
                    ' ? document.documentElement.outerHTML : ""',
              ),
              cap: const Duration(seconds: 5),
            );
            body = _jsString(v);
          } on LegadoException {
            rethrow;
          } catch (_) {
            // 页面还在跳转时求值会失败，稍等重试
          }
        }
      }

      // 收 cookie 回罐（按种前快照 diff，显式不标、尊重
      // 罐开关）：最终地址与初始地址都收，跨子域登录态不丢；
      // 收取失败/超时不拦正文返回，取消才抛
      await _harvestCookies(
        source,
        [currentUrl, url, source.url],
        seed,
        _harvestBudget(budget),
      );

      if (body.isEmpty) {
        throw LegadoException('WebView 渲染无内容：$url');
      }
      if (script.isEmpty && _isChallengePage(body)) {
        // 停在验证页的非空 HTML 不是正文：抛错让上层回落
        // 直连（刚收的 cookie 已进罐，回落请求带得上新态
        // 的前提是上层重组 Cookie 头）
        throw LegadoException('WebView 渲染停在验证页：$url');
      }
      return (body, currentUrl.isEmpty ? url : currentUrl);
    } on LegadoException {
      rethrow;
    } on TimeoutException {
      throw LegadoException('WebView 渲染超时：$url');
    } catch (e) {
      throw LegadoException('WebView 渲染失败：$e');
    } finally {
      // dispose 与恢复种入 cookie 共用 remaining 收尾：
      // 预算耗尽时只发起不等，队列不被收尾拖住
      final engine = headless;
      if (engine != null) {
        await budget.settle(engine.dispose(), const Duration(seconds: 3));
      }
      final seeded = seed;
      if (seeded != null) {
        await _restoreSeededCookies(seeded, budget);
      }
    }
  }

  /// 页面探针：readyState + body 长度 + 当前地址。
  static Future<Map<String, dynamic>?> _probe(
    iaw.InAppWebViewController controller,
    _RenderBudget budget,
  ) async {
    try {
      final v = await budget.awaitBounded(
        controller.evaluateJavascript(
          source: 'JSON.stringify({r:document.readyState,'
              'l:document.body?document.body.innerHTML.length:0,'
              'u:location.href})',
        ),
        cap: const Duration(seconds: 3),
      );
      return JsonUtils.parseMap(_jsString(v));
    } on LegadoException {
      rethrow;
    } catch (_) {
      return null;
    }
  }

  /// 全局 cookie 库某地址现状（name -> value），取不到
  /// 返回 null（与空库区分，回收时分不清就不存）。
  static Future<Map<String, String>?> _cookieMap(
    String url,
    _RenderBudget budget,
  ) async {
    try {
      final list = await budget.awaitBounded(
        iaw.CookieManager.instance().getCookies(url: iaw.WebUri(url)),
        cap: const Duration(seconds: 3),
      );
      return {
        for (final c in list)
          if (c.name.isNotEmpty) c.name: c.value?.toString() ?? '',
      };
    } on LegadoException {
      rethrow;
    } catch (_) {
      return null;
    }
  }

  /// 加载前种 cookie：先拍初始地址与源站的全局库快照，
  /// 再把罐里该地址应带的 + 调用方显式 Cookie 头合并
  /// （显式优先）逐个种入；每个 setCookie 套预算上限，
  /// 单个挂起不拖死队列，预算耗尽/取消直接抛。
  static Future<_CookieSeed> _seedCookies(
    LegadoSource source,
    String url,
    String explicitCookie,
    _RenderBudget budget, {
    void Function(_CookieSeed seed)? onSeed,
  }) async {
    final preSeed = await _cookieMap(url, budget);
    final otherBaselines = <String, Map<String, String>>{};
    final sourceHost = Uri.tryParse(source.url)?.host.toLowerCase() ?? '';
    final urlHost = Uri.tryParse(url)?.host.toLowerCase() ?? '';
    if (source.url.startsWith('http') &&
        sourceHost.isNotEmpty &&
        sourceHost != urlHost) {
      final snapshot = await _cookieMap(source.url, budget);
      if (snapshot != null) otherBaselines[sourceHost] = snapshot;
    }
    final fromJar = LegadoStateStore.cookieForUrl(
      source.key,
      url,
      jarEnabled: source.cookieJar,
    );
    final merged = LegadoStateStore.mergeCookieString(
      fromJar,
      explicitCookie,
    );
    final seeded = <String, String>{};
    // 种入前就把 seed 交回调用方（seeded 是同一 map，
    // 边种边填）：中途取消/超时抛错时 finally 也能按
    // 已种入的部分恢复全局库，不留半截种入串给下一源
    final seedObj = _CookieSeed(
      url: url,
      preSeed: preSeed ?? const {},
      expected: {...?preSeed},
      seeded: seeded,
      snapshotOk: preSeed != null,
      otherBaselines: otherBaselines,
    );
    onSeed?.call(seedObj);
    final uri = Uri.tryParse(url);
    if (merged.isNotEmpty && uri != null && uri.host.isNotEmpty) {
      final manager = iaw.CookieManager.instance();
      for (final pair in merged.split(';')) {
        final i = pair.indexOf('=');
        if (i <= 0) continue;
        final name = pair.substring(0, i).trim();
        final value = pair.substring(i + 1).trim();
        if (name.isEmpty || value.isEmpty) continue;
        try {
          await budget.awaitBounded(
            manager.setCookie(
              url: iaw.WebUri(url),
              name: name,
              value: value,
              path: '/',
              isSecure: uri.scheme == 'https',
            ),
            cap: const Duration(seconds: 2),
          );
          seeded[name] = value;
          seedObj.expected[name] = value;
        } on LegadoException {
          rethrow;
        } catch (_) {
          // 单个 cookie 种不进去不拦渲染，其余照种；
          // 预算已耗尽则下一轮 check 抛超时
          budget.check();
        }
      }
    }
    return seedObj;
  }

  /// 渲染后收 cookie：逐地址取全局库现状，只把相对种前
  /// 基线的新增/改动/删除应用到本源罐（见
  /// [LegadoStateStore.absorbWebViewCookies]）。没有种前
  /// 基线的 host（重定向到的陌生域）不存，免得把全局库
  /// 存量整份搬进本源罐。罐开关关着不自动回收。
  static Future<void> _harvestCookies(
    LegadoSource source,
    List<String> urls,
    _CookieSeed? seed,
    _RenderBudget budget,
  ) async {
    if (seed == null || !source.cookieJar) return;
    final seedHost = Uri.tryParse(seed.url)?.host.toLowerCase() ?? '';
    final seenHosts = <String>{};
    for (final u in urls) {
      if (!u.startsWith('http')) continue;
      final host = Uri.tryParse(u)?.host.toLowerCase() ?? '';
      if (host.isEmpty || !seenHosts.add(host)) continue;
      if (budget.remaining <= Duration.zero) return;
      Map<String, String>? baseline;
      if (host == seedHost) {
        if (!seed.snapshotOk) continue;
        baseline = seed.expected;
      } else {
        baseline = seed.otherBaselines[host];
        if (baseline == null) continue;
      }
      final current = await _cookieMap(u, budget);
      if (current == null) continue;
      LegadoStateStore.absorbWebViewCookies(
        source.key,
        u,
        baseline,
        current,
      );
    }
  }

  /// 收 cookie 的预算：渲染预算耗尽也不能跳过回收
  /// （登录态会丢、还留在全局库串源），给一份独立的
  /// 短预算真收完；取消令牌不带，收尾几秒内完成。
  static _RenderBudget _harvestBudget(_RenderBudget budget) =>
      budget.remaining > const Duration(seconds: 2)
          ? budget
          : _RenderBudget(
              DateTime.now().add(const Duration(seconds: 4)),
              null,
              budget.url,
            );

  /// 收尾恢复全局库：种入的 cookie 恢复成种前快照原样
  /// （快照没有的删掉、有的写回旧值），本源登录态只留
  /// 在罐里，不留在共享库给别的源串用。页面新设的
  /// cookie 不动（已按 diff 进罐，全局存量下次快照会
  /// 把它算基线，不会误收）。全部套 remaining 收尾。
  static Future<void> _restoreSeededCookies(
    _CookieSeed seed,
    _RenderBudget budget,
  ) async {
    if (seed.seeded.isEmpty) return;
    // 种前快照没取到：分不清种入的名字在全局库里原本
    // 有没有值，删了可能删掉别的源/旧登录的 cookie
    // （审计严重项），宁可留着也不误删
    if (!seed.snapshotOk) return;
    final manager = iaw.CookieManager.instance();
    final uri = Uri.tryParse(seed.url);
    for (final name in seed.seeded.keys) {
      final before = seed.preSeed[name];
      if (before == seed.seeded[name]) continue;
      if (before != null && before.isNotEmpty) {
        await budget.settle(
          manager
              .setCookie(
                url: iaw.WebUri(seed.url),
                name: name,
                value: before,
                path: '/',
                isSecure: uri?.scheme == 'https',
              )
              .then((_) {}),
          const Duration(milliseconds: 500),
        );
      } else {
        await budget.settle(
          manager
              .deleteCookie(url: iaw.WebUri(seed.url), name: name)
              .then((_) {}),
          const Duration(milliseconds: 500),
        );
      }
    }
  }

  /// 验证/挑战页判定：只认强标记（Cloudflare 挑战脚本与
  /// 标题），正文里偶然出现 cloudflare 字样不误杀。
  static bool _isChallengePage(String body) {
    final scan = body.length > 262144 ? body.substring(0, 262144) : body;
    final lower = scan.toLowerCase();
    if (lower.contains('_cf_chl_opt') ||
        lower.contains('cf-browser-verification') ||
        lower.contains('/cdn-cgi/challenge-platform/')) {
      return true;
    }
    return lower.contains('cloudflare') &&
        (lower.contains('<title>just a moment') ||
            lower.contains('attention required'));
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
