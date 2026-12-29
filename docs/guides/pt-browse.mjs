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

function remainingMs(deadline) {
  return Math.max(0, deadline - Date.now());
}

function attachStderrMonitor(chrome, deadline) {
  let stderrTail = '';
  let resolved = false;
  let settled = false;
  let resolveFn;
  let rejectFn;
  let timer = null;

  const readyPromise = new Promise((resolve, reject) => {
    resolveFn = resolve;
    rejectFn = reject;
  });

  const finish = (err, wsUrl) => {
    if (settled) return;
    settled = true;
    if (timer) clearTimeout(timer);
    if (err) rejectFn(err);
    else {
      resolved = true;
      resolveFn(wsUrl);
    }
  };

  timer = setTimeout(() => {
    finish(new Error(`Timed out waiting for Chrome DevTools endpoint (stderr: ${stderrTail.slice(-400).trim()})`));
  }, Math.max(500, remainingMs(deadline)));

  if (chrome.stderr) {
    chrome.stderr.setEncoding('utf8');
    chrome.stderr.on('data', (chunk) => {
      stderrTail = (stderrTail + chunk).slice(-8192);
      if (!resolved) {
        const m = stderrTail.match(/DevTools listening on (ws:\/\/\S+)/);
        if (m) finish(null, m[1]);
      }
    });
  }

  chrome.on('error', (err) => {
    finish(new Error(`Failed to launch Chrome: ${err.message}`));
  });
  chrome.on('exit', (code, signal) => {
    finish(new Error(`Chrome exited before DevTools ready (code=${code}, signal=${signal}; stderr: ${stderrTail.slice(-400).trim()})`));
  });

  return readyPromise;
}

async function waitForPageWsUrl(browserWsUrl, deadline) {
  const port = new URL(browserWsUrl).port;
  while (Date.now() < deadline) {
    try {
      const res = await fetch(`http://127.0.0.1:${port}/json/list`, {
        signal: AbortSignal.timeout(Math.max(500, remainingMs(deadline))),
      });
      if (res.ok) {
        const list = await res.json();
        const page = list.find((t) => t.type === 'page' && t.webSocketDebuggerUrl);
        if (page) return page.webSocketDebuggerUrl;
      }
    } catch {}
    await delay(Math.min(100, Math.max(10, remainingMs(deadline))));
  }
  throw new Error('Timed out waiting for Chrome page target');
}

class CdpClient {
  constructor(ws, deadline) {
    this.ws = ws;
    this.deadline = deadline;
    this.nextId = 1;
    this.pending = new Map();
    this.handlers = new Map();
    const failAll = (err) => {
      for (const p of this.pending.values()) {
        clearTimeout(p.timer);
        p.reject(err);
      }
      this.pending.clear();
    };
    ws.addEventListener('close', () => failAll(new Error('WebSocket closed')));
    ws.addEventListener('error', () => failAll(new Error('WebSocket error')));
    ws.addEventListener('message', (ev) => {
      const msg = JSON.parse(String(ev.data));
      if (msg.id) {
        const p = this.pending.get(msg.id);
        if (p) {
          this.pending.delete(msg.id);
          clearTimeout(p.timer);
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
    const left = remainingMs(this.deadline);
    if (left <= 0) {
      return Promise.reject(new Error(`Timed out before CDP request ${method}`));
    }
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        if (this.pending.delete(id)) {
          reject(new Error(`CDP request ${method} timed out`));
        }
      }, left);
      this.pending.set(id, { resolve, reject, timer });
      try {
        this.ws.send(JSON.stringify({ id, method, params }));
      } catch (err) {
        clearTimeout(timer);
        this.pending.delete(id);
        reject(err);
      }
    });
  }
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (!opts.url) {
    console.error('usage: pt-browse.mjs <url> [--shot out.png] [--wait ms] [--width N] [--height N] [--click x,y] [--key K[:ms]] [--eval js]');
    process.exit(2);
  }

  const rawTmp = process.env.TMPDIR || tmpdir();
  const baseTmp = rawTmp.length > 48 && existsSync('/tmp') ? '/tmp' : rawTmp;
  const profileDir = mkdtempSync(join(baseTmp, 'ptb-'));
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
    '--remote-debugging-port=0',
    'about:blank',
  ], {
    detached: true,
    stdio: ['ignore', 'ignore', 'pipe'],
    env: { ...process.env, XDG_CONFIG_HOME: profileDir, XDG_CACHE_HOME: profileDir },
  });

  const consoleLogs = [];
  const errors = [];
  const failedRequests = [];
  const deadline = Date.now() + opts.timeoutMs;
  const browserWsPromise = attachStderrMonitor(chrome, Math.min(deadline, Date.now() + 8000));
  let ws = null;

  try {
    const browserWsUrl = await browserWsPromise;
    const wsUrl = await waitForPageWsUrl(browserWsUrl, Math.min(deadline, Date.now() + 8000));
    ws = new WebSocket(wsUrl);
    await new Promise((resolve, reject) => {
      const left = remainingMs(deadline);
      if (left <= 0) {
        reject(new Error('Timed out before WebSocket connect'));
        return;
      }
      let settled = false;
      const timer = setTimeout(() => {
        if (settled) return;
        settled = true;
        try { ws.close(); } catch {}
        reject(new Error('WebSocket connect timed out'));
      }, left);
      ws.addEventListener('open', () => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        resolve();
      }, { once: true });
      ws.addEventListener('error', () => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        reject(new Error('WebSocket connect failed'));
      }, { once: true });
    });

    const cdp = new CdpClient(ws, deadline);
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
    await Promise.race([loaded, delay(Math.max(500, remainingMs(deadline)))]);
    if (opts.waitMs > 0 && remainingMs(deadline) > 0) {
      await delay(Math.min(opts.waitMs, remainingMs(deadline)));
    }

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
    if (chrome.pid) {
      try {
        process.kill(-chrome.pid, 'SIGKILL');
      } catch {
        try { chrome.kill('SIGKILL'); } catch {}
      }
    }
    try { rmSync(profileDir, { recursive: true, force: true }); } catch {}
  }
}

main().catch((err) => {
  console.error(JSON.stringify({ ok: false, error: err.message }));
  process.exit(1);
});
