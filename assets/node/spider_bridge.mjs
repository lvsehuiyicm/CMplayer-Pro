// CMplayer Pro Node 兜底桥接脚本（自己写）：常驻 :node 子进程内运行，
// 与主进程 Dart 侧经 127.0.0.1 TCP JSON-lines 通信（首条 hello 带
// token 鉴权，防本机其它应用连端口执行源代码）。
//
// 职责：加载 JS 蜘蛛源并执行 home/category/detail/search/play/action/
// proxy 六方法，宿主全局（req/http/_http/local/getProxy/js2Proxy 等）
// 与 QuickJS 宿主（tvbox_core host_api）同口径注入。多源共存于同一
// Node 进程：宿主全局经 AsyncLocalStorage 按源分发配置（local 命名
// 空间、getProxy 的 siteKey、验证记账互不串）；同一源的调用串行
// （与 QJS worker 队列同语义），不同源可并发（同步 req 期间事件
// 循环阻塞，与 QJS 同步 HTTP 模型一致）。
//
// req 是同步 HTTP：主线程 Atomics.wait 等待 worker 线程完成真实
// http/https 请求（drpy2 引擎等同步 req 依赖方不可改异步）。worker
// 超时/卡死时终止重建，本次请求按 Connect.error 口径返回 code 0。
//
// 启动参数：argv[2]=端口 argv[3]=token。空闲 10 分钟自退；Dart
// 断开后 30 秒无重连自退（主进程死亡不留孤儿）。进程内 Node 只能
// 启动一次，退出即由宿主杀 :node 进程，下次需要时整进程重拉。
import net from 'node:net';
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import zlib from 'node:zlib';
import crypto from 'node:crypto';
import http from 'node:http';
import https from 'node:https';
import { AsyncLocalStorage } from 'node:async_hooks';
import { Worker, MessageChannel } from 'node:worker_threads';
import { register } from 'node:module';
import { createRequire } from 'node:module';
import { pathToFileURL } from 'node:url';

const PORT = parseInt(process.argv[2] || '0', 10);
const TOKEN = process.argv[3] || '';
const SCRIPT_DIR = path.dirname(new URL(import.meta.url).pathname);

// hooks 配置通道（审计中等项）：旧版每次 open 把含明文验证头的
// 全局配置写 hooks-config.json 落盘，且全局一份跨源串扰（懒
// import 用到最后 open 的源的配置）。新版经 MessagePort 把
// 按会话身份分键的配置只放内存传给 hooks 线程，主模块 URL
// 带 cmcfg 参数标识归属、hooks 沿 import 链传播。旧残留文件
// 启动即删。
try {
  fs.rmSync(path.join(SCRIPT_DIR, 'hooks-config.json'), { force: true });
} catch (_) {}
const hooksChannel = new MessageChannel();
const hooksAckWaiters = new Map(); // sessionKey -> resolve
hooksChannel.port1.on('message', (msg) => {
  if (msg && msg.ack) {
    const resolve = hooksAckWaiters.get(msg.ack);
    if (resolve) {
      hooksAckWaiters.delete(msg.ack);
      resolve();
    }
  }
});

// 把某会话的 hooks 配置送进 hooks 线程并等确认（消息与随后的
// import 解析无序，不等 ack 可能先解析后收到配置）。超时不
// 阻断 open：hooks 侧有最后配置兜底。
async function pushHooksConfig(sessionKey, c) {
  const acked = new Promise((resolve) => {
    hooksAckWaiters.set(sessionKey, resolve);
    setTimeout(() => {
      if (hooksAckWaiters.get(sessionKey) === resolve) {
        hooksAckWaiters.delete(sessionKey);
      }
      resolve();
    }, 3000).unref();
  });
  hooksChannel.port1.postMessage({
    sessionKey,
    config: {
      assetLibDirs: c.assetLibDirs || [],
      moduleCacheDir: c.moduleCacheDir || '',
      headers: c.headers || {},
      authHost: c.authHost || '',
      authHeader: c.authHeader || '',
    },
  });
  await acked;
}

function out(line) {
  process.stdout.write('[node-bridge] ' + line + '\n');
}

// ------------------------------------------------------------------
// 同步 HTTP worker（Atomics.wait 桥）
// ------------------------------------------------------------------
const SAB_BYTES = 16 * 1024 * 1024;
const sab = new SharedArrayBuffer(SAB_BYTES);
const sabHead = new Int32Array(sab, 0, 4); // [state, seq, payloadLen, status]
const sabBody = new Uint8Array(sab, 64);

