// CMplayer Pro Node 兜底：ESM 自定义加载钩子（module.register 注册，
// 跑在 Node 的 hooks 线程）。职责与 QuickJS 侧 TvBoxModuleLoader +
// _CacheModuleSource 同口径，自己写：
// - assets:// 按 catLib 候选目录探测（剥 js/lib/ 前缀）；
// - http/https 模块同步语义改为异步 fetch + 落盘缓存（24 小时
//   有效，文件名 sha1(url)_尾段，与 QJS 缓存同形；旧版 7 天
//   让源更新一周不生效。主模块带 cmv 参数时绕过缓存直拉，
//   下载失败回落旧缓存不断源）；
// - 相对/绝对本地路径、裸说明符（catLib 文件名猜测）解析；
// - pako/json5 说明符接到宿主预置全局（与 QJS preset 桩同语义）；
// - 缺失/无效模块返回空模块桩（与 QJS「缺依赖返回空模块」同降级），
//   命名导入缺导出仍会由 Node 在链接期报错并如实上抛；
// - 源码预处理：__JS_SPIDER__ 挂全局、BOM 剥离、require/__filename/
//   __dirname 按需注入、CJS 形态（module.exports 且无 import/export）
//   包一层转 ESM；//bb、//DRPY 是 QuickJS 字节码，Node 无法执行，
//   明确抛错。
// 配置（assetLibDirs/moduleCacheDir/headers/验证记账）按会话
// 身份分键、只放内存：桥接主脚本每次 open 经 MessagePort 推
// 送并等 ack，主模块 URL 带 cmcfg=<会话身份>，本钩子沿
// import 链传播该参数、按归属取配置。旧版全局一份配置落盘
// （含明文验证头）且跨源串扰，已废弃（审计中等项）。
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { pathToFileURL, fileURLToPath } from 'node:url';

const configRegistry = new Map(); // sessionKey -> config
let lastConfig = null;

export function initialize(data) {
  const port = data && data.port;
  if (!port) return;
  port.on('message', (msg) => {
    if (!msg || !msg.sessionKey) return;
    configRegistry.delete(msg.sessionKey);
    configRegistry.set(msg.sessionKey, msg.config || {});
    while (configRegistry.size > 32) {
      configRegistry.delete(configRegistry.keys().next().value);
    }
    lastConfig = msg.config || {};
    try {
      port.postMessage({ ack: msg.sessionKey });
    } catch (_) {}
  });
}

function cmcfgOf(url) {
  try {
    return new URL(url).searchParams.get('cmcfg') || '';
  } catch (_) {
    return '';
  }
}

function configFor(url) {
  const key = cmcfgOf(url || '');
  if (key && configRegistry.has(key)) return configRegistry.get(key);
  return lastConfig || {};
}

// 把父模块的 cmcfg 传播到子模块 URL，配置归属沿 import 链走
function withCfg(url, parent) {
  const key = cmcfgOf(parent || '');
  if (!key) return url;
  try {
    const u = new URL(url);
    if (!u.searchParams.has('cmcfg')) u.searchParams.set('cmcfg', key);
    return u.href;
  } catch (_) {
    return url;
  }
}

const EMPTY_STUB = [
  'const empty = null;',
  'export default empty;',
  'export const JSEncrypt = empty;',
  'export const NodeRSA = empty;',
  'export const pako = empty;',
  'export const JSON5 = empty;',
  'export const mb = empty;',
  'export const parse = empty;',
  'export const stringify = empty;',
  'export const inflate = empty;',
  'export const deflate = empty;',
  'export const gzip = empty;',
  'export const ungzip = empty;',
  'export const encrypt = empty;',
  'export const decrypt = empty;',
].join('\n');

const PAKO_STUB = [
  'const pako = globalThis.pako;',
  'export default pako;',
  'export const inflate = pako && pako.inflate;',
  'export const inflateRaw = pako && pako.inflateRaw;',
  'export const deflate = pako && pako.deflate;',
  'export const deflateRaw = pako && pako.deflateRaw;',
  'export const gzip = pako && pako.gzip;',
  'export const ungzip = pako && pako.ungzip;',
  'export const unzip = pako && pako.unzip;',
].join('\n');

const JSON5_STUB = [
  'const JSON5 = globalThis.JSON5;',
  'export default JSON5;',
  'export const parse = JSON5 && JSON5.parse;',
  'export const stringify = JSON5 && JSON5.stringify;',
].join('\n');

