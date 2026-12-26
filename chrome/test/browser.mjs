// A small DevTools client over a pipe, so the tests need nothing but Node and a Chromium.
import { spawn } from 'node:child_process';
import { existsSync, readdirSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';

// Never falls back to an installed Chrome.
export function findChromium() {
  if (process.env.CHROMIUM) return process.env.CHROMIUM;
  const cache = join(homedir(), 'Library/Caches/ms-playwright');
  const app = 'chrome-mac-arm64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing';
  const found = (existsSync(cache) ? readdirSync(cache) : [])
    .filter((name) => /^chromium-\d+$/.test(name)).sort().map((name) => join(cache, name, app)).filter(existsSync);
  if (!found.length) throw new Error('Playwright Chromium not found; set CHROMIUM to a test browser');
  return found.at(-1);
}

export async function until(check, what, timeout = 8000) {
  for (const end = Date.now() + timeout; Date.now() < end; await sleep(30)) {
    const value = await check();
    if (value) return value;
  }
  throw new Error(`timed out waiting for ${what}`);
}

export function launch(profile, extension, extraArgs) {
  const child = spawn(findChromium(), [
    '--headless=new', '--remote-debugging-pipe', `--user-data-dir=${profile}`, '--no-first-run', '--no-default-browser-check',
    '--use-mock-keychain', '--password-store=basic', '--disable-background-networking', '--disable-component-update',
    `--disable-extensions-except=${extension}`, `--load-extension=${extension}`, ...extraArgs, 'about:blank',
  ], { stdio: ['ignore', 'ignore', 'pipe', 'pipe', 'pipe'] });
  const waiting = new Map();
  const events = [];
  let next = 0;
  let errors = '';
  let rest = Buffer.alloc(0);
  child.stderr.on('data', (data) => { errors = (errors + data).slice(-4000); });
  child.stdio[4].on('data', (data) => {
    rest = Buffer.concat([rest, data]);
    for (let end; (end = rest.indexOf(0)) >= 0; rest = rest.subarray(end + 1)) {
      const message = JSON.parse(rest.subarray(0, end));
      if (!message.id) { events.push(message); continue; }
      const { resolve, reject } = waiting.get(message.id);
      waiting.delete(message.id);
      if (message.error) reject(new Error(message.error.message)); else resolve(message.result);
    }
  });
  child.stdio[3].on('error', () => {});
  const exited = new Promise((resolve) => child.once('exit', resolve)).then(() => {
    for (const { reject } of waiting.values()) reject(new Error(`browser closed: ${errors}`));
  });
  const send = (method, params = {}, sessionId) => new Promise((resolve, reject) => {
    waiting.set(++next, { resolve, reject });
    child.stdio[3].write(`${JSON.stringify({ id: next, method, params, sessionId })}\0`);
  });

  const open = async (url) => {
    const { targetId } = await send('Target.createTarget', { url: 'about:blank' });
    const { sessionId } = await send('Target.attachToTarget', { targetId, flatten: true });
    const call = (method, params) => send(method, params, sessionId);
    await call('Runtime.enable');
    await call('Page.enable');
    await call('Emulation.setFocusEmulationEnabled', { enabled: true });
    const run = async (expression) => {
      const { result, exceptionDetails } = await call('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true });
      if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text);
      return result.value;
    };
    const go = async (to) => {
      const { errorText } = await call('Page.navigate', { url: to });
      if (errorText) throw new Error(errorText);
      await until(() => run(`location.href === ${JSON.stringify(to)} && document.readyState === 'complete'`).catch(() => false), to);
    };
    const click = async (x, y) => {
      for (const type of ['mousePressed', 'mouseReleased']) {
        await call('Input.dispatchMouseEvent', { type, x, y, button: 'left', clickCount: 1 });
      }
    };
    // The debugger sees into the closed shadow root; the page cannot.
    const hint = async () => {
      const { root } = await call('DOM.getDocument', { depth: -1, pierce: true });
      const find = (node) => (node.shadowRoots?.[0]?.shadowRootType === 'closed' && node.shadowRoots[0].children?.[0]?.nodeName === 'BUTTON'
        ? node.shadowRoots[0].children[0]
        : [...(node.children ?? []), ...(node.contentDocument ? [node.contentDocument] : [])].map(find).find(Boolean));
      const button = find(root);
      if (!button) return null;
      const { model } = await call('DOM.getBoxModel', { backendNodeId: button.backendNodeId });
      const [x, y, , , right, bottom] = model.content;
      return { text: button.children?.[0]?.nodeValue ?? button.nodeValue, x: (x + right) / 2, y: (y + bottom) / 2 };
    };
    const logs = () => events.filter((e) => e.sessionId === sessionId && /consoleAPICalled|exceptionThrown/.test(e.method));
    await go(url);
    return { run, go, click, hint, logs, call, close: () => send('Target.closeTarget', { targetId }) };
  };
  const stop = async () => { send('Browser.close').catch(() => {}); await Promise.race([exited, sleep(5000)]); child.kill('SIGKILL'); await exited; };
  return { open, send, stop };
}
