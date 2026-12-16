/// 书源 JS 垫片脚本（legado java.* / JavaImporter / org.jsoup 子集），
/// 由 LegadoJs 注入 QuickJS 执行。拆文件避免单文件超长。
abstract final class LegadoJsPrelude {
  static const text = r'''
(function () {
  var inj = globalThis.__legadoInject || {};
  var vars = inj.vars || {};
  var ruleCache = inj.ruleCache || {};
  globalThis.result = inj.result;
  globalThis.baseUrl = inj.baseUrl || '';
  globalThis.key = inj.key || '';
  globalThis.page = inj.page || 1;
  globalThis.book = inj.book || {};
  globalThis.chapter = inj.chapter || {};
  var UA = 'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36';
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
    putLoginHeader: function (v) { vars.__loginHeader = String(v); },
    getLoginHeader: function () { return vars.__loginHeader || ''; },
    putLoginInfo: function (v) { vars.__loginInfo = String(v); },
    getLoginInfo: function () { return vars.__loginInfo || ''; },
    getLoginInfoMap: function () {
      try { return JSON.parse(vars.__loginInfo || '{}'); }
      catch (e) { return {}; }
    },
    getLoginHeaderMap: function () {
      try { return JSON.parse(vars.__loginHeader || '{}'); }
      catch (e) { return {}; }
    },
    removeLoginHeader: function () { vars.__loginHeader = ''; },
    refreshExplore: function () {},
    refreshJSLib: function () {},
    putConcurrent: function () {},
    get: function (k) { return vars['source:' + k] || ''; },
    put: function (k, v) { vars['source:' + k] = String(v); },
  };
  globalThis.cookie = {
    getCookie: function () { return vars.__cookie || ''; },
    setCookie: function (u, c) { vars.__cookie = String(c == null ? u : c); },
    removeCookie: function () { vars.__cookie = ''; },
    getKey: function (url, key) {
      var pairs = (vars.__cookie || '').split(';');
      for (var i = 0; i < pairs.length; i++) {
        var kv = pairs[i].split('=');
        if (kv[0] && kv[0].trim() === String(key)) {
          return kv.slice(1).join('=').trim();
        }
      }
      return '';
    },
    setWebCookie: function (u, c) {
      vars.__cookie = String(c == null ? u : c);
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
    var res = _http(String(url), {
      method: String(method || 'get').toLowerCase(),
      headers: headers || {},
      body: body == null ? null : String(body),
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
    var hdrs = {};
    var src = headers || opt.headers || {};
    Object.keys(src).forEach(function (k) { hdrs[k] = src[k]; });
    if (vars.__cookie && !hdrs.Cookie && !hdrs.cookie) {
      hdrs.Cookie = vars.__cookie;
    }
    var raw = httpRaw(sp.url, method || opt.method || 'GET',
      body == null ? opt.body : body, hdrs);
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
    var attrs = Object.keys(node.attrs).map(function (k) {
      return ' ' + k + '="' + node.attrs[k] + '"';
    }).join('');
    return '<' + node.tag + attrs + '>' +
      node.children.map(nodeHtml).join('') + '</' + node.tag + '>';
  }
  function matchSimple(node, sel) {
    if (node.tag === '#text' || node.tag === '#root') return false;
    var rest = sel;
    var tagM = rest.match(/^[a-zA-Z][\w-]*/);
    if (tagM) {
      if (node.tag !== tagM[0].toLowerCase()) return false;
      rest = rest.substring(tagM[0].length);
    } else if (rest[0] === '*') {
      rest = rest.substring(1);
    }
    var re = /([.#])([\w-]+)|\[([\w-]+)(?:\s*([*^$~|]?=)\s*(?:"([^"]*)"|'([^']*)'|([^\]]+)))?\]/g;
    var m;
    while ((m = re.exec(rest)) !== null) {
      if (m[1] === '.') {
        var cls = (node.attrs.class || '').split(/\s+/);
        if (cls.indexOf(m[2]) < 0) return false;
      } else if (m[1] === '#') {
        if (node.attrs.id !== m[2]) return false;
      } else {
        var v = node.attrs[m[3].toLowerCase()];
        if (v == null) return false;
        var want = m[5] != null ? m[5] : m[6] != null ? m[6] : m[7];
        if (m[4] === '=' && v !== want) return false;
        if (m[4] === '*=' && v.indexOf(want) < 0) return false;
        if (m[4] === '^=' && v.indexOf(want) !== 0) return false;
        if (m[4] === '$=' &&
            v.substring(v.length - want.length) !== want) return false;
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
    String(selector).split(',').forEach(function (part) {
      var steps = part.trim().split(/\s*>\s*|\s+/).filter(Boolean);
      var childFlags = [];
      var tokens = part.trim().split(/(\s*>\s*|\s+)/);
      var cur = [scope];
      var stepIdx = 0;
      tokens.forEach(function (tok) {
        if (!tok.trim()) return;
        if (tok.indexOf('>') >= 0) { childFlags[stepIdx] = true; return; }
        var sel = tok;
        var childOnly = !!childFlags[stepIdx];
        stepIdx++;
        var next = [];
        cur.forEach(function (base) {
          var pool = childOnly
            ? base.children.filter(function (c) { return c.tag !== '#text'; })
            : descendants(base, []);
          pool.forEach(function (n) {
            if (matchSimple(n, sel) && next.indexOf(n) < 0) next.push(n);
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
      text: function () { return nodeText(node).replace(/\s+/g, ' ').trim(); },
      ownText: function () {
        return node.children.filter(function (c) { return c.tag === '#text'; })
          .map(function (c) { return c.text; }).join('').trim();
      },
      html: function () { return node.children.map(nodeHtml).join(''); },
      outerHtml: function () { return nodeHtml(node); },
      attr: function (name) {
        return node.attrs[String(name).toLowerCase()] || '';
      },
      hasAttr: function (name) {
        return node.attrs[String(name).toLowerCase()] != null;
      },
      tagName: function () { return node.tag; },
      className: function () { return node.attrs.class || ''; },
      id: function () { return node.attrs.id || ''; },
      select: function (sel) { return wrapElements(selectNodes(node, sel)); },
      children: function () {
        return wrapElements(node.children.filter(
          function (c) { return c.tag !== '#text'; }));
      },
      parent: function () { return wrapElement(node.parent); },
      nextElementSibling: function () {
        if (!node.parent) return null;
        var sib = node.parent.children.filter(
          function (c) { return c.tag !== '#text'; });
        var i = sib.indexOf(node);
        return i >= 0 && i + 1 < sib.length ? wrapElement(sib[i + 1]) : null;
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
    doc.location = function () { return url || ''; };
    return doc;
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
      var sp = splitUrlOption(url);
      var opt = sp.opt;
      return httpSync(sp.url, opt.method || 'GET', opt.body, opt.headers);
    },
    ajaxAll: function (urls) {
      return (urls || []).map(function (u) {
        return requestResponse(u, null, null, null);
      });
    },
    ajaxTestAll: function (urls) { return globalThis.java.ajaxAll(urls); },
    get: function (urlOrKey, headers) {
      var s = String(urlOrKey);
      if (/^https?:\/\//i.test(s) || s.indexOf(',{') >= 0 || headers) {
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
      var v = ruleCache[String(rule)];
      return Array.isArray(v) ? v : (v ? [String(v)] : []);
    },
    getElements: function (rule) {
      var v = ruleCache[String(rule)];
      var arr = Array.isArray(v) ? v.slice() : [];
      arr.toArray = function () { return arr.slice(); };
      arr.size = function () { return arr.length; };
      arr.isEmpty = function () { return arr.length === 0; };
      return arr;
    },
    getElement: function (rule) {
      var arr = globalThis.java.getElements(rule);
      return arr.length ? arr[0] : '';
    },
    setContent: function (c) { globalThis.result = c; },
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
    getCookie: function () { return vars.__cookie || ''; },
    removeCookie: function () { vars.__cookie = ''; },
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
    getVerificationCode: function () { return ''; },
    startBrowser: function (url) {
      // 最小版：直连拉取页面（登录类源拿不到真登录态，如实不假装）
      try { return requestResponse(url, 'GET', null, null); }
      catch (e) { return ''; }
    },
    startBrowserAwait: function (url) {
      try { return requestResponse(url, 'GET', null, null); }
      catch (e) { return ''; }
    },
    startBrowserAwaitAwait: function (url) {
      return globalThis.java.startBrowserAwait(url);
    },
    webView: function (html, url, js) {
      if (url) {
        try { return httpSync(url, 'GET', null, null); } catch (e) { return ''; }
      }
      return html == null ? '' : String(html);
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
    openVideoPlayer: function () {},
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
      try { console.log('__LEGADO_RESULT__' + JSON.stringify(obj)); } catch (e) {}
    }
    try {
      var r = eval(js);
      if (r && typeof r.then === 'function') {
        r.then(function (v) {
          out({ ok: true, result: v === undefined ? null : v });
        }).catch(function (e) {
          out({ ok: false, error: String((e && e.message) || e) });
        });
      } else {
        out({ ok: true, result: r === undefined ? globalThis.result : r });
      }
    } catch (e) {
      out({ ok: false, error: String((e && e.message) || e || '脚本错误') });
    }
  };
})();
''';
}