function isInvalidContent(content) {
  if (!content) return true;
  let trim = content.trim();
  if (trim.charCodeAt(0) === 0xfeff) trim = trim.slice(1).trim();
  const lower = trim.toLowerCase();
  return (
    lower.startsWith('<') ||
    lower.startsWith('{"code":404') ||
    lower.startsWith('404') ||
    lower.startsWith('not found')
  );
}

// assets://js/lib/<file> -> 候选目录探测（与 tvbox_core
// resolveAssetModule 同映射规则）。
function resolveAsset(spec, libDirs) {
  let rest = spec.slice('assets://'.length);
  while (rest.startsWith('/')) rest = rest.slice(1);
  if (rest.startsWith('js/lib/')) rest = rest.slice('js/lib/'.length);
  if (!rest || rest.includes('..')) return null;
  for (const dir of libDirs || []) {
    const p = path.join(dir, rest);
    if (fs.existsSync(p)) return p;
  }
  return null;
}

function fileCandidate(p) {
  if (fs.existsSync(p) && fs.statSync(p).isFile()) return p;
  for (const cand of [p + '.js', p + '.mjs', path.join(p, 'index.js')]) {
    if (fs.existsSync(cand)) return cand;
  }
  return null;
}

function emptyUrl(tag) {
  return 'cm-empty:' + encodeURIComponent(tag);
}

export async function resolve(specifier, context, nextResolve) {
  const parent = context.parentURL || '';
  const cfg = configFor(parent);
  if (specifier.includes('pako')) {
    return { url: 'cm-preset:pako', shortCircuit: true };
  }
  if (specifier.includes('json5')) {
    return { url: 'cm-preset:json5', shortCircuit: true };
  }
  if (specifier.startsWith('node:') || specifier.startsWith('data:')) {
    return nextResolve(specifier, context);
  }
  if (specifier.startsWith('assets://')) {
    const hit = resolveAsset(specifier, cfg.assetLibDirs);
    if (hit) {
      return { url: withCfg(pathToFileURL(hit).href, parent), shortCircuit: true };
    }
    console.error('[node-hooks] cat 库未找到: ' + specifier);
    return { url: emptyUrl(specifier), shortCircuit: true };
  }
  if (/^https?:\/\//.test(specifier)) {
    return { url: withCfg(specifier, parent), shortCircuit: true };
  }
  if (specifier.startsWith('file://')) {
    return { url: withCfg(specifier, parent), shortCircuit: true };
  }
  const isRelative =
    specifier.startsWith('./') ||
    specifier.startsWith('../') ||
    specifier === '.' ||
    specifier === '..';
  if (isRelative && /^https?:\/\//.test(parent)) {
    return {
      url: withCfg(new URL(specifier, parent).href, parent),
      shortCircuit: true,
    };
  }
  if (isRelative || specifier.startsWith('/')) {
    let base = null;
    if (parent.startsWith('file://')) {
      try {
        base = path.dirname(fileURLToPath(parent));
      } catch (_) {}
    }
    const p = specifier.startsWith('/')
      ? specifier
      : path.resolve(base || process.cwd(), specifier);
    const hit = fileCandidate(p);
    if (hit) {
      return { url: withCfg(pathToFileURL(hit).href, parent), shortCircuit: true };
    }
    console.error('[node-hooks] 本地模块未找到: ' + p);
    return { url: emptyUrl(specifier), shortCircuit: true };
  }
  // 裸说明符：先按 catLib 文件名猜测（cheerio -> cheerio.min.js 等），
  // 再按父模块同目录猜测；都没有则空模块降级（与 QJS 同口径）。
  const dirs = [...(cfg.assetLibDirs || [])];
  if (parent.startsWith('file://')) {
    try {
      dirs.push(path.dirname(fileURLToPath(parent)));
    } catch (_) {}
  }
  for (const dir of dirs) {
    for (const name of [
      specifier,
      specifier + '.js',
      specifier + '.min.js',
      path.join(specifier, 'index.js'),
    ]) {
      const p = path.join(dir, name);
      if (fs.existsSync(p) && fs.statSync(p).isFile()) {
        return { url: withCfg(pathToFileURL(p).href, parent), shortCircuit: true };
      }
    }
  }
  console.error('[node-hooks] 裸模块未找到，空模块降级: ' + specifier);
  return { url: emptyUrl(specifier), shortCircuit: true };
}

