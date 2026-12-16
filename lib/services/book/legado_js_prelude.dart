/// 书源 JS 垫片脚本（legado java.* / JavaImporter / org.jsoup 子集），
/// 由 LegadoJs 注入 QuickJS 执行。拆文件避免单文件超长。
abstract final class LegadoJsPrelude {
  static const text = r'''
(function () {
  var inj = globalThis.__legadoInject || {};
  var vars = inj.vars || {};
  // cookie 罐（tag/host -> cookie 串）：与 legado_http 同一罐，
  // Dart 侧注入快照、求值后回写变化，落盘跨重启
  var cookies = inj.cookies || {};
  var ruleCache = inj.ruleCache || {};
  var elementsCache = inj.elementsCache || {};
  var stringListCache = inj.stringListCache || {};
  // 真 WebView 两遍重跑（0.0.47）：同步脚本里调不了 Dart 异步，
  // java.webView/startBrowserAwait 按调用序号查注入的 webCache，
  // 命中直接返回缓存结果；未命中抛带标记的对象，Dart 侧真开
  // WebView/浏览器拿到结果后追加进 webCache 整段脚本重跑。
  // 注意重跑会重复执行脚本副作用（ajax/put 等），源脚本一般
  // 幂等；cookie/vars 每轮刷新快照，渲染收的 cookie 下一轮
  // cookie.getCookie 就能拿到。
  var webCache = inj.webCache || [];
  var webSeq = 0;
  // java.startBrowser 记录待打开的可见浏览器页（去重），
  // 脚本正常跑完后 Dart 侧依次打开，不阻塞脚本结果
  var openRequests = [];
  // 相对地址按当前页 baseUrl 补全（无 baseUrl 退源站根）：
  // JS 网络出口/浏览器/webView 以前原样拿相对地址去请求，
  // 宿主与 WebView 都加载不了。协议相对 //host、根路径、
  // ./ ../ ?query 都认；已是绝对地址原样返回。
  function absUrl(u) {
    var s = String(u == null ? '' : u).trim();
    if (!s || /^https?:\/\//i.test(s) || /^(data|javascript):/i.test(s)) {
      return s;
    }
    var base = String(inj.baseUrl || inj.sourceUrl || '').trim();
    var bm = base.match(/^(https?):\/\/([^\/:?#]+(?::\d+)?)(\/[^?#]*)?/i);
    if (!bm) return s;
    var origin = bm[1].toLowerCase() + '://' + bm[2];
    if (s.substring(0, 2) === '//') return bm[1].toLowerCase() + ':' + s;
    if (s[0] === '/') return origin + s;
    var basePath = bm[3] || '/';
    if (s[0] === '?' || s[0] === '#') {
      return origin + basePath + s;
    }
    var dir = basePath.substring(0, basePath.lastIndexOf('/') + 1) || '/';
    var path = dir + s;
    var suffix = '';
    var cut = path.search(/[?#]/);
    if (cut >= 0) {
      suffix = path.substring(cut);
      path = path.substring(0, cut);
    }
    var segs = [];
    path.split('/').forEach(function (seg) {
      if (seg === '' || seg === '.') return;
      if (seg === '..') segs.pop();
      else segs.push(seg);
    });
    return origin + '/' + segs.join('/') + suffix;
  }
  // 源 header 静态表（JSON/行式）：JS 网络出口以前只带登录头
  // 与显式头，源 header 丢了（防盗链 Referer/UA 类源 ajax
  // 直接被挡）。JS 形态 header 由 Dart 侧求值后经
  // inj.sourceHeaders 注入，这里只解析静态形态。
  function sourceHeaderMap() {
    var out = {};
    if (inj.sourceHeaders && typeof inj.sourceHeaders === 'object') {
      Object.keys(inj.sourceHeaders).forEach(function (k) {
        out[k] = inj.sourceHeaders[k];
      });
      return out;
    }
    var raw = String(inj.sourceHeader || '').trim();
    if (!raw || raw.toLowerCase().indexOf('@js:') === 0 ||
        raw.indexOf('<js>') >= 0 || raw.indexOf('{{') >= 0) {
      return out;
    }
    try {
      var parsed = JSON.parse(raw);
      if (parsed && typeof parsed === 'object') {
        Object.keys(parsed).forEach(function (k) { out[k] = parsed[k]; });
        return out;
      }
    } catch (e) {}
    raw.split(/[\n;]/).forEach(function (line) {
      var i = line.indexOf(':');
      if (i > 0) {
        out[line.substring(0, i).trim()] = line.substring(i + 1).trim();
      }
    });
    return out;
  }
  // Web 请求指纹：重跑时脚本分支变了（随机/时间/ajax 结果
  // 不同），同一序号的请求可能已不是原来那个，只认序号会把
  // 旧页正文喂给新请求。指纹对不上就当未命中重新真请求，
  // Dart 侧覆盖该序号缓存。
  function webFingerprint(kind, html, url, js, title, refetch, headers) {
    var raw = [kind, url || '', html || '', js || '', title || '',
      refetch ? '1' : '0',
      headers ? JSON.stringify(headers) : ''].join('\n');
    var h = 5381;
    for (var i = 0; i < raw.length; i++) {
      h = ((h << 5) + h + raw.charCodeAt(i)) | 0;
    }
    return raw.length + ':' + (h >>> 0).toString(16);
  }
  function webCall(kind, html, url, js, title, refetch, headers) {
    var seq = webSeq++;
    var abs = absUrl(url);
    var hdrs = headers && typeof headers === 'object' ? headers : null;
    var fp = webFingerprint(kind, html, abs, js, title, refetch, hdrs);
    if (seq < webCache.length && webCache[seq] != null &&
        webCache[seq].fp === fp) {
      var hit = webCache[seq];
      if (kind === 'browser') {
        return strResponse(hit.url || abs || '', {
          content: hit.body == null ? '' : String(hit.body),
          code: 200,
          headers: {},
        });
      }
      return hit.body == null ? '' : String(hit.body);
    }
    throw {
      __legadoWeb: {
        kind: kind,
        seq: seq,
        fp: fp,
        html: html == null ? null : String(html),
        url: abs,
        js: js == null ? null : String(js),
        title: title == null ? '' : String(title),
        refetch: !!refetch,
        headers: hdrs,
      },
    };
  }
  function recordOpen(url, title) {
    var sp = splitUrlOption(String(url == null ? '' : url));
    var u = absUrl(sp.url);
    if (!/^https?:\/\//i.test(u)) return '';
    var t = title == null ? '' : String(title);
    for (var i = 0; i < openRequests.length; i++) {
      if (openRequests[i].url === u) {
        return strResponse(u, { content: '', code: 0, headers: {} });
      }
    }
    // 地址选项里的 headers 一并回传，Dart 侧开浏览器前
    // 至少把 Cookie 种进罐（可见页加载只认 cookie 罐）
    openRequests.push({
      url: u,
      title: t,
      headers: sp.opt.headers || null,
    });
    return strResponse(u, { content: '', code: 0, headers: {} });
  }
  function cookieTagOf(tag) {
    var t = String(tag == null ? '' : tag).trim();
    if (!t) t = inj.sourceUrl || '';
    var m = t.match(/^[a-z][a-z0-9+.-]*:\/\/([^\/:?#]+)/i);
    return (m ? m[1] : t).toLowerCase();
  }
  function cookiePairs(str) {
    var out = {};
    String(str || '').split(';').forEach(function (pair) {
      var i = pair.indexOf('=');
      if (i > 0) out[pair.substring(0, i).trim()] =
        pair.substring(i + 1).trim();
    });
    return out;
  }
  function pairsToCookie(map) {
    return Object.keys(map).filter(function (k) {
      return map[k] !== '' && map[k] != null;
    }).map(function (k) { return k + '=' + map[k]; }).join('; ');
  }
  function cookieForUrl(url) {
    var host = cookieTagOf(url);
    var map = {};
    // 旧单串 cookie 只发源站及子域，不发任意 host
    var sourceHost = cookieTagOf(inj.sourceUrl || '');
    if (sourceHost && (host === sourceHost ||
        host.slice(-sourceHost.length - 1) === '.' + sourceHost)) {
      map = cookiePairs(vars.__cookie || '');
    }
    Object.keys(cookies).sort(function (a, b) {
      return a.length - b.length;
    }).forEach(function (tag) {
      if (tag && (host === tag ||
          host.slice(-tag.length - 1) === '.' + tag)) {
        var p = cookiePairs(cookies[tag]);
        Object.keys(p).forEach(function (k) { map[k] = p[k]; });
      }
    });
    return pairsToCookie(map);
  }
  // 静态 Cookie 头垫底、登录罐同名覆盖合并
  function mergeJarCookie(hdrs, url) {
    var ck = cookieForUrl(url);
    if (!ck) return;
    var map = cookiePairs(hdrs.Cookie || hdrs.cookie || '');
    var jar = cookiePairs(ck);
    Object.keys(jar).forEach(function (k) { map[k] = jar[k]; });
    delete hdrs.cookie;
    hdrs.Cookie = pairsToCookie(map);
  }
  // 登录头/静态敏感头只发源站同域：规则拼出的陌生域名
  // 不带 token（与 Dart 网络层同口径）
  function hostRelatedToSource(url) {
    var host = cookieTagOf(url);
    var sourceHost = cookieTagOf(inj.sourceUrl || '');
    if (!host || !sourceHost) return false;
    return host === sourceHost ||
      host.slice(-sourceHost.length - 1) === '.' + sourceHost ||
      sourceHost.slice(-host.length - 1) === '.' + host;
  }
  function mergeLoginHeaders(hdrs, url) {
    if (!hostRelatedToSource(url)) return;
    try {
      var login = JSON.parse(vars.__loginHeader || '{}');
      Object.keys(login).forEach(function (k) { hdrs[k] = login[k]; });
    } catch (e) {}
  }
  globalThis.result = inj.result;
  globalThis.baseUrl = inj.baseUrl || '';
  globalThis.key = inj.key || '';
  globalThis.page = inj.page || 1;
  globalThis.book = inj.book || {};
  globalThis.chapter = inj.chapter || {};
  var UA = 'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36';
  // 登录信息表：普通属性 + Java Map 式 get/put 都能取
  // （连城读书 loginInfo.get("账号") 这类写法）
  function loginMap(raw) {
    var map = {};
    try { map = JSON.parse(raw || '{}'); } catch (e) { map = {}; }
    if (!map || typeof map !== 'object') map = {};
    map.get = function (k) { return map[k] == null ? null : map[k]; };
    map.put = function (k, v) { map[k] = v; };
    map.containsKey = function (k) {
      return Object.prototype.hasOwnProperty.call(map, k);
    };
    return map;
  }
  globalThis.source = {
    key: inj.sourceUrl || '',
    bookSourceName: inj.sourceName || '',
    bookSourceUrl: inj.sourceUrl || '',
    header: inj.sourceHeader || '',
    loginUrl: inj.sourceLoginUrl || '',
    getKey: function () { return inj.sourceUrl || ''; },
    getTag: function () { return inj.sourceName || ''; },
    getVariable: function () { return vars.__sourceVar || ''; },
    setVariable: function (v) { vars.__sourceVar = String(v); },
    putLoginHeader: function (v) {
      vars.__loginHeader = typeof v === 'string' ? v : JSON.stringify(v);
    },
    getLoginHeader: function () { return vars.__loginHeader || ''; },
    putLoginInfo: function (v) {
      vars.__loginInfo = typeof v === 'string' ? v : JSON.stringify(v);
    },
    getLoginInfo: function () { return vars.__loginInfo || ''; },
    getLoginInfoMap: function () { return loginMap(vars.__loginInfo); },
    getLoginHeaderMap: function () { return loginMap(vars.__loginHeader); },
    removeLoginHeader: function () { vars.__loginHeader = ''; },
    refreshExplore: function () {},
    refreshJSLib: function () {},
    putConcurrent: function () {},
    get: function (k) { return vars['source:' + k] || ''; },
    put: function (k, v) { vars['source:' + k] = String(v); },
  };
  globalThis.cookie = {
    getCookie: function (tag) {
      if (tag == null || tag === '') {
        return cookieForUrl(inj.sourceUrl || '');
      }
      return cookies[cookieTagOf(tag)] || cookieForUrl(tag);
    },
    setCookie: function (u, c) {
      var tag = c == null ? cookieTagOf('') : cookieTagOf(u);
      var value = String(c == null ? u : c);
      var map = cookiePairs(cookies[tag] || '');
      var add = cookiePairs(value);
      Object.keys(add).forEach(function (k) { map[k] = add[k]; });
      cookies[tag] = pairsToCookie(map);
    },
    removeCookie: function (tag) {
      if (tag == null || tag === '') {
        cookies = {};
        vars.__cookie = '';
      } else {
        delete cookies[cookieTagOf(tag)];
      }
    },
    getKey: function (url, key) {
      var map = cookiePairs(globalThis.cookie.getCookie(url));
      return map[String(key)] || '';
    },
    setWebCookie: function (u, c) {
      globalThis.cookie.setCookie(u, c);
    },
    mapToCookie: function (map) {
      if (!map) return '';
      if (typeof map === 'string') return map;
      return Object.keys(map).map(function (k) {
        return k + '=' + map[k];
      }).join('; ');
    },
    replaceCookie: function (cookieStr, map) {
      var out = {};
      String(cookieStr || '').split(';').forEach(function (pair) {
        var i = pair.indexOf('=');
        if (i > 0) out[pair.substring(0, i).trim()] =
          pair.substring(i + 1).trim();
      });
      if (map && typeof map === 'object') {
        Object.keys(map).forEach(function (k) { out[k] = map[k]; });
      }
      return globalThis.cookie.mapToCookie(out);
    },
  };
  globalThis.cache = {
    get: function (k) { var v = vars['cache:' + k]; return v == null ? null : v; },
    put: function (k, v) { vars['cache:' + k] = String(v); },
    delete: function (k) { delete vars['cache:' + k]; },
    getFromMemory: function (k) { var v = vars['cachem:' + k]; return v == null ? null : v; },
    putMemory: function (k, v) { vars['cachem:' + k] = String(v); },
    deleteMemory: function (k) { delete vars['cachem:' + k]; },
    getFile: function (k) { var v = vars['cachef:' + k]; return v == null ? null : v; },
    putFile: function (k, v) { vars['cachef:' + k] = String(v); },
    deleteFile: function (k) { delete vars['cachef:' + k]; },
  };
  globalThis.login = {
    getLoginInfo: function () {
      try { return JSON.parse(vars.__loginInfo || '{}'); } catch (e) { return {}; }
    },
    putLoginInfo: function (v) {
      vars.__loginInfo = typeof v === 'string' ? v : JSON.stringify(v);
    },
    getHeaderMap: function () {
      try { return JSON.parse(vars.__loginHeader || '{}'); } catch (e) { return {}; }
    },
    putHeader: function (v) {
      vars.__loginHeader = typeof v === 'string' ? v : JSON.stringify(v);
    },
  };

  // ---------- 字节/编码 ----------
  function utf8Bytes(s) {
    var out = [];
    var t = unescape(encodeURIComponent(String(s)));
    for (var i = 0; i < t.length; i++) out.push(t.charCodeAt(i) & 0xff);
    return out;
  }
  function bytesToUtf8(bytes) {
    var s = '';
    for (var i = 0; i < bytes.length; i++) {
      s += String.fromCharCode(bytes[i] & 0xff);
    }
    try { return decodeURIComponent(escape(s)); } catch (e) { return s; }
  }
  function toBytes(v) {
    if (v == null) return [];
    if (typeof v === 'string') return utf8Bytes(v);
    if (v instanceof String) return utf8Bytes(String(v));
    if (Array.isArray(v) || v instanceof Uint8Array) {
      var out = [];
      for (var i = 0; i < v.length; i++) out.push(v[i] & 0xff);
      return out;
    }
    if (v.words && typeof v.sigBytes === 'number') return wordArrayToBytes(v);
    if (v.__bytes) return v.__bytes.slice();
    return utf8Bytes(String(v));
  }
  var B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  function b64EncodeBytes(bytes) {
    var out = '';
    for (var i = 0; i < bytes.length; i += 3) {
      var a = bytes[i], b = bytes[i + 1], c = bytes[i + 2];
      out += B64[a >> 2];
      out += B64[((a & 3) << 4) | ((b || 0) >> 4)];
      out += b == null ? '=' : B64[((b & 15) << 2) | ((c || 0) >> 6)];
      out += c == null ? '=' : B64[c & 63];
    }
    return out;
  }
  function b64DecodeBytes(s) {
    var t = String(s).replace(/[^A-Za-z0-9+/=]/g, '');
    var out = [];
    for (var i = 0; i < t.length; i += 4) {
      var a = B64.indexOf(t[i]), b = B64.indexOf(t[i + 1]);
      var c = t[i + 2] === '=' ? -1 : B64.indexOf(t[i + 2]);
      var d = t[i + 3] === '=' ? -1 : B64.indexOf(t[i + 3]);
      out.push(((a << 2) | (b >> 4)) & 0xff);
      if (c >= 0) out.push((((b & 15) << 4) | (c >> 2)) & 0xff);
      if (d >= 0) out.push((((c & 3) << 6) | d) & 0xff);
    }
    return out;
  }
  function b64encode(v) {
    return b64EncodeBytes(toBytes(v));
  }
  function b64decode(s) {
    return bytesToUtf8(b64DecodeBytes(s));
  }
  function hexEncode(bytes) {
    var out = '';
    for (var i = 0; i < bytes.length; i++) {
      var h = (bytes[i] & 0xff).toString(16);
      out += h.length < 2 ? '0' + h : h;
    }
    return out;
  }
  function hexDecode(s) {
    var t = String(s).replace(/[^0-9a-fA-F]/g, '');
    var out = [];
    for (var i = 0; i + 1 < t.length; i += 2) {
      out.push(parseInt(t.substring(i, i + 2), 16));
    }
    return out;
  }

  // ---------- CryptoJS 桥 ----------
  function hasCrypto() { return typeof CryptoJS !== 'undefined'; }
  function bytesToWordArray(bytes) {
    var words = [];
    for (var i = 0; i < bytes.length; i++) {
      words[i >> 2] |= (bytes[i] & 0xff) << (24 - (i % 4) * 8);
    }
    return CryptoJS.lib.WordArray.create(words, bytes.length);
  }
  function wordArrayToBytes(wa) {
    var out = [];
    for (var i = 0; i < wa.sigBytes; i++) {
      out.push((wa.words[i >> 2] >>> (24 - (i % 4) * 8)) & 0xff);
    }
    return out;
  }
  function digestBytes(alg, bytes) {
    var a = String(alg || 'MD5').toUpperCase().replace(/[-_]/g, '');
    var fn = { MD5: 'MD5', SHA1: 'SHA1', SHA224: 'SHA224', SHA256: 'SHA256',
      SHA384: 'SHA384', SHA512: 'SHA512', SHA3: 'SHA3' }[a];
    if (!fn || !hasCrypto()) throw new Error('digest 不支持: ' + alg);
    return wordArrayToBytes(CryptoJS[fn](bytesToWordArray(bytes)));
  }
  function hmacBytes(alg, data, key) {
    var a = String(alg || 'HmacSHA256').toUpperCase().replace(/[-_]/g, '');
    a = a.replace(/^HMAC/, '');
    var fn = { MD5: 'HmacMD5', SHA1: 'HmacSHA1', SHA224: 'HmacSHA224',
      SHA256: 'HmacSHA256', SHA384: 'HmacSHA384',
      SHA512: 'HmacSHA512' }[a];
    if (!fn || !hasCrypto()) throw new Error('HMac 不支持: ' + alg);
    return wordArrayToBytes(CryptoJS[fn](
      bytesToWordArray(toBytes(data)), bytesToWordArray(toBytes(key))));
  }
  function symmetricCrypto(transformation, key, iv) {
    var parts = String(transformation || 'AES/CBC/PKCS5Padding').split('/');
    var alg = (parts[0] || 'AES').toUpperCase();
    var modeName = (parts[1] || 'CBC').toUpperCase();
    var padName = (parts[2] || 'PKCS5Padding').toUpperCase();
    var cipher = alg === 'DES' ? CryptoJS.DES
      : (alg === 'DESEDE' || alg === '3DES' || alg === 'TRIPLEDES')
        ? CryptoJS.TripleDES : CryptoJS.AES;
    var keyBytes = toBytes(key);
    var ivBytes = iv == null ? [] : toBytes(iv);
    var cfg = {
      mode: modeName === 'ECB' ? CryptoJS.mode.ECB : CryptoJS.mode.CBC,
      padding: padName.indexOf('NOPADDING') >= 0
        ? CryptoJS.pad.NoPadding : CryptoJS.pad.Pkcs7,
    };
    if (modeName !== 'ECB') cfg.iv = bytesToWordArray(ivBytes);
    function encrypt(data) {
      var r = cipher.encrypt(bytesToWordArray(toBytes(data)),
        bytesToWordArray(keyBytes), cfg);
      return wordArrayToBytes(r.ciphertext);
    }
    function decrypt(data) {
      var cp = CryptoJS.lib.CipherParams.create({
        ciphertext: bytesToWordArray(toBytes(data)),
      });
      var r = cipher.decrypt(cp, bytesToWordArray(keyBytes), cfg);
      return wordArrayToBytes(r);
    }
    return {
      encrypt: encrypt,
      decrypt: decrypt,
      encryptBase64: function (d) { return b64EncodeBytes(encrypt(d)); },
      decryptBase64: function (d) { return decrypt(b64DecodeBytes(d)); },
      decryptStr: function (d) {
        var bytes = typeof d === 'string' && /^[A-Za-z0-9+/=\s]+$/.test(d)
          && d.length % 4 === 0 ? b64DecodeBytes(d) : toBytes(d);
        return bytesToUtf8(decrypt(bytes));
      },
      encryptHex: function (d) { return hexEncode(encrypt(d)); },
      decryptHex: function (d) { return decrypt(hexDecode(d)); },
    };
  }

  // ---------- HTTP / StrResponse ----------
  function parseOption(option) {
    if (!option) return {};
    if (typeof option === 'string') {
      try { return JSON.parse(option); } catch (e) { return {}; }
    }
    return option;
  }
  function splitUrlOption(url) {
    var u = String(url);
    var idx = u.indexOf(',{');
    if (idx >= 0) {
      return { url: u.substring(0, idx), opt: parseOption(u.substring(idx + 1)) };
    }
    return { url: u, opt: {} };
  }
  function httpRaw(url, method, body, headers) {
    // 所有 JS 网络出口（java.*/jsoup/OkHttp/importScript）统一：
    // 地址先剥 ,{选项} 后缀（选项 headers/method/body 不丢，
    // jsoup/OkHttp 直传带后缀地址以前整串发出去）、相对地址
    // 按 baseUrl 补全；请求头源 header 垫底、登录头次之、
    // 选项头再之、显式头优先，最后补 cookie 罐
    var sp = splitUrlOption(String(url == null ? '' : url));
    var abs = absUrl(sp.url);
    var hdrs = sourceHeaderMap();
    if (!hostRelatedToSource(abs)) {
      Object.keys(hdrs).forEach(function (k) {
        var lk = k.toLowerCase();
        if (lk === 'cookie' || lk === 'authorization') delete hdrs[k];
      });
    }
    mergeLoginHeaders(hdrs, abs);
    Object.keys(sp.opt.headers || {}).forEach(function (k) {
      hdrs[k] = sp.opt.headers[k];
    });
    Object.keys(headers || {}).forEach(function (k) {
      hdrs[k] = headers[k];
    });
    mergeJarCookie(hdrs, abs);
    var res = _http(abs, {
      method: String(method || sp.opt.method || 'get').toLowerCase(),
      headers: hdrs,
      body: body == null
        ? (sp.opt.body == null ? null
            : typeof sp.opt.body === 'string'
              ? sp.opt.body : JSON.stringify(sp.opt.body))
        : typeof body === 'string' ? body : JSON.stringify(body),
      timeout: 20000,
    });
    return {
      content: res && res.content != null ? String(res.content) : '',
      code: res ? (res.code || 0) : 0,
      headers: (res && res.headers) || {},
    };
  }
  function httpSync(url, method, body, headers) {
    return httpRaw(url, method, body, headers).content;
  }
  // StrResponse：String 对象带 body()/headers()/header()/code()/url()/raw()，
  // 字符串用法（replace/JSON.parse/String()）与旧版兼容不 break
  function strResponse(url, raw) {
    var s = new String(raw.content);
    var hdrs = raw.headers || {};
    s.body = function () { return raw.content; };
    s.headers = function () {
      var m = {};
      Object.keys(hdrs).forEach(function (k) { m[k] = hdrs[k]; });
      m.get = function (k) {
        var lk = String(k).toLowerCase();
        for (var key in hdrs) {
          if (key.toLowerCase() === lk) return hdrs[key];
        }
        return null;
      };
      return m;
    };
    s.header = function (k) { return s.headers().get(k); };
    s.code = function () { return raw.code; };
    s.statusCode = function () { return raw.code; };
    s.url = function () { return String(url); };
    s.raw = function () {
      return {
        request: function () {
          return { url: function () { return String(url); } };
        },
        header: s.header,
        code: raw.code,
      };
    };
    return s;
  }
  function requestResponse(url, method, body, headers) {
    var sp = splitUrlOption(url);
    var opt = sp.opt;
    sp.url = absUrl(sp.url);
    var hdrs = {};
    // putLoginHeader 登录头先垫底（只发同域），显式头覆盖；
    // 源 header 与选项头在 httpRaw 统一垫底合并，这里不重复
    mergeLoginHeaders(hdrs, sp.url);
    // 选项头与显式头都带，显式头优先（以前传了显式头就
    // 把地址选项里的 headers 整表丢了）
    Object.keys(opt.headers || {}).forEach(function (k) {
      hdrs[k] = opt.headers[k];
    });
    Object.keys(headers || {}).forEach(function (k) { hdrs[k] = headers[k]; });
    mergeJarCookie(hdrs, sp.url);
    var raw = httpRaw(sp.url, method || opt.method || 'GET',
      body == null ? opt.body : body, hdrs);
    // Set-Cookie 回收进罐（enabledCookieJar 时），与普通 fetch 同罐
    if (inj.cookieJar) {
      var sc = null;
      Object.keys(raw.headers || {}).forEach(function (k) {
        if (k.toLowerCase() === 'set-cookie') sc = raw.headers[k];
      });
      if (sc) {
        var tag = cookieTagOf(sp.url);
        var map = cookiePairs(cookies[tag] || '');
        String(sc).split(/,(?=[^;,]+=)/).forEach(function (h) {
          var pair = h.split(';')[0].trim();
          var i = pair.indexOf('=');
          if (i > 0) {
            var name = pair.substring(0, i).trim();
            var value = pair.substring(i + 1).trim();
            if (value === '' || /max-age\s*=\s*0\b/i.test(h)) {
              delete map[name];
            } else {
              map[name] = value;
            }
          }
        });
        cookies[tag] = pairsToCookie(map);
      }
    }
    return strResponse(sp.url, raw);
  }

  // ---------- 繁简/章节号 ----------
  var T2S = '萬万與与東东絲丝丟丢兩两嚴严喪丧個个麼么義义烏乌樂乐喬乔習习鄉乡書书買买亂乱爭争於于虧亏亞亚產产僅仅僕仆從从倉仓儀仪們们價价眾众優优夥伙會会傘伞偉伟傳传傷伤倫伦偽伪體体餘余傭佣俠侠僥侥偵侦側侧僑侨僱雇儉俭債债傾倾償偿儲储兒儿兌兑黨党蘭兰關关興兴茲兹養养獸兽內内岡冈冊册寫写軍军農农馮冯決决況况凍冻淨净涼凉減减湊凑幾几鳳凤憑凭凱凯擊击鑿凿劉刘則则剛刚創创刪删別别劍剑劑剂勁劲動动務务勛勋勝胜勞劳勢势勸劝勻匀匯汇區区醫医華华協协單单賣卖盧卢衛卫卻却廠厂廳厅歷历厲厉壓压厭厌參参雙双發发變变敘叙疊叠號号嘆叹嘗尝國国圖图圓圆圍围園园團团聖圣場场壞坏塊块堅坚壇坛壩坝墳坟墜坠墮堕壯壮壺壶壽寿夠够夢梦夾夹奮奋獎奖奧奥妝妆婦妇媽妈學学孫孙宮宫寬宽賓宾審审將将專专尋寻對对導导層层屬属屢屡時时來来這这為为說说裡里後后點点開开關关門门問问間间聞闻閱阅閣阁闊阔長长閃闪閉闭閑闲閒闲話话該该詳详誦诵誨诲誰谁課课調调談谈請请論论諸诸諾诺謀谋謁谒謂谓謄誊謅诌車车軍军軒轩軟软進进遠远運运過过達达違违遙遥遜逊遞递適适遭遭遮遮遲迟遷迁選选遺遗遼辽邁迈還还邊边雲云電电霧雾靈灵頭头頌颂預预頑顽頒颁頓顿頗颇領领風风飛飞食食飯饭飲饮飾饰飽饱飼饲馬马馭驭鳥鸟鳩鸠鳳凤鳴鸣魚鱼魯鲁龍龙龐庞';
  function convertChars(s, reverse) {
    var map = {};
    for (var i = 0; i + 1 < T2S.length; i += 2) {
      if (reverse) map[T2S[i + 1]] = T2S[i];
      else map[T2S[i]] = T2S[i + 1];
    }
    return String(s).split('').map(function (c) { return map[c] || c; }).join('');
  }
  function toNumChapter(s) {
    var t = String(s == null ? '' : s);
    var m = t.match(/\d+/);
    var cn = t.match(/[零一二三四五六七八九十百千万两]+/);
    if (cn && (!m || cn.index < m.index)) {
      var digits = { 零: 0, 一: 1, 二: 2, 两: 2, 三: 3, 四: 4, 五: 5,
        六: 6, 七: 7, 八: 8, 九: 9 };
      var units = { 十: 10, 百: 100, 千: 1000, 万: 10000 };
      var num = 0, section = 0, cur = 0;
      var str = cn[0];
      for (var i = 0; i < str.length; i++) {
        var c = str[i];
        if (c in digits) cur = digits[c];
        else if (units[c] === 10000) {
          section = (section + cur) * 10000;
          num += section; section = 0; cur = 0;
        } else if (units[c]) {
          section += (cur || 1) * units[c];
          cur = 0;
        }
      }
      return num + section + cur;
    }
    return m ? parseInt(m[0], 10) : 0;
  }
  function randomUUID() {
    return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, function (c) {
      var r = Math.random() * 16 | 0;
      return (c === 'x' ? r : (r & 0x3 | 0x8)).toString(16);
    });
  }

  // ---------- org.jsoup 子集 ----------
  function decodeEntities(s) {
    return String(s)
      .replace(/&nbsp;/g, ' ').replace(/&amp;/g, '&')
      .replace(/&lt;/g, '<').replace(/&gt;/g, '>')
      .replace(/&quot;/g, '"').replace(/&#39;|&apos;/g, "'")
      .replace(/&#(\d+);/g, function (_, n) {
        return String.fromCharCode(parseInt(n, 10));
      });
  }
  var VOID_TAGS = { br: 1, img: 1, hr: 1, input: 1, meta: 1, link: 1,
    area: 1, base: 1, col: 1, embed: 1, source: 1, track: 1, wbr: 1 };
  function parseHtml(html) {
    var root = { tag: '#root', attrs: {}, children: [], parent: null };
    var stack = [root];
    var re = /<!--[\s\S]*?-->|<(\/?)([a-zA-Z][\w-]*)((?:\s+[\w-]+(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+))?)*)\s*(\/?)>|([^<]+)/g;
    var m;
    var src = String(html == null ? '' : html);
    while ((m = re.exec(src)) !== null) {
      if (m[5] != null) {
        stack[stack.length - 1].children.push(
          { tag: '#text', text: decodeEntities(m[5]),
            parent: stack[stack.length - 1] });
        continue;
      }
      if (!m[2]) continue;
      var tag = m[2].toLowerCase();
      if (m[1] === '/') {
        for (var i = stack.length - 1; i > 0; i--) {
          if (stack[i].tag === tag) { stack.length = i; break; }
        }
        continue;
      }
      var attrs = {};
      var attrRe = /([\w-]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+)))?/g;
      var am;
      var attrStr = m[3] || '';
      while ((am = attrRe.exec(attrStr)) !== null) {
        attrs[am[1].toLowerCase()] =
          decodeEntities(am[2] != null ? am[2]
            : am[3] != null ? am[3] : am[4] != null ? am[4] : '');
      }
      var node = { tag: tag, attrs: attrs, children: [],
        parent: stack[stack.length - 1] };
      stack[stack.length - 1].children.push(node);
      if (!VOID_TAGS[tag] && m[4] !== '/') stack.push(node);
    }
    return root;
  }
  function nodeText(node) {
    if (node.tag === '#text') return node.text;
    return node.children.map(nodeText).join('');
  }
  function nodeHtml(node) {
    if (node.tag === '#text') return node.text;
    if (node.tag === '#root') return node.children.map(nodeHtml).join('');
    var attrs = Object.keys(node.attrs).map(function (k) {
      return ' ' + k + '="' + node.attrs[k] + '"';
    }).join('');
    return '<' + node.tag + attrs + '>' +
      node.children.map(nodeHtml).join('') + '</' + node.tag + '>';
  }
  // 伪类子集与 Dart 侧默认段/@css: 同口径（jsoup 式）：
  // nth-*/first-*/last-*/only-*/empty/parent/root/link、
  // contains/containsOwn/matches/matchesOwn/has/hasOwn/not/is、
  // 集合类 eq/lt/gt/first/last/even/odd
  var PSEUDO_NAMES = {};
  ('first last eq lt gt even odd nth-child nth-last-child nth-of-type ' +
    'nth-last-of-type first-child last-child only-child first-of-type ' +
    'last-of-type only-of-type empty parent root link contains ' +
    'containsown containsdata matches matchesown has hasown not is ' +
    'where any hover visited active focus checked disabled enabled')
    .split(' ').forEach(function (n) { PSEUDO_NAMES[n] = 1; });
  var SET_PSEUDOS = { first: 1, last: 1, eq: 1, lt: 1, gt: 1, even: 1, odd: 1 };
  function splitTopLevel(s, sep) {
    var out = [], depth = 0, quote = '', start = 0;
    for (var i = 0; i < s.length; i++) {
      var c = s[i];
      if (quote) { if (c === quote) quote = ''; continue; }
      if (c === '"' || c === "'") quote = c;
      else if (c === '[' || c === '(') depth++;
      else if (c === ']' || c === ')') depth--;
      else if (depth === 0 && c === sep) {
        out.push(s.substring(start, i));
        start = i + 1;
      }
    }
    out.push(s.substring(start));
    return out;
  }
  function extractPseudos(sel) {
    var out = '', pseudos = [], bracket = 0, quote = '';
    var s = String(sel);
    for (var i = 0; i < s.length; i++) {
      var c = s[i];
      if (quote) { out += c; if (c === quote) quote = ''; continue; }
      if (c === '"' || c === "'") { quote = c; out += c; continue; }
      if (c === '[') bracket++;
      if (c === ']') bracket--;
      if (c === ':' && bracket === 0) {
        var j = i + 1;
        if (s[j] === ':') j++;
        var nm = /^[a-zA-Z][a-zA-Z-]*/.exec(s.substring(j));
        if (nm && PSEUDO_NAMES[nm[0].toLowerCase()]) {
          var k = j + nm[0].length, arg = '';
          if (s[k] === '(') {
            var depth = 0, q = '', argStart = k + 1;
            while (k < s.length) {
              var ch = s[k];
              if (q) { if (ch === q) q = ''; }
              else if (ch === '"' || ch === "'") q = ch;
              else if (ch === '(') depth++;
              else if (ch === ')') { depth--; if (depth === 0) break; }
              k++;
            }
            arg = s.substring(argStart, k);
            if (k < s.length) k++;
          }
          arg = arg.trim();
          if (arg.length >= 2 &&
              ((arg[0] === '"' && arg[arg.length - 1] === '"') ||
               (arg[0] === "'" && arg[arg.length - 1] === "'"))) {
            arg = arg.substring(1, arg.length - 1);
          }
          pseudos.push([nm[0].toLowerCase(), arg]);
          i = k - 1;
          continue;
        }
      }
      out += c;
    }
    return { rest: out, pseudos: pseudos };
  }
  function elementSiblings(node, ofType) {
    if (!node.parent) return [node];
    var sib = node.parent.children.filter(function (c) {
      return c.tag !== '#text';
    });
    return ofType
      ? sib.filter(function (c) { return c.tag === node.tag; })
      : sib;
  }
  function nthMatches(arg, pos) {
    var a = String(arg).trim().toLowerCase().replace(/\s+/g, '');
    if (a === 'odd') return pos % 2 === 1;
    if (a === 'even') return pos % 2 === 0;
    if (/^[+-]?\d+$/.test(a)) return pos === parseInt(a, 10);
    var m = /^([+-]?\d*)n([+-]\d+)?$/.exec(a);
    if (!m) return false;
    var coef = m[1] === '' || m[1] === '+' ? 1
      : m[1] === '-' ? -1 : parseInt(m[1], 10);
    var offset = m[2] ? parseInt(m[2], 10) : 0;
    if (coef === 0) return pos === offset;
    var diff = pos - offset;
    return diff % coef === 0 && diff / coef >= 0;
  }
  function ownTextOf(node) {
    return node.children.filter(function (c) { return c.tag === '#text'; })
      .map(function (c) { return c.text; }).join('').trim();
  }
  function pseudoMatches(node, name, arg) {
    var sib;
    switch (name) {
      case 'nth-child':
        return nthMatches(arg, elementSiblings(node).indexOf(node) + 1);
      case 'nth-last-child':
        sib = elementSiblings(node);
        return nthMatches(arg, sib.length - sib.indexOf(node));
      case 'nth-of-type':
        return nthMatches(arg, elementSiblings(node, true).indexOf(node) + 1);
      case 'nth-last-of-type':
        sib = elementSiblings(node, true);
        return nthMatches(arg, sib.length - sib.indexOf(node));
      case 'first-child': return elementSiblings(node)[0] === node;
      case 'last-child':
        sib = elementSiblings(node);
        return sib[sib.length - 1] === node;
      case 'only-child': return elementSiblings(node).length === 1;
      case 'first-of-type': return elementSiblings(node, true)[0] === node;
      case 'last-of-type':
        sib = elementSiblings(node, true);
        return sib[sib.length - 1] === node;
      case 'only-of-type': return elementSiblings(node, true).length === 1;
      case 'empty':
        return node.children.filter(function (c) {
          return c.tag !== '#text';
        }).length === 0 && nodeText(node).trim() === '';
      case 'parent':
        return node.children.length > 0 && nodeText(node).trim() !== '' ||
          node.children.some(function (c) { return c.tag !== '#text'; });
      case 'root': return !node.parent || node.parent.tag === '#root';
      case 'link': return node.tag === 'a' && node.attrs.href != null;
      case 'contains': case 'containsdata':
        return nodeText(node).indexOf(arg) >= 0;
      case 'containsown': return ownTextOf(node).indexOf(arg) >= 0;
      case 'matches': case 'matchesown':
        try {
          var flags = '';
          var pat = String(arg).replace(/\(\?([a-z]+)\)/g, function (_, f) {
            if (f.indexOf('i') >= 0) flags += 'i';
            if (f.indexOf('s') >= 0) flags += 's';
            if (f.indexOf('m') >= 0) flags += 'm';
            return '';
          });
          return new RegExp(pat, flags).test(
            name === 'matches' ? nodeText(node) : ownTextOf(node));
        } catch (e) { return false; }
      case 'has': return selectNodes(node, arg).length > 0;
      case 'hasown':
        return node.children.some(function (c) {
          return c.tag !== '#text' && matchesSelector(c, arg);
        });
      case 'not': return !matchesSelector(node, arg);
      case 'is': case 'where': case 'any':
        return matchesSelector(node, arg);
      default: return true;
    }
  }
  function applyPseudos(pool, pseudos) {
    var cur = pool;
    pseudos.forEach(function (p) {
      if (!cur.length) return;
      var name = p[0], arg = p[1];
      if (name === 'first') cur = cur.slice(0, 1);
      else if (name === 'last') cur = cur.slice(cur.length - 1);
      else if (name === 'even') {
        cur = cur.filter(function (_, i) { return i % 2 === 0; });
      } else if (name === 'odd') {
        cur = cur.filter(function (_, i) { return i % 2 === 1; });
      } else if (name === 'eq' || name === 'lt' || name === 'gt') {
        var n = parseInt(arg, 10) || 0;
        var idx = n < 0 ? cur.length + n : n;
        if (name === 'eq') {
          cur = idx >= 0 && idx < cur.length ? [cur[idx]] : [];
        } else if (name === 'lt') {
          cur = cur.slice(0, Math.max(0, Math.min(idx, cur.length)));
        } else {
          cur = cur.slice(Math.max(0, Math.min(idx + 1, cur.length)));
        }
      } else {
        cur = cur.filter(function (node) {
          return pseudoMatches(node, name, arg);
        });
      }
    });
    return cur;
  }
  function matchesSelector(node, selector) {
    return splitTopLevel(String(selector), ',').some(function (group) {
      var steps = splitCombinatorSteps(group.trim());
      return steps.length > 0 &&
        matchesChain(node, steps, steps.length - 1);
    });
  }
  function matchesChain(node, steps, idx) {
    var ex = extractPseudos(steps[idx][1]);
    if (!matchSimple(node, ex.rest)) return false;
    var perElement = ex.pseudos.filter(function (p) {
      return !SET_PSEUDOS[p[0]];
    });
    if (!applyPseudos([node], perElement).length) return false;
    if (idx === 0) return true;
    var comb = steps[idx][0];
    if (comb === '>') {
      return !!node.parent && node.parent.tag !== '#root' &&
        matchesChain(node.parent, steps, idx - 1);
    }
    if (comb === '+' || comb === '~') {
      var sib = elementSiblings(node);
      var i = sib.indexOf(node);
      if (comb === '+') {
        return i > 0 && matchesChain(sib[i - 1], steps, idx - 1);
      }
      for (var j = 0; j < i; j++) {
        if (matchesChain(sib[j], steps, idx - 1)) return true;
      }
      return false;
    }
    var parent = node.parent;
    while (parent && parent.tag !== '#root') {
      if (matchesChain(parent, steps, idx - 1)) return true;
      parent = parent.parent;
    }
    return false;
  }
  function splitCombinatorSteps(segment) {
    var out = [], depth = 0, quote = '', comb = ' ', start = 0;
    function isComb(c) { return c === '>' || c === '+' || c === '~'; }
    function push(end) {
      var simple = segment.substring(start, end).trim();
      if (simple) out.push([comb, simple]);
    }
    for (var i = 0; i < segment.length; i++) {
      var c = segment[i];
      if (quote) { if (c === quote) quote = ''; continue; }
      if (c === '"' || c === "'") quote = c;
      else if (c === '[' || c === '(') depth++;
      else if (c === ']' || c === ')') depth--;
      else if (depth === 0 && isComb(c)) {
        push(i);
        comb = c;
        start = i + 1;
      } else if (depth === 0 && c === ' ') {
        var j = i;
        while (j < segment.length && segment[j] === ' ') j++;
        if (j < segment.length && isComb(segment[j])) { i = j - 1; continue; }
        push(i);
        comb = ' ';
        start = j;
        i = j - 1;
      }
    }
    push(segment.length);
    return out;
  }
  function matchSimple(node, sel) {
    if (node.tag === '#text' || node.tag === '#root') return false;
    var rest = extractPseudos(sel).rest.trim();
    // 属性过滤手动扫括号，~= 正则值带 [23] 字符类不被 ] 截断
    var attrFilters = [];
    var buf = '';
    for (var i = 0; i < rest.length; i++) {
      if (rest[i] === '[') {
        var depth = 0, quote = '', j = i;
        while (j < rest.length) {
          var ch = rest[j];
          if (quote) { if (ch === quote) quote = ''; }
          else if (ch === '"' || ch === "'") quote = ch;
          else if (ch === '[') depth++;
          else if (ch === ']') { depth--; if (depth === 0) break; }
          j++;
        }
        if (j < rest.length) {
          var inside = rest.substring(i + 1, j);
          var am = /^([\w:-]+)\s*([*^$~|!]?=)?\s*(?:"([^"]*)"|'([^']*)'|([\s\S]*?))?\s*[isIS]?$/
            .exec(inside);
          if (am) {
            attrFilters.push([am[1].toLowerCase(), am[2] || '',
              (am[3] != null ? am[3] : am[4] != null ? am[4]
                : am[5] || '').trim()]);
            i = j;
            continue;
          }
        }
      }
      buf += rest[i];
    }
    rest = buf;
    var tagM = rest.match(/^[a-zA-Z][\w-]*/);
    if (tagM) {
      if (node.tag !== tagM[0].toLowerCase()) return false;
      rest = rest.substring(tagM[0].length);
    } else if (rest[0] === '*') {
      rest = rest.substring(1);
    }
    var re = /([.#])([\w-]+)/g;
    var m;
    while ((m = re.exec(rest)) !== null) {
      if (m[1] === '.') {
        var cls = (node.attrs.class || '').split(/\s+/);
        if (cls.indexOf(m[2]) < 0) return false;
      } else if (node.attrs.id !== m[2]) {
        return false;
      }
    }
    for (var f = 0; f < attrFilters.length; f++) {
      var name = attrFilters[f][0];
      var op = attrFilters[f][1];
      var want = attrFilters[f][2];
      var v = node.attrs[name];
      if (op === '!=') {
        if (v === want) return false;
        continue;
      }
      if (v == null) return false;
      if (op === '=' && v !== want) return false;
      if (op === '*=' && v.indexOf(want) < 0) return false;
      if (op === '^=' && v.indexOf(want) !== 0) return false;
      if (op === '$=' &&
          v.substring(v.length - want.length) !== want) return false;
      if (op === '~=') {
        var ok = false;
        try { ok = new RegExp(want).test(v); }
        catch (e) { ok = v.indexOf(want) >= 0; }
        if (!ok) return false;
      }
      if (op === '|=' && v !== want && v.indexOf(want + '-') !== 0) {
        return false;
      }
    }
    return true;
  }
  function descendants(node, out) {
    node.children.forEach(function (c) {
      if (c.tag !== '#text') { out.push(c); descendants(c, out); }
    });
    return out;
  }
  function selectNodes(scope, selector) {
    var results = [];
    splitTopLevel(String(selector), ',').forEach(function (part) {
      var cur = [scope];
      splitCombinatorSteps(part.trim()).forEach(function (step) {
        var comb = step[0], sel = step[1];
        var ex = extractPseudos(sel);
        var next = [];
        cur.forEach(function (base) {
          var pool;
          if (comb === '>') {
            pool = base.children.filter(function (c) {
              return c.tag !== '#text';
            });
          } else if (comb === '+' || comb === '~') {
            var sib = elementSiblings(base);
            var i = sib.indexOf(base);
            pool = comb === '+'
              ? (i >= 0 && i + 1 < sib.length ? [sib[i + 1]] : [])
              : sib.slice(i + 1);
          } else {
            pool = descendants(base, []);
          }
          pool = pool.filter(function (n) {
            return matchSimple(n, ex.rest);
          });
          applyPseudos(pool, ex.pseudos).forEach(function (n) {
            if (next.indexOf(n) < 0) next.push(n);
          });
        });
        cur = next;
      });
      cur.forEach(function (n) {
        if (results.indexOf(n) < 0) results.push(n);
      });
    });
    return results;
  }
  function wrapElement(node) {
    if (!node) return null;
    var el = {
      __node: node,
      text: function (v) {
        if (v != null) {
          node.children = [{ tag: '#text', text: String(v), parent: node }];
          return el;
        }
        return nodeText(node).replace(/\s+/g, ' ').trim();
      },
      ownText: function () { return ownTextOf(node); },
      html: function (v) {
        if (v != null) {
          var frag = parseHtml(String(v));
          node.children = frag.children;
          node.children.forEach(function (c) { c.parent = node; });
          return el;
        }
        return node.children.map(nodeHtml).join('');
      },
      outerHtml: function () { return nodeHtml(node); },
      attr: function (name, v) {
        var key = String(name).toLowerCase();
        if (v != null) { node.attrs[key] = String(v); return el; }
        return node.attrs[key] || '';
      },
      hasAttr: function (name) {
        return node.attrs[String(name).toLowerCase()] != null;
      },
      removeAttr: function (name) {
        delete node.attrs[String(name).toLowerCase()];
        return el;
      },
      hasClass: function (cls) {
        return (node.attrs.class || '').split(/\s+/).indexOf(cls) >= 0;
      },
      addClass: function (cls) {
        if (!el.hasClass(cls)) {
          node.attrs.class = ((node.attrs.class || '') + ' ' + cls).trim();
        }
        return el;
      },
      removeClass: function (cls) {
        node.attrs.class = (node.attrs.class || '').split(/\s+/)
          .filter(function (c) { return c && c !== cls; }).join(' ');
        return el;
      },
      remove: function () {
        if (node.parent) {
          var i = node.parent.children.indexOf(node);
          if (i >= 0) node.parent.children.splice(i, 1);
        }
        return el;
      },
      tagName: function () { return node.tag; },
      className: function () { return node.attrs.class || ''; },
      id: function () { return node.attrs.id || ''; },
      select: function (sel) { return wrapElements(selectNodes(node, sel)); },
      getElementsByTag: function (tag) {
        return wrapElements(selectNodes(node, String(tag)));
      },
      getElementsByClass: function (cls) {
        return wrapElements(selectNodes(node, '.' + cls));
      },
      getElementById: function (id) {
        var found = selectNodes(node, '#' + id);
        return found.length ? wrapElement(found[0]) : null;
      },
      children: function () {
        return wrapElements(node.children.filter(
          function (c) { return c.tag !== '#text'; }));
      },
      firstElementChild: function () {
        var kids = node.children.filter(function (c) {
          return c.tag !== '#text';
        });
        return kids.length ? wrapElement(kids[0]) : null;
      },
      lastElementChild: function () {
        var kids = node.children.filter(function (c) {
          return c.tag !== '#text';
        });
        return kids.length ? wrapElement(kids[kids.length - 1]) : null;
      },
      parent: function () {
        return node.parent && node.parent.tag !== '#root'
          ? wrapElement(node.parent) : null;
      },
      nextElementSibling: function () {
        var sib = elementSiblings(node);
        var i = sib.indexOf(node);
        return i >= 0 && i + 1 < sib.length ? wrapElement(sib[i + 1]) : null;
      },
      previousElementSibling: function () {
        var sib = elementSiblings(node);
        var i = sib.indexOf(node);
        return i > 0 ? wrapElement(sib[i - 1]) : null;
      },
      toString: function () { return nodeHtml(node); },
    };
    return el;
  }
  function wrapElements(nodes) {
    var arr = nodes.map(wrapElement);
    arr.first = function () { return arr.length ? arr[0] : null; };
    arr.last = function () { return arr.length ? arr[arr.length - 1] : null; };
    arr.text = function () {
      return arr.map(function (e) { return e.text(); }).join(' ');
    };
    arr.attr = function (name) { return arr.length ? arr[0].attr(name) : ''; };
    arr.html = function () { return arr.length ? arr[0].html() : ''; };
    arr.eachText = function () {
      return arr.map(function (e) { return e.text(); });
    };
    arr.ownText = function () {
      return arr.map(function (e) { return e.ownText(); }).join(' ');
    };
    arr.outerHtml = function () {
      return arr.map(function (e) { return e.outerHtml(); }).join('\n');
    };
    arr.select = function (sel) {
      var out = [];
      arr.forEach(function (e) {
        e.select(sel).forEach(function (n) {
          if (out.indexOf(n.__node) < 0) out.push(n.__node);
        });
      });
      return wrapElements(out);
    };
    arr.remove = function () {
      arr.forEach(function (e) { e.remove(); });
      return arr;
    };
    arr.hasClass = function (cls) {
      return arr.some(function (e) { return e.hasClass(cls); });
    };
    arr.size = function () { return arr.length; };
    arr.isEmpty = function () { return arr.length === 0; };
    arr.toArray = function () { return arr.slice(); };
    return arr;
  }
  function wrapDocument(root, url) {
    var doc = wrapElement(root);
    doc.select = function (sel) { return wrapElements(selectNodes(root, sel)); };
    doc.body = function () {
      var b = selectNodes(root, 'body');
      return b.length ? wrapElement(b[0]) : doc;
    };
    doc.title = function () {
      var t = selectNodes(root, 'title');
      return t.length ? nodeText(t[0]).trim() : '';
    };
    doc.text = function () {
      return nodeText(root).replace(/\s+/g, ' ').trim();
    };
    doc.html = function () { return root.children.map(nodeHtml).join(''); };
    doc.outerHtml = function () { return doc.html(); };
    doc.toString = function () { return doc.html(); };
    doc.location = function () { return url || ''; };
    return doc;
  }
  // 元素 HTML -> 元素对象（java.getElements/getElement/result 用）；
  // 单元素片段包该元素，整页/多节点包文档，纯文本/JSON 原样保真
  function elementFromHtml(html) {
    var s = String(html == null ? '' : html);
    if (s.trim().charAt(0) !== '<') return wrapRawText(s);
    var root = parseHtml(s);
    var elems = root.children.filter(function (c) {
      return c.tag !== '#text';
    });
    var texts = root.children.filter(function (c) {
      return c.tag === '#text' && c.text.trim() !== '';
    });
    if (elems.length === 1 && texts.length === 0) {
      return wrapElement(elems[0]);
    }
    return wrapDocument(root, '');
  }
  function wrapRawText(s) {
    var empty = function () { return wrapElements([]); };
    return {
      __raw: s,
      text: function () { return s; },
      ownText: function () { return s; },
      html: function () { return s; },
      outerHtml: function () { return s; },
      attr: function () { return ''; },
      hasAttr: function () { return false; },
      hasClass: function () { return false; },
      tagName: function () { return ''; },
      className: function () { return ''; },
      id: function () { return ''; },
      select: empty,
      children: empty,
      parent: function () { return null; },
      remove: function () { return this; },
      toString: function () { return s; },
    };
  }
  function wrapElementsFromHtml(list) {
    var arr = wrapElements([]);
    (list || []).forEach(function (html) {
      arr.push(elementFromHtml(html));
    });
    return arr;
  }
  // Dart 侧 result 标记 {__legadoElement: html} -> 元素对象；
  // 列表逐项包，字符串/JSON 原样（result.replace 等旧用法不破）
  function wrapResultValue(v) {
    if (v && typeof v === 'object' && !Array.isArray(v) &&
        typeof v.__legadoElement === 'string') {
      return elementFromHtml(v.__legadoElement);
    }
    if (Array.isArray(v)) {
      var hasElement = v.some(function (e) {
        return e && typeof e === 'object' &&
          typeof e.__legadoElement === 'string';
      });
      if (!hasElement) return v;
      var arr = v.map(function (e) { return wrapResultValue(e); });
      var nodes = arr.filter(function (e) { return e && e.__node; })
        .map(function (e) { return e.__node; });
      var wrapped = wrapElements(nodes);
      arr.forEach(function (e, i) { wrapped[i] = e; });
      wrapped.length = arr.length;
      return wrapped;
    }
    return v;
  }
  globalThis.result = wrapResultValue(inj.result);
  // JS 返回元素/元素集时序列化回 HTML 给 Dart（防 __node 循环引用）
  function serializeResult(v) {
    if (v instanceof String) return String(v);
    if (v && typeof v === 'object') {
      if (v.__node && typeof v.outerHtml === 'function') {
        return v.outerHtml();
      }
      if (typeof v.__raw === 'string') return v.__raw;
      if (Array.isArray(v)) return v.map(serializeResult);
      var out = {};
      Object.keys(v).forEach(function (k) {
        var val = v[k];
        if (typeof val !== 'function') out[k] = serializeResult(val);
      });
      return out;
    }
    return v;
  }
  var Jsoup = {
    parse: function (html, baseUri) {
      return wrapDocument(parseHtml(html), baseUri || '');
    },
    connect: function (url) {
      var hdrs = {}, method = 'GET', body = null;
      var conn = {
        header: function (k, v) { hdrs[k] = v; return conn; },
        headers: function (m) {
          Object.keys(m || {}).forEach(function (k) { hdrs[k] = m[k]; });
          return conn;
        },
        method: function (m) { method = String(m); return conn; },
        data: function (k, v) {
          body = (body ? body + '&' : '') +
            encodeURIComponent(k) + '=' + encodeURIComponent(v);
          return conn;
        },
        requestBody: function (b) { body = String(b); return conn; },
        timeout: function () { return conn; },
        ignoreContentType: function () { return conn; },
        ignoreHttpErrors: function () { return conn; },
        userAgent: function (ua) { hdrs['User-Agent'] = ua; return conn; },
        referrer: function (r) { hdrs.Referer = r; return conn; },
        cookie: function (k, v) {
          hdrs.Cookie = (hdrs.Cookie ? hdrs.Cookie + '; ' : '') + k + '=' + v;
          return conn;
        },
        execute: function () {
          var raw = httpRaw(url, method, body, hdrs);
          return {
            body: function () { return raw.content; },
            statusCode: function () { return raw.code; },
            header: function (k) {
              var lk = String(k).toLowerCase();
              for (var key in raw.headers) {
                if (key.toLowerCase() === lk) return raw.headers[key];
              }
              return null;
            },
            parse: function () {
              return wrapDocument(parseHtml(raw.content), String(url));
            },
          };
        },
        get: function () {
          method = 'GET';
          return wrapDocument(parseHtml(httpRaw(url, method, null, hdrs).content),
            String(url));
        },
        post: function () {
          method = 'POST';
          return wrapDocument(parseHtml(httpRaw(url, method, body, hdrs).content),
            String(url));
        },
      };
      return conn;
    },
  };

  // ---------- Java 类垫片 ----------
  function JString(v, charset) {
    if (v == null) return new String('');
    if (Array.isArray(v) || v instanceof Uint8Array) {
      return new String(bytesToUtf8(toBytes(v)));
    }
    return new String(String(v));
  }
  JString.valueOf = function (v) { return String(v); };
  JString.format = function (fmt) {
    var args = Array.prototype.slice.call(arguments, 1);
    var i = 0;
    return String(fmt).replace(/%[sd]/g, function () {
      return String(args[i++]);
    });
  };
  function SecretKeySpec(bytes, alg) {
    return { __bytes: toBytes(bytes), algorithm: alg || '',
      getEncoded: function () { return toBytes(bytes); },
      getAlgorithm: function () { return alg || ''; } };
  }
  function IvParameterSpec(bytes) {
    return { __bytes: toBytes(bytes),
      getIV: function () { return toBytes(bytes); } };
  }
  var Cipher = {
    ENCRYPT_MODE: 1, DECRYPT_MODE: 2,
    getInstance: function (transformation) {
      var mode = 1, key = null, iv = null;
      return {
        init: function (m, k, ivSpec) {
          mode = m; key = k; iv = ivSpec;
        },
        doFinal: function (data) {
          var c = symmetricCrypto(transformation,
            key ? key.__bytes : [], iv ? iv.__bytes : null);
          return mode === 2 ? c.decrypt(data) : c.encrypt(data);
        },
      };
    },
  };
  var Mac = {
    getInstance: function (alg) {
      var key = null;
      return {
        init: function (k) { key = k; },
        doFinal: function (data) {
          return hmacBytes(alg, data, key ? key.__bytes : []);
        },
      };
    },
  };
  var MessageDigest = {
    getInstance: function (alg) {
      var buf = [];
      return {
        update: function (data) { buf = buf.concat(toBytes(data)); },
        digest: function (data) {
          if (data != null) buf = buf.concat(toBytes(data));
          return digestBytes(alg, buf);
        },
      };
    },
  };
  var AndroidBase64 = {
    DEFAULT: 0, NO_WRAP: 2, URL_SAFE: 8,
    encodeToString: function (bytes) { return b64EncodeBytes(toBytes(bytes)); },
    encode: function (bytes) { return utf8Bytes(b64EncodeBytes(toBytes(bytes))); },
    decode: function (s) { return b64DecodeBytes(String(s)); },
  };
  var JavaUtilBase64 = {
    getEncoder: function () {
      return { encodeToString: function (b) {
        return b64EncodeBytes(toBytes(b)); } };
    },
    getDecoder: function () {
      return { decode: function (s) { return b64DecodeBytes(String(s)); } };
    },
    getMimeEncoder: function () { return JavaUtilBase64.getEncoder(); },
    getMimeDecoder: function () { return JavaUtilBase64.getDecoder(); },
  };
  function HashMap() {
    var store = {};
    var map = {
      put: function (k, v) { store[k] = v; map[k] = v; return v; },
      get: function (k) { return k in store ? store[k] : null; },
      containsKey: function (k) { return k in store; },
      remove: function (k) { var v = store[k]; delete store[k]; delete map[k]; return v; },
      keySet: function () { return Object.keys(store); },
      values: function () {
        return Object.keys(store).map(function (k) { return store[k]; });
      },
      size: function () { return Object.keys(store).length; },
      isEmpty: function () { return Object.keys(store).length === 0; },
      putAll: function (m) {
        Object.keys(m || {}).forEach(function (k) { map.put(k, m[k]); });
      },
      toString: function () { return JSON.stringify(store); },
    };
    return map;
  }
  function ArrayList() {
    var arr = [];
    arr.add = function (v) { arr.push(v); return true; };
    arr.get = function (i) { return arr[i]; };
    arr.size = function () { return arr.length; };
    arr.isEmpty = function () { return arr.length === 0; };
    arr.contains = function (v) { return arr.indexOf(v) >= 0; };
    arr.toArray = function () { return arr.slice(); };
    return arr;
  }
  function StringBuilder(init) {
    var s = init == null ? '' : String(init);
    return {
      append: function (v) { s += String(v); return this; },
      toString: function () { return s; },
      length: function () { return s.length; },
    };
  }
  var System = {
    currentTimeMillis: function () { return Date.now(); },
    nanoTime: function () { return Date.now() * 1000000; },
    getProperty: function (k) {
      return { 'os.name': 'Android', 'java.version': '17' }[k] || '';
    },
    out: { println: function () {} },
  };
  var UUID = {
    randomUUID: function () {
      var id = randomUUID();
      return { toString: function () { return id; } };
    },
    fromString: function (s) {
      return { toString: function () { return String(s); } };
    },
  };
  var TextUtils = {
    isEmpty: function (s) { return s == null || String(s).length === 0; },
    join: function (delim, arr) { return (arr || []).join(delim); },
    equals: function (a, b) { return String(a) === String(b); },
  };
  var Build = {
    MODEL: 'Pixel 7', MANUFACTURER: 'Google', BRAND: 'google',
    DEVICE: 'panther', PRODUCT: 'panther', HARDWARE: 'panther',
    VERSION: { SDK_INT: 33, RELEASE: '13' },
  };
  var Charset = {
    forName: function (name) {
      return { name: function () { return String(name); },
        toString: function () { return String(name); } };
    },
    defaultCharset: function () { return Charset.forName('UTF-8'); },
  };
  var URLEncoder = {
    encode: function (s) {
      return encodeURIComponent(String(s)).replace(/%20/g, '+');
    },
  };
  var URLDecoder = {
    decode: function (s) {
      return decodeURIComponent(String(s).replace(/\+/g, '%20'));
    },
  };
  var Integer = {
    parseInt: function (s) { return parseInt(String(s), 10); },
    valueOf: function (s) { return parseInt(String(s), 10); },
    toString: function (n, radix) { return Number(n).toString(radix || 10); },
  };
  var ZipUtil = {
    unGzip: function (bytes) {
      if (typeof pako !== 'undefined') {
        return Array.prototype.slice.call(pako.ungzip(new Uint8Array(toBytes(bytes))));
      }
      throw new Error('unGzip 不可用');
    },
    gzip: function (bytes) {
      if (typeof pako !== 'undefined') {
        return Array.prototype.slice.call(pako.gzip(new Uint8Array(toBytes(bytes))));
      }
      throw new Error('gzip 不可用');
    },
  };
  var HexUtil = {
    encodeHexStr: function (v) { return hexEncode(toBytes(v)); },
    decodeHex: function (s) { return hexDecode(s); },
    decodeHexStr: function (s) { return bytesToUtf8(hexDecode(s)); },
  };
  var DigestUtil = {
    md5Hex: function (v) { return hexEncode(digestBytes('MD5', toBytes(v))); },
    sha1Hex: function (v) { return hexEncode(digestBytes('SHA1', toBytes(v))); },
    sha256Hex: function (v) {
      return hexEncode(digestBytes('SHA256', toBytes(v)));
    },
  };
  var StrUtil = {
    isEmpty: TextUtils.isEmpty,
    isBlank: function (s) { return s == null || String(s).trim() === ''; },
    format: JString.format,
  };
  // OkHttp 最小版
  function OkHttpClient() {
    return {
      newCall: function (request) {
        return {
          execute: function () {
            var raw = httpRaw(request.url, request.method,
              request.body, request.headers);
            return {
              code: function () { return raw.code; },
              isSuccessful: function () { return raw.code >= 200 && raw.code < 300; },
              header: function (k) {
                var lk = String(k).toLowerCase();
                for (var key in raw.headers) {
                  if (key.toLowerCase() === lk) return raw.headers[key];
                }
                return null;
              },
              body: function () {
                return { string: function () { return raw.content; },
                  bytes: function () { return utf8Bytes(raw.content); } };
              },
            };
          },
        };
      },
    };
  }
  OkHttpClient.Builder = function () {
    var b = { build: function () { return OkHttpClient(); } };
    ['connectTimeout', 'readTimeout', 'writeTimeout', 'addInterceptor',
      'proxy', 'sslSocketFactory', 'hostnameVerifier'].forEach(function (m) {
      b[m] = function () { return b; };
    });
    return b;
  };
  var OkRequest = {
    Builder: function () {
      var req = { url: '', method: 'GET', headers: {}, body: null };
      var b = {
        url: function (u) { req.url = String(u); return b; },
        header: function (k, v) { req.headers[k] = v; return b; },
        addHeader: function (k, v) { req.headers[k] = v; return b; },
        headers: function (m) {
          Object.keys(m || {}).forEach(function (k) { req.headers[k] = m[k]; });
          return b;
        },
        get: function () { req.method = 'GET'; return b; },
        post: function (body) {
          req.method = 'POST';
          req.body = body && body.__content != null ? body.__content : String(body);
          return b;
        },
        put: function (body) {
          req.method = 'PUT';
          req.body = body && body.__content != null ? body.__content : String(body);
          return b;
        },
        method: function (m, body) {
          req.method = String(m);
          if (body != null) {
            req.body = body.__content != null ? body.__content : String(body);
          }
          return b;
        },
        build: function () { return req; },
      };
      return b;
    },
  };
  var MediaType = {
    parse: function (s) { return { toString: function () { return String(s); } }; },
    get: function (s) { return MediaType.parse(s); },
  };
  var RequestBody = {
    create: function (a, b) {
      var content = typeof a === 'string' ? a : b;
      return { __content: content == null ? '' : String(content) };
    },
  };
  var Headers = {
    of: function (m) { return m || {}; },
  };

  var PACKAGES = {
    'java.lang': { String: JString, System: System, Integer: Integer,
      Long: Integer, StringBuilder: StringBuilder, Math: Math,
      Thread: { sleep: function () {} }, Object: Object },
    'java.util': { UUID: UUID, Base64: JavaUtilBase64,
      LinkedHashMap: HashMap, HashMap: HashMap, ArrayList: ArrayList,
      Date: Date, Arrays: { asList: function () {
        return Array.prototype.slice.call(arguments); } } },
    'java.nio.charset': { Charset: Charset },
    'java.net': { URLEncoder: URLEncoder, URLDecoder: URLDecoder },
    'java.security': { MessageDigest: MessageDigest },
    'javax.crypto': { Cipher: Cipher, Mac: Mac },
    'javax.crypto.spec': { SecretKeySpec: SecretKeySpec,
      IvParameterSpec: IvParameterSpec },
    'android.text': { TextUtils: TextUtils },
    'android.os': { Build: Build },
    'android.util': { Base64: AndroidBase64 },
    'org.jsoup': { Jsoup: Jsoup,
      Connection: { Method: { GET: 'GET', POST: 'POST', PUT: 'PUT',
        DELETE: 'DELETE', HEAD: 'HEAD' } } },
    'cn.hutool.core.util': { ZipUtil: ZipUtil, StrUtil: StrUtil,
      HexUtil: HexUtil },
    'cn.hutool.core.codec': { Base64: {
      encode: function (v) { return b64EncodeBytes(toBytes(v)); },
      decode: function (s) { return b64DecodeBytes(String(s)); },
      decodeStr: function (s) { return b64decode(s); } } },
    'cn.hutool.crypto.digest': { DigestUtil: DigestUtil },
    'okhttp3': { OkHttpClient: OkHttpClient, Request: OkRequest,
      MediaType: MediaType, RequestBody: RequestBody, Headers: Headers },
  };
  function packageObject(path) {
    var obj = {};
    Object.keys(PACKAGES).forEach(function (p) {
      if (p === path) {
        Object.keys(PACKAGES[p]).forEach(function (k) { obj[k] = PACKAGES[p][k]; });
      } else if (path === '' || p.indexOf(path + '.') === 0) {
        var rest = path === '' ? p : p.substring(path.length + 1);
        var next = rest.split('.')[0];
        if (!obj[next]) {
          obj[next] = packageObject(path === '' ? next : path + '.' + next);
        }
      }
    });
    return obj;
  }
  globalThis.Packages = packageObject('');
  globalThis.org = { jsoup: { Jsoup: Jsoup,
    Connection: PACKAGES['org.jsoup'].Connection } };
  globalThis.JavaImporter = function () {
    var importer = {};
    importer.importPackage = function () {
      for (var i = 0; i < arguments.length; i++) {
        var pkg = arguments[i];
        Object.keys(pkg || {}).forEach(function (k) {
          if (typeof pkg[k] !== 'object' || pkg[k] === null ||
              !PACKAGES['x']) {
            importer[k] = pkg[k];
          }
        });
      }
      return importer;
    };
    importer.importClass = function () {
      for (var i = 0; i < arguments.length; i++) {
        var cls = arguments[i];
        if (cls && cls.name) importer[cls.name] = cls;
      }
      return importer;
    };
    return importer;
  };

  // ---------- java.* ----------
  globalThis.java = {
    ajax: function (url) {
      // 走 requestResponse：带 cookie/登录头并回收 Set-Cookie，
      // 返回 StrResponse（字符串用法兼容）
      return requestResponse(url, null, null, null);
    },
    ajaxAll: function (urls) {
      return (urls || []).map(function (u) {
        return requestResponse(u, null, null, null);
      });
    },
    ajaxTestAll: function (urls) { return globalThis.java.ajaxAll(urls); },
    get: function (urlOrKey, headers) {
      var s = String(urlOrKey);
      // 相对地址（/path、./、../、//host）也是请求不是变量键
      if (/^https?:\/\//i.test(s) || s.indexOf(',{') >= 0 || headers ||
          s[0] === '/' || s.substring(0, 2) === './' ||
          s.substring(0, 3) === '../') {
        return requestResponse(s, 'GET', null, headers);
      }
      return vars[s] || '';
    },
    post: function (url, body, headers) {
      return requestResponse(url, 'POST', body, headers);
    },
    head: function (url, headers) {
      return requestResponse(url, 'HEAD', null, headers);
    },
    connect: function (url, headers) {
      return requestResponse(url, null, null, headers);
    },
    getStrResponse: function (url, headers) {
      if (url == null) return strResponse('', { content: '', code: 0, headers: {} });
      return requestResponse(url, null, null, headers);
    },
    base64Encode: b64encode,
    base64Decode: b64decode,
    base64DecodeToString: b64decode,
    base64DecodeToByteArray: function (s) { return b64DecodeBytes(s); },
    md5Encode: function (s) { return hexEncode(digestBytes('MD5', toBytes(s))); },
    md5Encode16: function (s) {
      return globalThis.java.md5Encode(s).substring(8, 24);
    },
    HMacHex: function (data, algorithm, key) {
      return hexEncode(hmacBytes(algorithm, data, key));
    },
    HMacBase64: function (data, algorithm, key) {
      return b64EncodeBytes(hmacBytes(algorithm, data, key));
    },
    digestHex: function (data, algorithm) {
      return hexEncode(digestBytes(algorithm, toBytes(data)));
    },
    digestBase64: function (data, algorithm) {
      return b64EncodeBytes(digestBytes(algorithm, toBytes(data)));
    },
    hexDecodeToString: function (s) { return bytesToUtf8(hexDecode(s)); },
    hexEncodeToString: function (s) { return hexEncode(toBytes(s)); },
    strToBytes: function (s) { return toBytes(s); },
    bytesToStr: function (b) { return bytesToUtf8(toBytes(b)); },
    createSymmetricCrypto: function (transformation, key, iv) {
      return symmetricCrypto(transformation, key, iv);
    },
    aesBase64DecodeToString: function (data, key, transformation, iv) {
      return symmetricCrypto(transformation || 'AES/CBC/PKCS5Padding', key, iv)
        .decryptStr(data);
    },
    aesEncodeToBase64String: function (data, key, transformation, iv) {
      return symmetricCrypto(transformation || 'AES/CBC/PKCS5Padding', key, iv)
        .encryptBase64(data);
    },
    desBase64DecodeToString: function (data, key, transformation, iv) {
      return symmetricCrypto(transformation || 'DES/CBC/PKCS5Padding', key, iv)
        .decryptStr(data);
    },
    desEncodeToBase64String: function (data, key, transformation, iv) {
      return symmetricCrypto(transformation || 'DES/CBC/PKCS5Padding', key, iv)
        .encryptBase64(data);
    },
    put: function (k, v) { vars[String(k)] = String(v); return v; },
    getString: function (rule, content) {
      var v = ruleCache[String(rule)];
      return v == null ? '' : String(v);
    },
    getStringList: function (rule) {
      var v = stringListCache[String(rule)];
      if (v == null) v = ruleCache[String(rule)];
      return Array.isArray(v) ? v.slice() : (v ? [String(v)] : []);
    },
    // 返回元素集对象：每项带 select/text/attr/html/ownText，
    // String(项) 仍是 outerHtml，.toArray()/.length 照旧
    getElements: function (rule) {
      var v = elementsCache[String(rule)];
      if (!Array.isArray(v)) v = ruleCache[String(rule)];
      return wrapElementsFromHtml(Array.isArray(v) ? v : []);
    },
    getElement: function (rule) {
      var arr = globalThis.java.getElements(rule);
      return arr.length ? arr[0] : '';
    },
    setContent: function (c) { globalThis.result = wrapResultValue(c); },
    getSource: function () { return globalThis.source; },
    getBook: function () { return globalThis.book; },
    getChapter: function () { return globalThis.chapter; },
    timeFormat: function (t) {
      var d = new Date(Number(t) || Date.now());
      function p(n) { return (n < 10 ? '0' : '') + n; }
      return d.getFullYear() + '-' + p(d.getMonth() + 1) + '-' + p(d.getDate()) +
        ' ' + p(d.getHours()) + ':' + p(d.getMinutes()) + ':' + p(d.getSeconds());
    },
    timeFormatUTC: function (t) { return globalThis.java.timeFormat(t); },
    encodeURI: function (s) { return encodeURI(String(s)); },
    t2s: function (s) { return convertChars(s, false); },
    s2t: function (s) { return convertChars(s, true); },
    toNumChapter: toNumChapter,
    randomUUID: randomUUID,
    androidId: function () {
      if (!vars.__androidId) {
        vars.__androidId = hexEncode(utf8Bytes(randomUUID())).substring(0, 16);
      }
      return vars.__androidId;
    },
    getWebViewUA: function () { return UA; },
    getWebViewUANEW: function () { return UA; },
    getUserAgent: function () { return UA; },
    getCookie: function (tag) {
      return globalThis.cookie.getCookie(tag);
    },
    removeCookie: function (tag) {
      globalThis.cookie.removeCookie(tag);
    },
    refreshTocUrl: function () {
      if (globalThis.book && globalThis.book.tocUrl) {
        vars.__tocUrl = String(globalThis.book.tocUrl);
      }
    },
    refreshBookUrl: function () {
      if (globalThis.book && globalThis.book.bookUrl) {
        vars.__bookUrl = String(globalThis.book.bookUrl);
      }
    },
    lang: function () { return 'zh'; },
    getVerificationCode: function () { return vars.__verificationCode || ''; },
    startBrowser: function (url, title) {
      // 打开可见浏览器页（视频/外链页）：只记录，脚本跑完后
      // Dart 侧依次真打开，不阻塞脚本结果返回
      return recordOpen(url, title);
    },
    startBrowserAwait: function (url, title, refetch) {
      // 开可见浏览器等用户过验证/登录，回来拿渲染后正文
      // （StrResponse，body()/url()/code() 都能用）；
      // 两遍重跑机制见文件头 webCall 说明。地址选项里的
      // headers/webJs 不丢：headers 回传 Dart（Cookie 种罐、
      // 回落渲染带头），webJs 退到无头回落时页内求值
      var sp = splitUrlOption(String(url == null ? '' : url));
      return webCall('browser', null, sp.url,
        sp.opt.webJs || sp.opt.js || null, title, refetch,
        sp.opt.headers || null);
    },
    startBrowserAwaitAwait: function (url, title, refetch) {
      return globalThis.java.startBrowserAwait(url, title, refetch);
    },
    webView: function (html, url, js) {
      // 真 WebView 渲染：url 真加载、html 装进页面、js 页内
      // 求值取返回值（如 document.cookie/result 变量）。
      // 只有 html 没 url 没 js 时原样返回，免一次无谓重跑。
      var sp = url ? splitUrlOption(String(url)) : { url: '', opt: {} };
      var script = js == null || js === ''
        ? (sp.opt.webJs || sp.opt.js || null)
        : js;
      if (!sp.url && !script) {
        return html == null ? '' : String(html);
      }
      return webCall('webView', html, sp.url, script, null, false,
        sp.opt.headers || null);
    },
    webview: function (html, url, js) {
      return globalThis.java.webView(html, url, js);
    },
    importScript: function (url) {
      var code = httpSync(url, 'GET', null, null);
      if (code) (0, eval)(code);
      return code;
    },
    base64Decoder: function (s) { return b64DecodeBytes(s); },
    createAsymmetricCrypto: function () {
      throw new Error('非对称加密暂不支持');
    },
    searchBook: function () { return []; },
    copyText: function () {},
    openVideoPlayer: function () {
      // 当 startBrowser 处理：参数里挑 http 地址当播放页打开，
      // 其余字符串参数当标题（各源参数顺序不一）
      var url = '', title = '';
      for (var i = 0; i < arguments.length; i++) {
        var a = String(arguments[i] == null ? '' : arguments[i]);
        if (!url && (/^https?:\/\//i.test(a) || a[0] === '/' ||
            a.substring(0, 2) === './' ||
            a.substring(0, 3) === '../')) url = a;
        else if (!title && a) title = a;
      }
      if (url) return recordOpen(url, title);
      return '';
    },
    toast: function () {},
    log: function () {},
    longToast: function () {},
  };
  if (typeof globalThis.atob === 'undefined') {
    globalThis.atob = function (s) { return b64decode(s); };
    globalThis.btoa = function (s) { return b64encode(s); };
  }
  if (typeof globalThis.setTimeout === 'undefined') {
    globalThis.setTimeout = function (fn) { if (fn) fn(); return 0; };
    globalThis.clearTimeout = function () {};
  }

  globalThis.__legadoRun = function (js) {
    function out(obj) {
      obj.vars = vars;
      obj.cookies = cookies;
      obj.openRequests = openRequests;
      try { console.log('__LEGADO_RESULT__' + JSON.stringify(obj)); } catch (e) {}
    }
    function outError(e) {
      // WebView 请求标记：不是脚本错误，Dart 侧真开浏览器
      // 拿结果后整段重跑（vars/cookies 照常回写不丢）
      if (e && e.__legadoWeb) {
        out({ ok: false, webRequest: e.__legadoWeb });
      } else {
        out({ ok: false,
          error: String((e && e.message) || e || '脚本错误') });
      }
    }
    try {
      var r = eval(js);
      if (r && typeof r.then === 'function') {
        r.then(function (v) {
          out({ ok: true,
            result: v === undefined ? null : serializeResult(v) });
        }).catch(outError);
      } else {
        out({ ok: true,
          result: serializeResult(
            r === undefined ? globalThis.result : r) });
      }
    } catch (e) {
      outError(e);
    }
  };
})();
''';
}
