// Minimal zero-dependency headless Chrome CDP helper for Protectorate sleeves.
// Usage: node pt-browse.mjs <url> [--shot out.png] [--wait 1500] [--width 1280] [--height 720]
//        [--click x,y] [--key Key[:ms]] [--eval "expr"] [--timeout 20000]

import { spawn } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';

function parseArgs(argv) {
  const opts = {
    url: null,
    shot: null,
    waitMs: 1500,
    width: 1280,
    height: 720,
    timeoutMs: 20000,
    evalExpr: null,
    actions: [],
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--shot' && i + 1 < argv.length) opts.shot = argv[++i];
    else if (a === '--wait' && i + 1 < argv.length) opts.waitMs = Number(argv[++i]) || 0;
    else if (a === '--width' && i + 1 < argv.length) opts.width = Number(argv[++i]) || 1280;
    else if (a === '--height' && i + 1 < argv.length) opts.height = Number(argv[++i]) || 720;
    else if (a === '--timeout' && i + 1 < argv.length) opts.timeoutMs = Number(argv[++i]) || 20000;
    else if (a === '--eval' && i + 1 < argv.length) opts.evalExpr = argv[++i];
    else if (a === '--click' && i + 1 < argv.length) {
      const [x, y] = argv[++i].split(',').map(Number);
      if (Number.isFinite(x) && Number.isFinite(y)) opts.actions.push({ type: 'click', x, y });
    } else if (a === '--key' && i + 1 < argv.length) {
      const [key, ms] = argv[++i].split(':');
      opts.actions.push({ type: 'key', key, holdMs: Number(ms) || 100 });
    } else if (!a.startsWith('-') && !opts.url) {
      opts.url = a;
    }
  }
  return opts;
}

function findChrome() {
  const candidates = [
    process.env.CHROME_BIN,
    '/usr/bin/google-chrome',
    '/usr/bin/google-chrome-stable',
    '/usr/bin/chromium',
    '/usr/bin/chromium-browser',
  ].filter(Boolean);
  for (const c of candidates) {
    if (existsSync(c)) return c;
  }
  return 'google-chrome';
}

async function waitForWsUrl(port, deadline) {
  while (Date.now() < deadline) {
    try {
      const res = await fetch(`http://127.0.0.1:${port}/json/list`);
      if (res.ok) {
        const list = await res.json();
        const page = list.find((t) => t.type === 'page' && t.webSocketDebuggerUrl);
        if (page) return page.webSocketDebuggerUrl;
      }
    } catch {}
    await delay(100);
  }
  throw new Error('Timed out waiting for Chrome DevTools endpoint');
}