const HTTP_WORKER_CODE = `
const { parentPort } = require('node:worker_threads');
const http = require('node:http');
const https = require('node:https');
const zlib = require('node:zlib');
const fs = require('node:fs');
const path = require('node:path');

const MAX_BODY = 64 * 1024 * 1024;
function collect(resp, cb) {
  const chunks = [];
  let total = 0;
  let done = false;
  const finish = (err, buf) => { if (!done) { done = true; cb(err, buf); } };
  let stream = resp;
  const enc = String(resp.headers['content-encoding'] || '').toLowerCase();
  if (enc.includes('gzip')) stream = resp.pipe(zlib.createGunzip());
  else if (enc.includes('deflate')) stream = resp.pipe(zlib.createInflate());
  else if (enc.includes('br')) stream = resp.pipe(zlib.createBrotliDecompress());
  stream.on('data', (c) => {
    total += c.length;
    if (total > MAX_BODY) {
      chunks.length = 0;
      resp.destroy(new Error('response too large'));
      finish(new Error('response too large'));
      return;
    }
    chunks.push(c);
  });
  stream.on('end', () => finish(null, Buffer.concat(chunks)));
  stream.on('error', (e) => finish(e));
  resp.on('error', (e) => finish(e));
}

function headerMap(rawHeaders) {
  const map = {};
  for (let i = 0; i + 1 < rawHeaders.length; i += 2) {
    const k = rawHeaders[i].toLowerCase();
    const v = rawHeaders[i + 1];
    if (k in map) {
      if (Array.isArray(map[k])) map[k].push(v);
      else map[k] = [map[k], v];
    } else {
      map[k] = v;
    }
  }
  return map;
}

function requestOnce(req, redirectsLeft, done) {
  let url;
  try { url = new URL(req.url); } catch (e) { done(e); return; }
  const lib = url.protocol === 'https:' ? https : http;
  const body = req.bodyB64 ? Buffer.from(req.bodyB64, 'base64') : null;
  const headers = Object.assign({}, req.headers || {});
  const hasLen = Object.keys(headers).some((k) => k.toLowerCase() === 'content-length');
  if (body && !hasLen) headers['content-length'] = String(body.length);
  let finished = false;
  const finish = (err, res) => { if (!finished) { finished = true; done(err, res); } };
  const timeoutMs = Math.min(Math.max(Number(req.timeoutMs) || 10000, 100), 60000);
  const r = lib.request(url, { method: req.method, headers, maxHeaderSize: 262144 }, (resp) => {
    const status = resp.statusCode || 0;
    const loc = resp.headers.location;
    if (req.redirect && redirectsLeft > 0 && loc &&
        [301, 302, 303, 307, 308].includes(status)) {
      resp.resume();
      const nextUrl = new URL(loc, url);
      const next = Object.assign({}, req, { url: nextUrl.href });
      // 跨域重定向（或 https 降级 http）剥验证头：Authorization/
      // Cookie 不能带到新域（审计小项，旧版原样透传泄漏凭据）
      if (nextUrl.origin !== url.origin) {
        next.headers = Object.assign({}, req.headers || {});
        for (const k of Object.keys(next.headers)) {
          const lk = k.toLowerCase();
          if (lk === 'authorization' || lk === 'cookie' || lk === 'host') {
            delete next.headers[k];
          }
        }
      }
      if (status === 303 || ((status === 301 || status === 302) &&
          req.method !== 'GET' && req.method !== 'HEAD')) {
        next.method = 'GET';
        next.bodyB64 = '';
      }
      requestOnce(next, redirectsLeft - 1, done);
      return;
    }
    const declared = Number(resp.headers['content-length'] || 0);
    if (declared > MAX_BODY && !resp.headers['content-encoding']) {
      resp.destroy(new Error('response too large'));
      finish(new Error('response too large'));
      return;
    }
    collect(resp, (err, buf) => {
      if (err) { finish(err); return; }
      finish(null, { status, headers: headerMap(resp.rawHeaders), body: buf });
    });
  });
  r.on('error', (e) => finish(e));
  r.setTimeout(timeoutMs, () => {
    r.destroy(new Error('request timeout ' + timeoutMs + 'ms'));
  });
  if (body) r.write(body);
  r.end();
}

parentPort.on('message', (req) => {
  const head = new Int32Array(req.sab, 0, 4);
  const bodyView = new Uint8Array(req.sab, 64);
  const writeBack = (status, payload) => {
    const bytes = Buffer.from(JSON.stringify(payload), 'utf8');
    Atomics.store(head, 3, status);
    Atomics.store(head, 2, Math.min(bytes.length, bodyView.length));
    bodyView.set(bytes.subarray(0, bodyView.length));
    Atomics.store(head, 1, req.seq);
    Atomics.store(head, 0, 1);
    Atomics.notify(head, 0);
  };
  requestOnce(req, 10, (err, res) => {
    if (err) { writeBack(0, { error: String(err && err.message || err) }); return; }
    const payload = { headers: res.headers, bodyB64: res.body.toString('base64') };
    const approx = payload.bodyB64.length + JSON.stringify(payload.headers).length + 64;
    if (approx > bodyView.length) {
      // 超 SAB 容量：落临时文件，主线程读后删除
      try {
        const file = path.join(req.tmpDir, 'cm-node-http-' + req.seq + '.bin');
        fs.writeFileSync(file, res.body);
        writeBack(res.status, { headers: res.headers, file });
        return;
      } catch (e) {
        writeBack(0, { error: 'response too large: ' + String(e && e.message || e) });
        return;
      }
    }
    writeBack(res.status, payload);
  });
});
`;

let httpWorker = null;
let httpSeq = 0;

function ensureHttpWorker() {
  if (httpWorker) return httpWorker;
  httpWorker = new Worker(HTTP_WORKER_CODE, { eval: true });
  httpWorker.on('error', (e) => {
    out('http worker error: ' + e);
    httpWorker = null;
  });
  httpWorker.on('exit', () => {
    httpWorker = null;
  });
  return httpWorker;
}

function killHttpWorker() {
  const w = httpWorker;
  httpWorker = null;
  if (w) w.terminate().catch(() => {});
}

// 同步执行一次 HTTP 请求，返回 {status, headers, body:Buffer}；
// 失败返回 status 0（对齐原版 Connect.error 不抛语义）。
function syncHttp(req) {
  const seq = ++httpSeq;
  Atomics.store(sabHead, 0, 0);
  const worker = ensureHttpWorker();
  worker.postMessage({ ...req, seq, sab });
  const waitMs = Math.min(Math.max(Number(req.timeoutMs) || 10000, 100), 60000) + 5000;
  // 迟到的旧 worker 回写（seq 不符）不能误判本次超时并杀新
  // worker：等到 seq 对上或总截止时间到为止
  const deadline = Date.now() + waitMs;
  let r = Atomics.wait(sabHead, 0, 0, waitMs);
  while (r !== 'timed-out' && Atomics.load(sabHead, 1) !== seq) {
    const remain = deadline - Date.now();
    if (remain <= 0) { r = 'timed-out'; break; }
    Atomics.store(sabHead, 0, 0);
    r = Atomics.wait(sabHead, 0, 0, remain);
  }
  if (r === 'timed-out' || Atomics.load(sabHead, 1) !== seq) {
    out('sync http timeout, restart worker: ' + req.url);
    killHttpWorker();
    return { status: 0, headers: {}, body: Buffer.alloc(0) };
  }
  const status = Atomics.load(sabHead, 3);
  const len = Atomics.load(sabHead, 2);
  let payload;
  try {
    payload = JSON.parse(Buffer.from(sabBody.subarray(0, len)).toString('utf8'));
  } catch (e) {
    return { status: 0, headers: {}, body: Buffer.alloc(0) };
  }
  if (payload.error) {
    return { status: 0, headers: {}, body: Buffer.alloc(0), error: payload.error };
  }
  let body;
  if (payload.file) {
    try {
      body = fs.readFileSync(payload.file);
      fs.unlinkSync(payload.file);
    } catch (_) {
      body = Buffer.alloc(0);
    }
  } else {
    body = Buffer.from(payload.bodyB64 || '', 'base64');
  }
  return { status, headers: payload.headers || {}, body };
}

