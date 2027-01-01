// The extension for Safari, as copy.sh puts it together. In Chromium, with an app that only this file plays: whether
// Safari does the same can be seen only there.
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import http from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import test, { after, afterEach, before, beforeEach } from 'node:test';
import assert from 'node:assert/strict';
import { launch, until } from './browser.mjs';
import { trustedOrigin } from '../extension/policy.js';

const path = (name) => fileURLToPath(new URL(name, import.meta.url));
const dir = mkdtempSync(join(tmpdir(), 'gluon-safari-'));
const made = join(dir, 'extension');
execFileSync(path('../safari/copy.sh'), [made]);
const { connectHost, senderOf } = await import('../safari/host.js');

test('it differs from the one for Chrome only in the files for Safari', () => {
  const read = (file) => JSON.parse(readFileSync(file, 'utf8'));
  const [ours, chromes] = [read(join(made, 'manifest.json')), read(path('../extension/manifest.json'))];
  assert.equal(ours.version, chromes.version);
  assert.deepEqual([ours.background, ours.icons], [chromes.background, chromes.icons]);
  assert.deepEqual([ours.permissions, ours.action], [['nativeMessaging'], undefined], 'the button in the toolbar is only in Chrome');
  assert.deepEqual(ours.content_scripts[0].js, ['safari.js', 'forms.js', 'content.js']);
  for (const name of ['content.js', 'forms.js', 'background.js', 'policy.js']) assert.ok(readFileSync(join(made, name)).equals(readFileSync(path(`../extension/${name}`))), name);
});

test('the app is asked once, and told when a question is taken back', async () => {
  const sent = [];
  let answer;
  globalThis.browser = { runtime: { id: 'x', sendNativeMessage: (to, m) => { sent.push(m); return new Promise((...f) => { answer = f; }); } } };
  const ask = () => {
    const got = [], host = connectHost();
    host.onMessage.addListener((m) => got.push(m));
    host.onDisconnect.addListener(() => got.push('ended'));
    host.postMessage({ op: 'save' });
    return { got, host };
  };
  const one = ask();
  answer[0]({ saved: 'yes' });
  await sleep(0);
  one.host.disconnect();
  assert.deepEqual([one.got, sent.length, sent[0].op], [[{ saved: 'yes' }], 1, 'save']);
  const two = ask(), [late] = answer;
  two.host.disconnect();
  assert.deepEqual(sent.slice(1).map((m) => m.op), ['save', 'cancel']);
  assert.equal(sent[1].call, sent[2].call);
  assert.notEqual(sent[0].call, sent[1].call);
  late({ saved: 'yes' });
  await sleep(0);
  assert.deepEqual(two.got, []);
  const three = ask();
  answer[1](new Error());
  await sleep(0);
  assert.deepEqual(three.got, ['ended']);
});

test('the site is that of the browser, also where Safari gives only the address', () => {
  const page = { id: 'x', tab: { id: 1 }, frameId: 0, url: 'https://example.com/login?a' };
  const site = (more) => trustedOrigin(senderOf({ ...page, ...more }), 'x');
  assert.equal(site(), 'https://example.com');
  assert.equal(site({ origin: 'https://other.test' }), 'https://other.test');
  for (const no of [{ origin: 'null' }, { origin: '' }, { url: undefined }, { url: 'http://example.com' }, { tab: undefined }, { id: 'y' }]) assert.equal(site(no), null);
});