function cachePathFor(url, cfg) {
  const dir = cfg.moduleCacheDir || '';
  if (!dir) return '';
  const clean = stripCmv(url);
  // 缓存键含请求头/验证指纹：模块内容可能因 auth 不同而异，
  // 跨源共用一份缓存会串内容（实测第二源拿到第一源的 auth
  // 嵌入模块）。指纹只进哈希，不落明文。
  const cfgFp = crypto
    .createHash('sha1')
    .update(JSON.stringify(cfg.headers || {}) + '\n' + (cfg.authHeader || ''))
    .digest('hex');
  const digest = crypto
    .createHash('sha1')
    .update(clean + '\n' + cfgFp)
    .digest('hex');
  const tail =
    clean.split('?')[0].split('/').filter(Boolean).pop() || 'module.js';
  const safe = tail.replace(/[^\w.\-\u4e00-\u9fa5]/g, '_');
  return path.join(dir, digest + '_' + safe);
}

// 桥接给主模块 URL 加 cmv（内容指纹）与 cmcfg（配置归属）；
// 拉取与缓存键必须剥掉两者，拿到真实地址。
function stripCmv(url) {
  try {
    const u = new URL(url);
    u.searchParams.delete('cmv');
    u.searchParams.delete('cmcfg');
    return u.href;
  } catch (_) {
    return url;
  }
}

const MAX_MODULE_BYTES = 32 * 1024 * 1024;

// 流式读模块响应并封顶：旧版 resp.text() 无界进内存可 OOM
async function readBodyCapped(resp) {
  const reader = resp.body && resp.body.getReader ? resp.body.getReader() : null;
  if (!reader) {
    const text = await resp.text();
    if (text.length > MAX_MODULE_BYTES) throw new Error('module too large');
    return text;
  }
  const chunks = [];
  let total = 0;
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.length;
    if (total > MAX_MODULE_BYTES) {
      try {
        await reader.cancel();
      } catch (_) {}
      throw new Error('module too large');
    }
    chunks.push(Buffer.from(value));
  }
  return Buffer.concat(chunks).toString('utf8');
}

function readFileCapped(p) {
  if (fs.statSync(p).size > MAX_MODULE_BYTES) return null;
  return fs.readFileSync(p, 'utf8');
}

async function loadHttp(url, cfg) {
  const real = stripCmv(url);
  const cacheFile = cachePathFor(url, cfg);
  // 主模块重开时带 cmv 强制重新求值：绕过缓存读直拉新版
  // （旧版 cmv 只换求值键、内容仍吃 7 天缓存，源更新不生效）
  const bypassCache = /[?&]cmv=/.test(url);
  let stale = null;
  if (cacheFile && fs.existsSync(cacheFile)) {
    const age = Date.now() - fs.statSync(cacheFile).mtimeMs;
    const cached = readFileCapped(cacheFile);
    if (cached != null && !bypassCache && age < 24 * 3600 * 1000) {
      return cached;
    }
    stale = cached;
  }
  const headers = { ...(cfg.headers || {}) };
  try {
    const host = new URL(real).host;
    if (
      cfg.authHost &&
      cfg.authHeader &&
      host === cfg.authHost &&
      !headers.Authorization &&
      !headers.authorization
    ) {
      headers.Authorization = cfg.authHeader;
    }
  } catch (_) {}
  let text = null;
  try {
    // 手动重定向：跨域剥 Authorization；30s 超时不无限挂
    let current = real;
    let hdrs = headers;
    for (let i = 0; i <= 5; i++) {
      const resp = await fetch(current, {
        headers: hdrs,
        redirect: 'manual',
        signal: AbortSignal.timeout(30000),
      });
      const loc = resp.headers.get('location');
      if ([301, 302, 303, 307, 308].includes(resp.status) && loc) {
        const next = new URL(loc, current);
        if (next.origin !== new URL(current).origin) {
          hdrs = { ...hdrs };
          for (const k of Object.keys(hdrs)) {
            const lk = k.toLowerCase();
            if (lk === 'authorization' || lk === 'cookie') delete hdrs[k];
          }
        }
        current = next.href;
        continue;
      }
      if (!resp.ok) {
        console.error(
          '[node-hooks] 模块下载失败 ' + real + ' status=' + resp.status,
        );
        break;
      }
      text = await readBodyCapped(resp);
      break;
    }
  } catch (e) {
    console.error('[node-hooks] 模块下载异常 ' + real + ': ' + e);
  }
  if (text == null || isInvalidContent(text)) {
    // 下载失败/内容无效时回落旧缓存（哪怕已过期），不断源
    if (stale != null && !isInvalidContent(stale)) return stale;
    return text;
  }
  if (cacheFile) {
    try {
      fs.mkdirSync(path.dirname(cacheFile), { recursive: true });
      const tmp = cacheFile + '.tmp';
      fs.writeFileSync(tmp, text);
      fs.renameSync(tmp, cacheFile);
    } catch (_) {}
  }
  return text;
}