// ------------------------------------------------------------------
// 宿主全局（与 tvbox_core host_api 同口径）
// ------------------------------------------------------------------
const als = new AsyncLocalStorage();
let lastCfg = null;

function cfg() {
  return als.getStore() || lastCfg || {};
}

function logLine(line) {
  const c = als.getStore();
  if (c && c.logs) {
    if (c.logs.length < 100) c.logs.push(String(line).slice(0, 500));
  } else {
    process.stdout.write(String(line) + '\n');
  }
}

for (const level of ['log', 'info', 'warn', 'error', 'debug']) {
  console[level] = (...args) =>
    logLine(
      args
        .map((a) =>
          typeof a === 'string' ? a : safeStringify(a),
        )
        .join(' '),
    );
}

function safeStringify(v) {
  try {
    const s = JSON.stringify(v);
    return s === undefined ? String(v) : s;
  } catch (_) {
    return String(v);
  }
}

function stripQuery(url) {
  const i = url.search(/[?#]/);
  return i >= 0 ? url.slice(0, i) : url;
}

function decodeBody(body, headers, bufferMode) {
  if (bufferMode === 1) return new Uint8Array(body);
  if (bufferMode === 2) return body.toString('base64');
  const ct = String(headers['content-type'] || '');
  const m = ct.match(/charset=([\w-]+)/i);
  const label = m ? m[1] : 'utf-8';
  try {
    return new TextDecoder(label).decode(body);
  } catch (_) {
    return body.toString('utf8');
  }
}

function emptyContent(bufferMode) {
  if (bufferMode === 1) return new Uint8Array(0);
  return '';
}

// 对齐 host_api _http：options.complete 存在时回调并返回 null；
// 否则同步返回 {code, headers, content}。失败 code 0 不抛。
function hostHttp(...args) {
  let url;
  let options;
  if (args[0] && typeof args[0] === 'object') {
    options = args[0];
    url = String(options.url || '');
  } else {
    url = String(args[0] || '');
    options = args[1] || {};
  }
  const complete = options.complete;
  const bufferMode = Number(options.buffer) || 0;
  const finish = (resp) => {
    if (complete) {
      complete(resp);
      return null;
    }
    return resp;
  };
  if (url.startsWith('file://')) {
    return finish(readLocalFile(url, bufferMode));
  }
  const c = cfg();
  const headers = {};
  for (const [k, v] of Object.entries(options.headers || {})) {
    headers[k] = String(v);
  }
  // 源请求 UA 兜底（与 QJS workerHeaders 同源注入）
  const hasUa = Object.keys(headers).some(
    (k) => k.toLowerCase() === 'user-agent',
  );
  if (!hasUa && c.headers && c.headers['user-agent']) {
    headers['user-agent'] = c.headers['user-agent'];
  }
  try {
    const host = new URL(url).host;
    const hasAuth = Object.keys(headers).some(
      (k) => k.toLowerCase() === 'authorization',
    );
    if (!hasAuth && c.authHost && c.authHeader && host === c.authHost) {
      headers.Authorization = c.authHeader;
    }
  } catch (_) {}
  let method = String(options.method || 'get').toLowerCase();
  if (method === 'header') method = 'head';
  method = method.toUpperCase();
  let bodyBuf = null;
  if (typeof options.body === 'string') {
    bodyBuf = Buffer.from(options.body, 'utf8');
  } else if (options.data !== undefined && options.data !== null) {
    const postType = String(options.postType || '');
    if (postType === 'form') {
      const params = new URLSearchParams();
      if (typeof options.data === 'object') {
        for (const [k, v] of Object.entries(options.data)) {
          params.append(k, String(v));
        }
      }
      bodyBuf = Buffer.from(params.toString(), 'utf8');
      if (!Object.keys(headers).some((k) => k.toLowerCase() === 'content-type')) {
        headers['content-type'] = 'application/x-www-form-urlencoded';
      }
    } else if (postType === 'form-data') {
      const boundary = '----cmnode' + crypto.randomBytes(8).toString('hex');
      const parts = [];
      if (typeof options.data === 'object') {
        for (const [k, v] of Object.entries(options.data)) {
          parts.push(
            '--' + boundary + '\r\nContent-Disposition: form-data; name="' +
              k + '"\r\n\r\n' + String(v) + '\r\n',
          );
        }
      }
      parts.push('--' + boundary + '--\r\n');
      bodyBuf = Buffer.from(parts.join(''), 'utf8');
      headers['content-type'] = 'multipart/form-data; boundary=' + boundary;
    } else {
      bodyBuf =
        typeof options.data === 'string'
          ? Buffer.from(options.data, 'utf8')
          : Buffer.from(JSON.stringify(options.data), 'utf8');
      if (!Object.keys(headers).some((k) => k.toLowerCase() === 'content-type')) {
        headers['content-type'] = 'application/json';
      }
    }
  }
  // 请求体上限：无界大 body 经 base64 多份拷贝可撑爆内存
  if (bodyBuf && bodyBuf.length > 32 * 1024 * 1024) {
    return finish({ code: 0, headers: {}, content: emptyContent(bufferMode) });
  }
  const timeoutMs = Math.min(Math.max(Number(options.timeout) || 10000, 100), 60000);
  const started = Date.now();
  const res = syncHttp({
    url,
    method,
    headers,
    bodyB64: bodyBuf ? bodyBuf.toString('base64') : '',
    timeoutMs,
    redirect: Number(options.redirect ?? 1) === 1,
    tmpDir: c.cacheDir || SCRIPT_DIR,
  });
  logLine(
    '[http] ' + method + ' ' + stripQuery(url) + ' -> ' + res.status +
      ' (' + (Date.now() - started) + 'ms, ' + res.body.length + 'B)',
  );
  return finish({
    code: res.status,
    headers: res.headers,
    content:
      res.status === 0 && res.body.length === 0
        ? emptyContent(bufferMode)
        : decodeBody(res.body, res.headers, bufferMode),
  });
}

function readLocalFile(url, bufferMode) {
  try {
    let p = url.slice('file://'.length);
    const q = p.indexOf('?');
    if (q >= 0) p = p.slice(0, q);
    if (p.includes('%')) {
      try {
        p = decodeURIComponent(p);
      } catch (_) {}
    }
    if (!fs.existsSync(p)) {
      return { code: 404, headers: {}, content: emptyContent(bufferMode) };
    }
    if (fs.statSync(p).size > 64 * 1024 * 1024) {
      return { code: 413, headers: {}, content: emptyContent(bufferMode) };
    }
    const bytes = fs.readFileSync(p);
    return {
      code: 200,
      headers: {},
      content: decodeBody(bytes, {}, bufferMode),
    };
  } catch (_) {
    return { code: 404, headers: {}, content: emptyContent(bufferMode) };
  }
}

function proxyJsUrl(c) {
  return (
    (c.proxyBaseUrl || '') +
    'proxy?do=js&siteKey=' +
    encodeURIComponent(c.siteKey || '')
  );
}

function adler32(buf, init) {
  let a = (init || 1) & 0xffff;
  let b = ((init || 1) >>> 16) & 0xffff;
  for (const byte of buf) {
    a = (a + byte) % 65521;
    b = (b + a) % 65521;
  }
  return ((b << 16) | a) >>> 0;
}

function installHostGlobals() {
  const g = globalThis;
  g._http = hostHttp;
  g.cancelByTag = () => null;
  // 对齐 host_api http.js shim：req 同步；http async:false 同步，
  // 否则 Promise（内部仍同步执行，与 QJS complete 路径同语义）。
  g.http = (url, options = {}) => {
    if (options && options.async === false) return hostHttp(url, options);
    return new Promise((resolve) => {
      hostHttp(
        url,
        Object.assign({ complete: (res) => resolve(res) }, options),
      );
    }).catch((err) => {
      logLine('http failed: ' + (err && err.stack || err));
      return { ok: false, status: 500, url };
    });
  };
  g.req = (url, options) =>
    g.http(url, Object.assign({ async: false }, options));
  g.getProxy = () => proxyJsUrl(cfg());
  g.getProxyUrl = g.getProxy;
  g.js2Proxy = (dynamic, siteType, siteKey, url, headers) => {
    const c = cfg();
    const effectiveKey = siteKey ? String(siteKey) : c.siteKey || '';
    return (
      proxyJsUrl(c) +
      '&from=catvod' +
      '&siteType=' + (siteType || '') +
      '&siteKey=' + encodeURIComponent(effectiveKey) +
      '&header=' + encodeURIComponent(JSON.stringify(headers || {})) +
      '&url=' + encodeURIComponent(url || '')
    );
  };
  g.local = {
    get: (rule, key) => localGet(rule, key),
    set: (rule, key, value) => localSet(rule, key, value),
    delete: (rule, key) => localDelete(rule, key),
  };
  // QJS so 注入的 node 形态 crypto（md5X 依赖 createHash）；Node
  // 全局 WebCrypto 无此方法且为只读 getter，defineProperty 换成
  // node:crypto 模块（subtle/getRandomValues 仍在）。
  Object.defineProperty(g, 'crypto', {
    value: crypto,
    writable: true,
    configurable: true,
  });
  // QJS so 的 zlib 全局命名（pako 预置映射同口径，见 qjs_worker）。
  g.zlib = {
    gzip: (d) => zlib.gzipSync(d),
    // 解压封顶 64MB：zip bomb 不能把 :node 进程撑 OOM
    gunzip: (d) => zlib.gunzipSync(d, { maxOutputLength: 64 * 1024 * 1024 }),
    zlib: (d) => zlib.deflateSync(d),
    unzip: (d) => zlib.unzipSync(d, { maxOutputLength: 64 * 1024 * 1024 }),
    deflate: (d) => zlib.deflateRawSync(d),
    inflate: (d) => zlib.inflateRawSync(d, { maxOutputLength: 64 * 1024 * 1024 }),
    crc32: (d, p) => zlib.crc32(d, p),
    adler32: (d, p) => adler32(Buffer.from(d), p),
  };
  g.pako = {
    gzip: (d) => zlib.gzipSync(d),
    ungzip: (d) => zlib.gunzipSync(d, { maxOutputLength: 64 * 1024 * 1024 }),
    deflate: (d) => zlib.deflateSync(d),
    inflate: (d) => zlib.unzipSync(d, { maxOutputLength: 64 * 1024 * 1024 }),
    deflateRaw: (d) => zlib.deflateRawSync(d),
    inflateRaw: (d) => zlib.inflateRawSync(d, { maxOutputLength: 64 * 1024 * 1024 }),
    unzip: (d) => zlib.unzipSync(d, { maxOutputLength: 64 * 1024 * 1024 }),
    crc32: (d, p) => zlib.crc32(d, p),
    adler32: (d, p) => adler32(Buffer.from(d), p),
  };
  g.require = createRequire(import.meta.url);
  g.log = console.log;
  g.print = console.log;
  if (!g._ENV) g._ENV = {};
  for (const name of ['window', 'self']) {
    if (!Object.prototype.hasOwnProperty.call(g, name)) {
      Object.defineProperty(g, name, {
        enumerable: true,
        get() {
          return globalThis;
        },
        set() {},
      });
    }
  }
}

// local 存储：与 QJS worker 同文件同键形（cacheDir/local_store.json，
// 键 id|cache_rule_key），两引擎共享同一份源本地数据。跨进程
// 互斥走同名 .lock 目录（mkdir 原子占锁，QJS 侧同协议，
// 审计中等项：旧版两引擎整表读-改-写互覆陈旧镜像、非原子
// 写还可能撕裂文件被当空表全清）。写走临时文件+rename 原子
// 落位；读到损坏文件先备份 .corrupt 再从空表起，不静默全清。
const LOCAL_MAX_BYTES = 8 * 1024 * 1024;
const localWait = new Int32Array(new SharedArrayBuffer(4));

function localFile() {
  const dir = cfg().cacheDir || SCRIPT_DIR;
  return path.join(dir, 'local_store.json');
}

function withLocalLock(fn) {
  const lockDir = localFile() + '.lock';
  try {
    fs.mkdirSync(path.dirname(lockDir), { recursive: true });
  } catch (_) {}
  const deadline = Date.now() + 2000;
  let locked = false;
  while (Date.now() < deadline) {
    try {
      fs.mkdirSync(lockDir);
      locked = true;
      break;
    } catch (_) {
      // 锁持有者被杀留下的陈旧锁：超过 5s 抢占
      try {
        if (Date.now() - fs.statSync(lockDir).mtimeMs > 5000) {
          fs.rmdirSync(lockDir);
          continue;
        }
      } catch (_) {}
      Atomics.wait(localWait, 0, 0, 10);
    }
  }
  try {
    return fn();
  } finally {
    if (locked) {
      try {
        fs.rmdirSync(lockDir);
      } catch (_) {}
    }
  }
}

function localReadAll() {
  const f = localFile();
  try {
    if (!fs.existsSync(f)) return {};
    if (fs.statSync(f).size > LOCAL_MAX_BYTES) return {};
    const text = fs.readFileSync(f, 'utf8');
    if (!text.trim()) return {};
    const parsed = JSON.parse(text);
    return parsed && typeof parsed === 'object' ? parsed : {};
  } catch (_) {
    try {
      fs.renameSync(f, f + '.corrupt-' + Date.now());
    } catch (_) {}
    return {};
  }
}

function localWriteAll(all) {
  const text = JSON.stringify(all);
  if (text.length > LOCAL_MAX_BYTES) return;
  const f = localFile();
  fs.mkdirSync(path.dirname(f), { recursive: true });
  const tmp = f + '.tmp-' + process.pid;
  fs.writeFileSync(tmp, text);
  fs.renameSync(tmp, f);
}

function localKey(rule, key) {
  const r = rule ? String(rule) : '';
  return (
    (cfg().siteKey || '') +
    '|cache_' +
    (r ? r + '_' : '') +
    String(key ?? '')
  );
}

function localGet(rule, key) {
  const all = localReadAll();
  const v = all[localKey(rule, key)];
  return v === undefined ? '' : v;
}

function localSet(rule, key, value) {
  const text = String(value ?? '');
  if (text.length > 1024 * 1024) return null;
  try {
    withLocalLock(() => {
      const all = localReadAll();
      all[localKey(rule, key)] = text;
      localWriteAll(all);
    });
  } catch (_) {}
  return null;
}

function localDelete(rule, key) {
  try {
    withLocalLock(() => {
      const all = localReadAll();
      delete all[localKey(rule, key)];
      localWriteAll(all);
    });
  } catch (_) {}
  return null;
}

// ------------------------------------------------------------------
// 源加载与调用（与 JsSpider 同协议）
// ------------------------------------------------------------------
const sessions = new Map(); // sessionKey(源身份) -> {spider, cfg, fingerprint, queue}
let openChain = Promise.resolve();
let catGlobalsReady = false;
let json5Ready = false;

function isCatSource(content) {
  return (
    content.includes('__jsEvalReturn') ||
    content.includes('BaseSpider') ||
    /lang\s*[:=]\s*['"]cat['"]/.test(content)
  );
}

function decodeCatExt(ext, api) {
  let e = ext || '';
  if (e.startsWith('H4sI')) {
    try {
      e = zlib
        .gunzipSync(Buffer.from(e, 'base64'), {
          maxOutputLength: 16 * 1024 * 1024,
        })
        .toString('utf8');
    } catch (_) {}
  }
  if (e.startsWith('../json') && api.startsWith('http')) {
    try {
      const origin = new URL(api).origin;
      e = origin + '/json/' + e.slice('../json/'.length);
    } catch (_) {}
  }
  return e;
}

function looksLikeJson(s) {
  const t = String(s || '').trimStart();
  return t.startsWith('{') || t.startsWith('[');
}

// 手动跟随重定向：跨域时剥 Authorization，整体 30s 超时
// （旧版 fetch 无超时，open 能无限挂到 Dart 杀进程）。
async function fetchNoAuthLeak(url, headers) {
  let current = url;
  let hdrs = { ...headers };
  for (let i = 0; i <= 5; i++) {
    const resp = await fetch(current, {
      headers: hdrs,
      redirect: 'manual',
      signal: AbortSignal.timeout(30000),
    });
    const loc = resp.headers.get('location');
    if (![301, 302, 303, 307, 308].includes(resp.status) || !loc) {
      return resp;
    }
    const next = new URL(loc, current);
    if (next.origin !== new URL(current).origin) {
      hdrs = { ...hdrs };
      for (const k of Object.keys(hdrs)) {
        const lk = k.toLowerCase();
        if (lk === 'authorization' || lk === 'cookie') delete hdrs[k];
      }
    }
    current = next.href;
  }
  throw new Error('重定向次数过多: ' + url);
}

// 流式读响应体并封顶：旧版 arrayBuffer() 全量进内存后才查
// 大小，无界下载可 OOM（审计中等项）。
async function readBodyCapped(resp, maxBytes) {
  const reader = resp.body && resp.body.getReader ? resp.body.getReader() : null;
  if (!reader) {
    const buf = Buffer.from(await resp.arrayBuffer());
    if (buf.length > maxBytes) throw new Error('response too large');
    return buf;
  }
  const chunks = [];
  let total = 0;
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.length;
    if (total > maxBytes) {
      try {
        await reader.cancel();
      } catch (_) {}
      throw new Error('response too large');
    }
    chunks.push(Buffer.from(value));
  }
  return Buffer.concat(chunks);
}

async function fetchMainText(api, c) {
  if (/^https?:\/\//.test(api)) {
    const headers = { ...(c.headers || {}) };
    try {
      const host = new URL(api).host;
      if (c.authHost && c.authHeader && host === c.authHost) {
        headers.Authorization = c.authHeader;
      }
    } catch (_) {}
    const resp = await fetchNoAuthLeak(api, headers);
    if (!resp.ok) throw new Error('源主模块下载失败 status=' + resp.status + ' ' + api);
    const buf = await readBodyCapped(resp, 32 * 1024 * 1024).catch((e) => {
      throw new Error('源主模块过大: ' + api + ' (' + e.message + ')');
    });
    return new TextDecoder().decode(buf);
  }
  if (!fs.existsSync(api)) throw new Error('源文件不存在: ' + api);
  if (fs.statSync(api).size > 32 * 1024 * 1024) {
    throw new Error('源主模块过大: ' + api);
  }
  return fs.readFileSync(api, 'utf8');
}

function ensurePresetGlobals(c) {
  if (json5Ready) return;
  const candidates = [];
  if (c.json5Path) candidates.push(c.json5Path);
  if (c.cacheDir) {
    candidates.push(
      path.join(
        path.dirname(path.dirname(c.cacheDir)),
        'qjs_bundled',
        'drpy2',
        'json5.umd.js',
      ),
    );
  }
  for (const p of candidates) {
    try {
      if (p && fs.existsSync(p)) {
        vm.runInThisContext(fs.readFileSync(p, 'utf8'), {
          filename: 'json5.umd.js',
        });
        json5Ready = true;
        return;
      }
    } catch (e) {
      out('json5 注入失败: ' + e);
    }
  }
}

function ensureCatGlobals(c) {
  if (catGlobalsReady) return;
  if (c.catSelectorScript) {
    vm.runInThisContext(c.catSelectorScript, { filename: 'cat_globals.js' });
  }
  if (c.catRuntimeScript) {
    vm.runInThisContext(c.catRuntimeScript, {
      filename: 'cat_runtime_globals.js',
    });
  }
  catGlobalsReady = true;
}

async function openSession(msg) {
  const siteKey = msg.siteKey;
  // 会话身份 = siteKey+api/ext 指纹（Dart 侧 NodeEngineChoice）：
  // 同名源跨接口各开各的会话，不再串源（审计中等项）。siteKey
  // 本身仍用于 proxy/local 命名（与 QJS 同口径）。
  const sessionKey = msg.sessionKey || siteKey;
  const api = msg.api;
  const ext = msg.ext || '';
  const c = {
    ...(msg.config || {}),
    siteKey,
    sessionKey,
    logs: [],
  };
  const fingerprint = [api, ext, c.proxyBaseUrl || '', c.authHost || '', c.cacheDir || ''].join('\n');
  const existing = sessions.get(sessionKey);
  if (existing && existing.fingerprint === fingerprint) {
    // LRU 触摸：热会话不被逐出
    sessions.delete(sessionKey);
    sessions.set(sessionKey, existing);
    delete c.catSelectorScript;
    delete c.catRuntimeScript;
    existing.cfg = c;
    lastCfg = c;
    await pushHooksConfig(sessionKey, c);
    return { reused: true, logs: [] };
  }
  await pushHooksConfig(sessionKey, c);
  const mainText = await fetchMainText(api, c);
  const trimmed = mainText.trimStart();
  if (
    !trimmed ||
    trimmed.startsWith('<') ||
    trimmed.toLowerCase().startsWith('404') ||
    trimmed.toLowerCase().startsWith('not found')
  ) {
    throw new Error('爬虫内容无效: ' + api);
  }
  if (trimmed.startsWith('//bb') || trimmed.startsWith('//DRPY')) {
    throw new Error('该源是 QuickJS 字节码（//bb//DRPY），Node 无法执行');
  }
  const cat = isCatSource(mainText);
  ensurePresetGlobals(c);
  if (cat) ensureCatGlobals(c);
  // cat 全局脚本用完即从 cfg 剥掉：每会话 cfg 各存一份大脚本
  // 是纯内存残留（审计小项）
  delete c.catSelectorScript;
  delete c.catRuntimeScript;
  // cmv = 主模块内容指纹：内容不变时 import 命中模块缓存，
  // 不再每次重开都生成一份新模块常驻内存（审计小项桥接残留）；
  // 内容变了指纹变、重新求值。cmcfg 标识 hooks 配置归属。
  const cmv = crypto
    .createHash('sha1')
    .update(mainText)
    .digest('hex')
    .slice(0, 16);
  let spec;
  if (/^https?:\/\//.test(api)) {
    const u = new URL(api);
    u.searchParams.set('cmv', cmv);
    u.searchParams.set('cmcfg', sessionKey);
    spec = u.href;
  } else {
    spec =
      pathToFileURL(api).href +
      '?cmv=' +
      cmv +
      '&cmcfg=' +
      encodeURIComponent(sessionKey);
  }
  const spider = await als.run(c, async () => {
    delete globalThis.__JS_SPIDER__;
    const ns = await import(spec);
    let obj = null;
    if (typeof ns.__jsEvalReturn === 'function') {
      obj = ns.__jsEvalReturn();
    } else if (ns.default !== undefined && ns.default !== null) {
      if (typeof ns.default === 'function') {
        try {
          obj = ns.default();
        } catch (_) {
          obj = new ns.default();
        }
      } else {
        obj = ns.default;
      }
    } else if (
      typeof ns.init === 'function' ||
      typeof ns.home === 'function'
    ) {
      obj = ns;
    }
    if (!obj && globalThis.__JS_SPIDER__) obj = globalThis.__JS_SPIDER__;
    if (!obj) throw new Error('爬虫未导出可用对象（__jsEvalReturn/default 均缺失）: ' + api);
    // init 与 JsSpider 同口径：cat 传 cfg 对象，其余传 ext（JSON 文本先解析）
    if (typeof obj.init === 'function') {
      if (cat) {
        const catExt = decodeCatExt(ext, api);
        await obj.init({
          stype: 3,
          skey: siteKey,
          sourceKey: siteKey,
          ext: looksLikeJson(catExt) ? JSON.parse(catExt) : catExt,
        });
      } else {
        await obj.init(looksLikeJson(ext) ? JSON.parse(ext) : ext);
      }
    }
    return obj;
  });
  sessions.delete(sessionKey);
  sessions.set(sessionKey, {
    spider,
    cfg: c,
    fingerprint,
    queue: Promise.resolve(),
  });
  // 会话封顶：Dart 侧从不发 close，源越开越多会无限占内存；
  // 逐出最久未用会话，Dart 拿「会话未打开」后自动重开自愈。
  while (sessions.size > 24) {
    const oldest = sessions.keys().next().value;
    if (oldest === sessionKey) break;
    const evicted = sessions.get(oldest);
    sessions.delete(oldest);
    if (evicted && lastCfg === evicted.cfg) {
      const rest = [...sessions.values()];
      lastCfg = rest.length ? rest[rest.length - 1].cfg : null;
    }
  }
  lastCfg = c;
  return { reused: false, cat, logs: drainLogs(c) };
}

function drainLogs(c) {
  const logs = c.logs || [];
  c.logs = [];
  return logs;
}

function resultToString(v) {
  if (v === null || v === undefined) return '';
  const s = typeof v === 'string' ? v : JSON.stringify(v);
  if (s === undefined) return '';
  // 结果上限：无界大结果经 JSON-lines 进主进程可 OOM
  if (s.length > 32 * 1024 * 1024) {
    throw new Error('源返回结果过大（超过 32MB）');
  }
  return s;
}

async function callSpider(session, method, args) {
  const sp = session.spider;
  const pick = (...names) => {
    for (const n of names) {
      if (typeof sp[n] === 'function') return sp[n].bind(sp);
    }
    return null;
  };
  let fn = null;
  let callArgs = args;
  switch (method) {
    case 'home':
      fn = pick('home', 'homeContent');
      break;
    case 'homeVod':
      fn = pick('homeVod', 'homeVideoContent');
      callArgs = [];
      break;
    case 'category':
      fn = pick('category', 'categoryContent');
      break;
    case 'detail': {
      const ids = args[0] || [];
      if (typeof sp.detailContent === 'function') {
        fn = sp.detailContent.bind(sp);
        callArgs = [ids];
      } else {
        fn = pick('detail');
        callArgs = [ids.length ? ids[0] : ''];
      }
      break;
    }
    case 'search':
      fn = pick('search', 'searchContent');
      break;
    case 'play':
      fn = pick('play', 'playerContent');
      callArgs = [args[0] || '', args[1] || '', []];
      break;
    case 'action':
      fn = pick('action');
      callArgs = [args[0] || '', ''];
      break;
    default:
      throw new Error('未知方法: ' + method);
  }
  if (!fn) return { result: '', missing: true };
  return { result: resultToString(await fn(...callArgs)), missing: false };
}

// proxy 双协议归一（与 JsSpider.proxyLocal 同语义）：
// from=catvod 走 proxy2/localProxy(urlParts, {header}) 回
// {code,buffer,content,headers}；其余走 proxy(params) 回五元组/对象。
// 返回 {missing, result}：missing 只表示源没实现 proxy（确定
// 未执行，可换引擎）；执行后回空是 result=null、missing=false，
// 不得混为一谈让上层换引擎重跑副作用（审计中等项）。
function proxyResult(status, contentType, buf, headers) {
  if (buf.length > 64 * 1024 * 1024) {
    throw new Error('proxy 返回过大（超过 64MB）');
  }
  return {
    missing: false,
    result: {
      status,
      contentType,
      bodyBase64: buf.toString('base64'),
      headers,
    },
  };
}

async function callProxy(session, params) {
  const sp = session.spider;
  if (params.from === 'catvod') {
    const fn = sp.proxy2 || sp.localProxy || sp.proxy;
    if (typeof fn !== 'function') return { missing: true, result: null };
    const urlParts = String(params.url || '').split('/');
    let header = {};
    try {
      if (params.header) header = JSON.parse(params.header);
    } catch (_) {}
    let r = await fn.call(sp, urlParts, { header });
    if (typeof r === 'string' && r) {
      try {
        r = JSON.parse(r);
      } catch (_) {
        return { missing: false, result: null };
      }
    }
    if (!r || typeof r !== 'object') return { missing: false, result: null };
    const headers = r.headers || null;
    let contentType = 'application/octet-stream';
    if (headers && typeof headers === 'object') {
      contentType =
        headers['Content-Type'] || headers['content-type'] || contentType;
    }
    const content = r.content ?? '';
    const body =
      r.buffer === 2
        ? Buffer.from(String(content), 'base64')
        : Buffer.isBuffer(content)
          ? content
          : Buffer.from(String(content), 'utf8');
    return proxyResult(Number(r.code) || 200, contentType, body, headers);
  }
  const fn = sp.proxy || sp.localProxy;
  if (typeof fn !== 'function') return { missing: true, result: null };
  let r = await fn.call(sp, params);
  if (typeof r === 'string' && r) {
    try {
      r = JSON.parse(r);
    } catch (_) {
      return { missing: false, result: null };
    }
  }
  if (Array.isArray(r)) {
    let body = r[2];
    let buf;
    if (Array.isArray(body) || body instanceof Uint8Array) {
      buf = Buffer.from(body);
    } else if (r.length > 4 && r[4] === 1 && typeof body === 'string') {
      const b64 = body.replace(/\s/g, '');
      buf = Buffer.from(
        b64.includes('base64,') ? b64.split('base64,').pop() : b64,
        'base64',
      );
    } else if (Buffer.isBuffer(body)) {
      buf = body;
    } else {
      buf = Buffer.from(String(body ?? ''), 'utf8');
    }
    return proxyResult(
      Number(r[0]) || 200,
      String(r[1] || 'application/octet-stream'),
      buf,
      r[3] || null,
    );
  }
  if (r && typeof r === 'object') {
    const body = r[2] ?? r.content ?? '';
    const buf = Buffer.isBuffer(body)
      ? body
      : Array.isArray(body) || body instanceof Uint8Array
        ? Buffer.from(body)
        : Buffer.from(String(body), 'utf8');
    return proxyResult(
      Number(r[0] ?? r.code) || 200,
      String(r[1] ?? r.type ?? 'application/octet-stream'),
      buf,
      r[3] ?? r.headers ?? null,
    );
  }
  return { missing: false, result: null };
}

function enqueue(session, task) {
  const run = session.queue.then(task, task);
  session.queue = run.then(
    () => {},
    () => {},
  );
  return run;
}

// ------------------------------------------------------------------
// TCP 服务
// ------------------------------------------------------------------
let lastActivity = Date.now();
let clientCount = 0;
let disconnectTimer = null;
let inFlight = 0;

async function handleMessage(msg) {
  lastActivity = Date.now();
  switch (msg.cmd) {
    case 'hello':
      return { pid: process.pid, node: process.version };
    case 'open': {
      const run = openChain.then(
        () => openSession(msg),
        () => openSession(msg),
      );
      openChain = run.then(
        () => {},
        () => {},
      );
      return await run;
    }
    case 'call': {
      const sessionKey = msg.sessionKey || msg.siteKey;
      const session = sessions.get(sessionKey);
      if (!session) throw new Error('源会话未打开: ' + msg.siteKey);
      sessions.delete(sessionKey);
      sessions.set(sessionKey, session);
      return await enqueue(session, () =>
        als.run(session.cfg, async () => {
          const r = await callSpider(session, msg.method, msg.args || []);
          return { result: r.result, missing: r.missing, logs: drainLogs(session.cfg) };
        }),
      );
    }
    case 'proxy': {
      const sessionKey = msg.sessionKey || msg.siteKey;
      const session = sessions.get(sessionKey);
      if (!session) throw new Error('源会话未打开: ' + msg.siteKey);
      sessions.delete(sessionKey);
      sessions.set(sessionKey, session);
      return await enqueue(session, () =>
        als.run(session.cfg, async () => {
          const r = await callProxy(session, msg.params || {});
          return { result: r.result, missing: r.missing, logs: drainLogs(session.cfg) };
        }),
      );
    }
    case 'close':
      sessions.delete(msg.sessionKey || msg.siteKey);
      return { closed: true };
    case 'shutdown':
      setTimeout(() => process.exit(0), 50);
      return { bye: true };
    default:
      throw new Error('未知命令: ' + msg.cmd);
  }
}

function startServer() {
  installHostGlobals();
  register('./spider_hooks.mjs', {
    parentURL: import.meta.url,
    data: { port: hooksChannel.port2 },
    transferList: [hooksChannel.port2],
  });
  const server = net.createServer((socket) => {
    clientCount++;
    if (disconnectTimer) {
      clearTimeout(disconnectTimer);
      disconnectTimer = null;
    }
    socket.setEncoding('utf8');
    let authed = false;
    let buffer = '';
    socket.on('data', (chunk) => {
      buffer += chunk;
      if (buffer.length > 16 * 1024 * 1024) {
        socket.destroy();
        return;
      }
      let idx;
      while ((idx = buffer.indexOf('\n')) >= 0) {
        const line = buffer.slice(0, idx);
        buffer = buffer.slice(idx + 1);
        if (!line.trim()) continue;
        let msg;
        try {
          msg = JSON.parse(line);
        } catch (_) {
          socket.destroy();
          return;
        }
        if (!authed) {
          if (msg.cmd !== 'hello' || !TOKEN || msg.token !== TOKEN) {
            out('unauthorized client rejected');
            socket.destroy();
            return;
          }
          authed = true;
        }
        inFlight++;
        handleMessage(msg).then(
          (result) => {
            try {
              socket.write(
                JSON.stringify({ id: msg.id, ok: true, result }) + '\n',
              );
            } catch (_) {}
          },
          (err) => {
            try {
              socket.write(
                JSON.stringify({
                  id: msg.id,
                  ok: false,
                  error: String((err && err.stack) || err).slice(0, 2000),
                }) + '\n',
              );
            } catch (_) {}
          },
        ).finally(() => {
          inFlight--;
          lastActivity = Date.now();
        });
      }
    });
    socket.on('error', () => {});
    socket.on('close', () => {
      clientCount--;
      if (clientCount <= 0) {
        disconnectTimer = setTimeout(() => {
          if (inFlight > 0) return; // 在途调用跑完再走空闲退出
          out('client disconnected, exit');
          process.exit(0);
        }, 30000);
      }
    });
  });
  server.on('error', (e) => {
    out('server error: ' + e);
    process.exit(2);
  });
  server.listen(PORT, '127.0.0.1', () => {
    out('listening 127.0.0.1:' + PORT + ' node ' + process.version);
  });
  setInterval(() => {
    if (inFlight === 0 && Date.now() - lastActivity > 10 * 60 * 1000) {
      out('idle 10min, exit');
      process.exit(0);
    }
  }, 30000).unref();
}

process.on('unhandledRejection', (e) => {
  out('unhandledRejection: ' + ((e && e.stack) || e));
});
process.on('uncaughtException', (e) => {
  out('uncaughtException: ' + ((e && e.stack) || e));
});

startServer();