// What Chromium has and Safari does not, taken away, and an app that is only played.
const LOGIN = '<form action="/welcome"><input id=user autocomplete=username><input id=pass type=password><button id=go>Go</button></form>';
const PAGES = {
  '/pay': '<form><input id=num autocomplete=cc-number><input id=exp autocomplete=cc-exp><input id=csc autocomplete=cc-csc></form>',
  '/shop': '<iframe id=one src="http://127.0.0.1:PORT/num" width=200 height=22></iframe><iframe id=two src="http://127.0.0.1:PORT/csc" width=200 height=22></iframe>',
  '/num': '<style>*{margin:0;border:0}</style><input id=num autocomplete=cc-number>',
  '/csc': '<style>*{margin:0;border:0}</style><input id=csc autocomplete=cc-csc>',
  '/login': LOGIN,
  '/sign-up': '<form action="/welcome"><input id=email type=email><input id=pass type=password><input id=again type=password><button id=go>Go</button></form>',
};
let server, base, browser, worker, page;
before(async () => {
  server = http.createServer((request, response) => {
    response.setHeader('content-type', 'text/html; charset=utf-8');
    if (request.url === '/sandboxed') response.setHeader('content-security-policy', 'sandbox allow-scripts allow-forms');
    response.end(`<!doctype html><body>${PAGES[request.url === '/sandboxed' ? '/sign-up' : request.url] ?? ''}`.replaceAll('PORT', server.address().port));
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  base = `http://localhost:${server.address().port}`;
  const change = (name, to) => writeFileSync(join(made, name), to(readFileSync(join(made, name), 'utf8')));
  // Not a global one: some versions of Chromium have a `browser` of their own, which would come back in its place.
  change('host.js', (text) => `globalThis.asked = []; globalThis.state = 'yes';
    const browser = { runtime: { id: chrome.runtime.id, sendNativeMessage: async (to, m) => { asked.push(m); return m.op === 'save' ? { saved: 'yes' } : m.op === 'fill' ? { 'cc-number': '4111111111111111', 'cc-exp-month': '09', 'cc-exp-year': '2031', 'cc-csc': '123' } : { state }; } } };\n${text}`);
  change('safari.js', (text) => `delete IntersectionObserverEntry.prototype.isVisible;\n${text}`);
  // The same ID as in Chrome, so that its background part can be found.
  const { key } = JSON.parse(readFileSync(path('../extension/manifest.json'), 'utf8'));
  change('manifest.json', (text) => JSON.stringify({ ...JSON.parse(text), key }));
  browser = launch(join(dir, 'profile'), made, []);
  const address = `chrome-extension://${readFileSync(path('../extension-id.txt'), 'utf8').trim()}/background.js`;
  await until(async () => (await browser.send('Target.getTargets')).targetInfos.some((t) => t.url === address), 'the extension', 60000);
  worker = await browser.worker(address);
  await until(() => worker('Boolean(globalThis.asked && chrome.runtime.onConnect.hasListeners())'), 'the background part');
});
after(async () => { await browser?.stop(); server?.closeAllConnections(); server?.close(); rmSync(dir, { recursive: true, force: true }); });
beforeEach(() => worker?.("asked = []; state = 'yes'"));
// When a test failed, how the page and the background part were.
const how = async (t) => {
  const limited = (p) => Promise.race([p, sleep(2000, 'no answer', { ref: false })]).catch(String);
  t.diagnostic(JSON.stringify({
    page: await limited(page.run('[document.hasFocus(), document.visibilityState, document.activeElement?.id, location.pathname, matchMedia("(prefers-color-scheme: dark)").matches]')),
    hint: await limited(page.hint()), asked: await limited(worker('asked')),
    answers: await limited(page.beside("new Promise((done) => { const p = chrome.runtime.connect(); p.onMessage.addListener(done); p.onDisconnect.addListener(() => done('ended')); p.postMessage({ op: 'available', kind: 'password' }); })")),
    logs: page.logs().map((l) => l.params).slice(-3),
  }));
};
afterEach(async (t) => { if (page && t.passed === false) await how(t); await page?.close(); page = null; });

const visit = async (name) => { page = await browser.open(base + name); await until(async () => (await page.beside('1')).length, 'our script'); };
const type = async (field, value) => {
  await page.run(`document.getElementById('${field}').focus()`);
  await page.call('Input.insertText', { text: value });
};
const go = async () => {
  const [x, y] = await page.run('(({ x, y, width, height }) => [x + width / 2, y + height / 2])(go.getBoundingClientRect())');
  await page.click(x, y);
};
const hint = () => until(page.hint, 'the button');
const click = async () => {
  await until(async () => (await page.hint())?.ready, 'a button that can be pressed');
  const { x, y } = await page.hint();
  await page.click(x, y);
};
const asked = async (op) => (await worker('asked')).filter((m) => m.op === op);

test('nothing is offered for a login: macOS does that', async () => {
  await visit('/login');
  for (const field of ['user', 'pass']) {
    await page.run(`${field}.focus()`);
    await sleep(500);
    await page.key('ArrowDown', 1);
    await sleep(200);
    assert.equal(await page.hint(), null, field);
  }
  assert.deepEqual(await worker('asked'), []);
});

test('a card is filled in after one click, as in Chrome', async () => {
  await visit('/pay');
  await page.run('num.focus()');
  await hint();
  assert.deepEqual((await worker('asked')).map((m) => [m.op, m.kind]), [['available', 'card']]);
  await click();
  await until(() => page.run("csc.value === '123'"), 'the card');
  assert.deepEqual(await page.run('[num.value, exp.value]'), ['4111111111111111', '09/31']);
  const [{ call, ...fill }] = await asked('fill');
  assert.ok(call);
  assert.deepEqual(fill, { op: 'fill', origin: base, kind: 'card', talk: '6' });
});

test('a card goes into the frames of a payment service', async () => {
  await visit('/shop');
  await until(async () => (await page.beside('1')).length === 3, 'our script in every document');
  const [x, y] = await page.run('(({ x, y }) => [x + 20, y + 10])(one.getBoundingClientRect())');
  await page.click(x, y);
  await hint();
  await click();
  await until(async () => (await page.beside("document.querySelector('input')?.value")).filter(Boolean).sort().join() === '123,4111111111111111', 'the card');
  const [fill] = await asked('fill');
  assert.deepEqual([fill.origin, fill.outer], [base.replace('localhost', '127.0.0.1'), base]);
});

test('what was typed is offered on the next page, and saved after the click', async () => {
  await visit('/login');
  await type('user', 'me');
  await type('pass', 'typed');
  await go();
  await until(() => page.run("location.pathname === '/welcome'").catch(() => false), 'the next page');
  await hint();
  assert.deepEqual(await asked('save'), []);
  await click();
  const [{ call, ...saved }] = await until(async () => { const all = await asked('save'); return all.length && all; }, 'the question');
  assert.deepEqual(saved, { op: 'save', origin: base, user: 'me', password: 'typed', talk: '6' });
  assert.ok(call);
  assert.deepEqual(await asked('fill'), []);
});

test('what macOS filled in is not offered', async () => {
  await visit('/login');
  // As it says so: an event of the browser that does not tell how the text came.
  await type('user', 'me');
  await page.beside("Object.defineProperty(InputEvent.prototype, 'inputType', { value: undefined }); 0");
  await type('pass', 'filled');
  await go();
  await until(() => page.run("location.pathname === '/welcome'").catch(() => false), 'the next page');
  await sleep(1500);
  assert.equal(await page.hint(), null);
});

test('a strong password is made and offered', async () => {
  await visit('/sign-up');
  await type('email', 'me@example.com');
  await page.run('pass.focus()');
  await hint();
  await click();
  const password = await until(() => page.run('pass.value === again.value && pass.value'), 'the password');
  assert.match(password, /^[A-Za-z2-9_.!-]{20}$/);
  await page.go(`${base}/welcome`);
  await hint();
  await click();
  const [saved] = await until(async () => { const all = await asked('save'); return all.length && all; }, 'the question');
  assert.deepEqual([saved.user, saved.password], ['me@example.com', password]);
});

test('no password is made on a page without a site of its own', async () => {
  await visit('/sandboxed');
  await page.run('pass.focus()');
  await sleep(700);
  assert.equal(await page.hint(), null);
  assert.deepEqual(await worker('asked'), []);
});

for (const [how, style] of [['that lets clicks through', 'background:#fff;pointer-events:none'], ['that can hardly be seen', 'background:#fff;opacity:.05;pointer-events:none']]) {
  test(`the button does nothing under something ${how}`, async () => {
    await visit('/sign-up');
    await page.run('pass.focus()');
    await until(async () => (await page.hint())?.ready, 'a button that can be pressed');
    const { x, y } = await page.hint();
    await page.run(`(() => { const d = document.createElement('div'); d.popover = 'manual';
      d.style.cssText = 'position:fixed;inset:0;width:100vw;height:100vh;margin:0;border:0;padding:0;${style}'; document.body.append(d); d.showPopover(); })()`);
    await page.click(x, y); // at once: before it looks again by itself
    await until(async () => !(await page.hint())?.ready, 'the button to notice');
    await page.click(x, y);
    await sleep(300);
    assert.equal(await page.run('pass.value'), '');
  });
}