function prepareSource(source, url) {
  let s = source;
  if (s.charCodeAt(0) === 0xfeff) s = s.slice(1);
  if (s.startsWith('//bb') || s.startsWith('//DRPY')) {
    throw new Error('该源是 QuickJS 字节码（//bb//DRPY），Node 无法执行: ' + url);
  }
  if (s.includes('__JS_SPIDER__')) {
    s = s.split('__JS_SPIDER__').join('globalThis.__JS_SPIDER__');
  }
  const hasEsm = /(^|\n)\s*(import|export)\s/.test(s);
  const usesCjs =
    /\bmodule\.exports\b/.test(s) || /(^|\n)\s*exports\./.test(s);
  const prelude = [];
  if (/\brequire\s*\(/.test(s) && !/\b(const|let|var|function)\s+require\b/.test(s)) {
    prelude.push(
      "import { createRequire as __cmCreateRequire } from 'node:module';",
      'const require = __cmCreateRequire(import.meta.url);',
    );
  }
  if (/\b__filename\b/.test(s) && !/\b(const|let|var)\s+__filename\b/.test(s)) {
    prelude.push(
      "import { fileURLToPath as __cmFileURLToPath } from 'node:url';",
      'const __filename = __cmFileURLToPath(import.meta.url);',
    );
  }
  if (/\b__dirname\b/.test(s) && !/\b(const|let|var)\s+__dirname\b/.test(s)) {
    prelude.push(
      "import { dirname as __cmDirname } from 'node:path';",
      "import { fileURLToPath as __cmFileURLToPath2 } from 'node:url';",
      'const __dirname = __cmDirname(__cmFileURLToPath2(import.meta.url));',
    );
  }
  if (usesCjs && !hasEsm) {
    return [
      ...prelude,
      'const module = { exports: {} };',
      'const exports = module.exports;',
      s,
      'export default module.exports;',
    ].join('\n');
  }
  return prelude.length ? prelude.join('\n') + '\n' + s : s;
}

export async function load(url, context, nextLoad) {
  const cfg = configFor(url);
  if (url === 'cm-preset:pako') {
    return { format: 'module', source: PAKO_STUB, shortCircuit: true };
  }
  if (url === 'cm-preset:json5') {
    return { format: 'module', source: JSON5_STUB, shortCircuit: true };
  }
  if (url.startsWith('cm-empty:')) {
    return { format: 'module', source: EMPTY_STUB, shortCircuit: true };
  }
  if (/^https?:\/\//.test(url)) {
    const text = await loadHttp(url, cfg);
    if (text == null || isInvalidContent(text)) {
      console.error('[node-hooks] 远程模块内容无效，空模块降级: ' + url);
      return { format: 'module', source: EMPTY_STUB, shortCircuit: true };
    }
    if (stripCmv(url).split('?')[0].endsWith('.json')) {
      return { format: 'json', source: text, shortCircuit: true };
    }
    return {
      format: 'module',
      source: prepareSource(text, url),
      shortCircuit: true,
    };
  }
  if (url.startsWith('file://')) {
    const p = fileURLToPath(url);
    const text = readFileCapped(p);
    if (text == null) {
      console.error('[node-hooks] 本地模块过大，空模块降级: ' + p);
      return { format: 'module', source: EMPTY_STUB, shortCircuit: true };
    }
    if (p.endsWith('.json')) {
      return { format: 'json', source: text, shortCircuit: true };
    }
    if (p.endsWith('.cjs')) {
      return { format: 'commonjs', source: text, shortCircuit: true };
    }
    if (isInvalidContent(text)) {
      console.error('[node-hooks] 本地模块内容无效，空模块降级: ' + p);
      return { format: 'module', source: EMPTY_STUB, shortCircuit: true };
    }
    return {
      format: 'module',
      source: prepareSource(text, url),
      shortCircuit: true,
    };
  }
  return nextLoad(url, context);
}
