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

export async function until(check, what, timeout = 30000) {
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
  const listeners = new Set();
  let next = 0;
  let errors = '';
  let rest = Buffer.alloc(0);
  child.stderr.on('data', (data) => { errors = (errors + data).slice(-4000); });
  child.stdio[4].on('data', (data) => {
    rest = Buffer.concat([rest, data]);
    for (let end; (end = rest.indexOf(0)) >= 0; rest = rest.subarray(end + 1)) {
      const message = JSON.parse(rest.subarray(0, end));
      if (!message.id) {
        events.push(message);
        for (const listener of listeners) listener(message);
        continue;
      }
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
    // The scripts of our extension, in every document of the page. A frame of another site has a session of its own.
    const scripts = new Map();
    const sessions = new Set([sessionId]);
    const enter = async (session) => {
      await send('Target.setAutoAttach', { autoAttach: true, waitForDebuggerOnStart: false, flatten: true }, session);
      await send('Runtime.enable', {}, session);
      await send('Debugger.enable', {}, session);
    };
    const listener = ({ method, params, sessionId: session }) => {
      if (!sessions.has(session)) return;
      if (method === 'Target.attachedToTarget') { sessions.add(params.sessionId); enter(params.sessionId).catch(() => {}); }
      // Its context alone is there before it runs. This comes when it starts, and what is evaluated next when it is done.
      if (method === 'Debugger.scriptParsed' && /^chrome-extension:.*\/content\.js$/.test(params.url)) {
        scripts.set(`${session} ${params.executionContextId}`, { session, contextId: params.executionContextId });
      }
      if (method === 'Runtime.executionContextDestroyed') scripts.delete(`${session} ${params.executionContextId}`);
      const left = method === 'Target.detachedFromTarget' ? params.sessionId : method === 'Runtime.executionContextsCleared' ? session : null;
      for (const [key, script] of scripts) if (script.session === left) scripts.delete(key);
    };
    listeners.add(listener);
    await enter(sessionId);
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
    // Into a frame of another site, as the owner does it, so that the page around knows where the focus is. A press
    // before the frame is drawn is lost, so the mouse moves over it until the frame hears of that.
    const clickIn = async (id, dx = 20, dy = 10) => {
      const [x, y, path] = await run(`(({ x, y }) => [x + ${dx}, y + ${dy}, new URL(${id}.src).pathname])(${id}.getBoundingClientRect())`);
      const inIt = async (expression) => (await beside(`location.pathname === ${JSON.stringify(path)} && (${expression})`)).some(Boolean);
      await inIt("globalThis.moved = false, addEventListener('mousemove', () => { moved = true; }, { capture: true, once: true }), true");
      let moves = 0;
      await until(async () => {
        await call('Input.dispatchMouseEvent', { type: 'mouseMoved', x: x + (moves++ % 2), y });
        return inIt('moved');
      }, 'a frame that takes the mouse');
      await click(x, y);
    };
    // As a real key press, with its modifier.
    const key = async (name, modifiers = 0) => {
      for (const type of ['rawKeyDown', 'keyUp']) await call('Input.dispatchKeyEvent', { type, key: name, code: name, modifiers });
    };
    // The debugger sees into the closed shadow root; the page cannot.
    const hint = async () => {
      const { root } = await call('DOM.getDocument', { depth: -1, pierce: true });
      const find = (node) => (node.shadowRoots?.[0]?.shadowRootType === 'closed' && node.shadowRoots[0].children?.[0]?.nodeName === 'BUTTON'
        ? node.shadowRoots[0].children[0]
        : [...(node.children ?? []), ...(node.contentDocument ? [node.contentDocument] : [])].map(find).find(Boolean));
      const button = find(root);
      if (!button) return null;
      const { model } = await call('DOM.getBoxModel', { backendNodeId: button.backendNodeId }).catch(() => ({})); // gone meanwhile
      if (!model) return null;
      const [x, y, , , right, bottom] = model.content;
      const color = /[;^ ]color: ?([^;]+)/.exec(button.attributes[button.attributes.indexOf('style') + 1])?.[1];
      const label = button.children.find((child) => child.nodeName === 'SPAN');
      return { text: label.children?.[0]?.nodeValue ?? label.nodeValue, ready: color === 'rgb(17, 17, 17)', x: (x + right) / 2, y: (y + bottom) / 2 };
    };
    // Runs beside our script in each document that has it.
    const beside = (expression) => Promise.all([...scripts.values()].map(async ({ session, contextId }) => {
      const { result, exceptionDetails } = await send('Runtime.evaluate', { expression, contextId, awaitPromise: true, returnByValue: true }, session);
      if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text);
      return result.value;
    }));
    // In the frame of another site whose address ends so. The focus there has to be real.
    const sessionOf = async (end) => {
      for (const { session, contextId } of scripts.values()) {
        const { result } = await send('Runtime.evaluate', { expression: 'location.pathname', contextId, returnByValue: true }, session);
        if (result.value === end) return session;
      }
      throw new Error(`no frame ${end}`);
    };
    const keyIn = async (frame, name, modifiers = 0) => {
      const session = await sessionOf(frame);
      for (const type of ['rawKeyDown', 'keyUp']) await send('Input.dispatchKeyEvent', { type, key: name, code: name, modifiers }, session);
    };
    const textIn = async (frame, text) => send('Input.insertText', { text }, await sessionOf(frame));
    const logs = () => events.filter((e) => e.sessionId === sessionId && /consoleAPICalled|exceptionThrown/.test(e.method));
    await go(url);
    const close = () => { listeners.delete(listener); return send('Target.closeTarget', { targetId }); };
    return { run, go, click, clickIn, key, keyIn, textIn, hint, beside, logs, call, close };
  };
  // Runs in the background part of the extension. Being watched, it is not ended for having nothing to do.
  const worker = async (url) => {
    const { targetInfos } = await send('Target.getTargets');
    const { sessionId } = await send('Target.attachToTarget', { targetId: targetInfos.find((t) => t.url === url).targetId, flatten: true });
    return async (expression) => {
      const { result, exceptionDetails } = await send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true }, sessionId);
      if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text);
      return result.value;
    };
  };
  const stop = async () => { send('Browser.close').catch(() => {}); await Promise.race([exited, sleep(5000)]); child.kill('SIGKILL'); await exited; };
  return { open, send, worker, stop };
}