class CdpClient {
  constructor(ws) {
    this.ws = ws;
    this.nextId = 1;
    this.pending = new Map();
    this.handlers = new Map();
    ws.addEventListener('message', (ev) => {
      const msg = JSON.parse(String(ev.data));
      if (msg.id) {
        const p = this.pending.get(msg.id);
        if (p) {
          this.pending.delete(msg.id);
          if (msg.error) p.reject(new Error(msg.error.message || JSON.stringify(msg.error)));
          else p.resolve(msg.result);
        }
      } else if (msg.method) {
        const hs = this.handlers.get(msg.method);
        if (hs) for (const fn of hs) fn(msg.params);
      }
    });
  }
  on(method, fn) {
    if (!this.handlers.has(method)) this.handlers.set(method, []);
    this.handlers.get(method).push(fn);
  }
  send(method, params = {}) {
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.ws.send(JSON.stringify({ id, method, params }));
    });
  }
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (!opts.url) {
    console.error('usage: pt-browse.mjs <url> [--shot out.png] [--wait ms] [--width N] [--height N] [--click x,y] [--key K[:ms]] [--eval js]');
    process.exit(2);
  }

  const baseTmp = process.env.TMPDIR || tmpdir();
  const profileDir = mkdtempSync(join(baseTmp, 'pt-browse-'));
  const port = 9223 + Math.floor(Math.random() * 600);
  const chromeBin = findChrome();

  const chrome = spawn(chromeBin, [
    '--headless=new',
    '--no-sandbox',
    '--disable-gpu-sandbox',
    '--disable-dev-shm-usage',
    '--ignore-certificate-errors',
    '--use-gl=angle',
    '--use-angle=swiftshader-webgl',
    '--enable-unsafe-swiftshader',
    `--window-size=${opts.width},${opts.height}`,
    `--user-data-dir=${profileDir}`,
    `--remote-debugging-port=${port}`,
    'about:blank',
  ], {
    stdio: ['ignore', 'ignore', 'pipe'],
    env: { ...process.env, XDG_CONFIG_HOME: profileDir, XDG_CACHE_HOME: profileDir },
  });

  const consoleLogs = [];
  const errors = [];
  const failedRequests = [];
  const deadline = Date.now() + opts.timeoutMs;
  let ws = null;

  try {
    const wsUrl = await waitForWsUrl(port, Math.min(deadline, Date.now() + 8000));
    ws = new WebSocket(wsUrl);
    await new Promise((resolve, reject) => {
      ws.addEventListener('open', resolve, { once: true });
      ws.addEventListener('error', () => reject(new Error('WebSocket connect failed')), { once: true });
    });

    const cdp = new CdpClient(ws);
    await cdp.send('Page.enable');
    await cdp.send('Runtime.enable');
    await cdp.send('Network.enable');
    await cdp.send('Emulation.setDeviceMetricsOverride', {
      width: opts.width,
      height: opts.height,
      deviceScaleFactor: 1,
      mobile: false,
    });

    cdp.on('Runtime.consoleAPICalled', (p) => {
      const text = (p.args || []).map((a) => a.value ?? a.description ?? a.type).join(' ');
      consoleLogs.push({ level: p.type, text });
      if (p.type === 'error') errors.push(`console.error: ${text}`);
    });
    cdp.on('Runtime.exceptionThrown', (p) => {
      const ex = p.exceptionDetails || {};
      const msg = ex.exception?.description || ex.text || 'exception';
      errors.push(`exception: ${msg}`);
    });
    cdp.on('Network.loadingFailed', (p) => {
      failedRequests.push({ error: p.errorText, type: p.type });
    });
    cdp.on('Network.responseReceived', (p) => {
      if (p.response && p.response.status >= 400) {
        failedRequests.push({ status: p.response.status, url: p.response.url });
      }
    });

    const loaded = new Promise((resolve) => cdp.on('Page.loadEventFired', resolve));
    await cdp.send('Page.navigate', { url: opts.url });
    await Promise.race([loaded, delay(Math.max(500, deadline - Date.now()))]);
    if (opts.waitMs > 0) await delay(opts.waitMs);

    for (const act of opts.actions) {
      if (act.type === 'click') {
        await cdp.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: act.x, y: act.y });
        await cdp.send('Input.dispatchMouseEvent', { type: 'mousePressed', x: act.x, y: act.y, button: 'left', clickCount: 1 });
        await cdp.send('Input.dispatchMouseEvent', { type: 'mouseReleased', x: act.x, y: act.y, button: 'left', clickCount: 1 });
        await delay(100);
      } else if (act.type === 'key') {
        await cdp.send('Input.dispatchKeyEvent', { type: 'keyDown', key: act.key });
        await delay(act.holdMs);
        await cdp.send('Input.dispatchKeyEvent', { type: 'keyUp', key: act.key });
        await delay(50);
      }
    }

    let evalResult = undefined;
    if (opts.evalExpr) {
      const r = await cdp.send('Runtime.evaluate', {
        expression: opts.evalExpr,
        awaitPromise: true,
        returnByValue: true,
      });
      evalResult = r.result?.value ?? r.result?.description ?? null;
    }

    if (opts.shot) {
      const s = await cdp.send('Page.captureScreenshot', { format: 'png' });
      writeFileSync(opts.shot, Buffer.from(s.data, 'base64'));
    }

    const titleRes = await cdp.send('Runtime.evaluate', { expression: 'document.title', returnByValue: true });
    console.log(JSON.stringify({
      ok: errors.length === 0 && failedRequests.length === 0,
      url: opts.url,
      title: titleRes.result?.value ?? '',
      shot: opts.shot,
      eval: evalResult,
      errors,
      failedRequests,
      consoleCount: consoleLogs.length,
      consoleTail: consoleLogs.slice(-10),
    }, null, 2));
  } finally {
    if (ws) try { ws.close(); } catch {}
    try { chrome.kill('SIGKILL'); } catch {}
    try { rmSync(profileDir, { recursive: true, force: true }); } catch {}
  }
}

main().catch((err) => {
  console.error(JSON.stringify({ ok: false, error: err.message }));
  process.exit(1);
});
