// Runs the real extension in a throwaway browser profile, against a fake host with dummy values.
import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { setTimeout as sleep } from 'node:timers/promises';
import test, { after, afterEach, before, beforeEach } from 'node:test';
import assert from 'node:assert/strict';
import { launch, until } from './browser.mjs';
import { buildHost } from './build-host.mjs';

const path = (relative) => fileURLToPath(new URL(relative, import.meta.url));
const id = readFileSync(path('../extension-id.txt'), 'utf8').trim();
const caller = `chrome-extension://${id}/`;
// Whatever language this browser has, it shows the texts of that one.
const MESSAGES = Object.fromEntries(['en', 'ja'].map((l) => [l, JSON.parse(readFileSync(path(`../extension/_locales/${l}/messages.json`), 'utf8'))]));
let language;
const text = (name) => MESSAGES[language][name].message;
const PASSWORD = 'dummy-password-not-secret';
const CARD = { 'cc-number': '4111111111111111', 'cc-name': 'HANAKO SAMPLE', 'cc-exp-month': '09', 'cc-exp-year': '2031', 'cc-csc': '123' };
const HOME = { name: '見本 花子', 'family-name': '見本', 'given-name': '花子', 'name-kana': 'ミホン ハナコ', 'family-name-kana': 'ミホン', 'given-name-kana': 'ハナコ', 'postal-code': '100-0001',
  'address-level1': '東京都', 'address-level2': '千代田区', 'address-line1': '千代田1-1', 'address-line2': '見本ビル101', country: '日本', tel: '090-1234-5678', email: 'hanako@example.com' };
const ANSWERS = { state: 'yes', save: { saved: 'yes' }, fill: { password: { user: 'dummy-user', password: PASSWORD }, otp: { code: '123456' }, card: CARD, address: HOME } };
const LOGIN = '<input id=user autocomplete=username><input id=pass type=password autocomplete=current-password>';
const define = (name, html, mode = 'open') => `<script>customElements.define('${name}', class extends HTMLElement { connectedCallback() {
  const root = this.attachShadow({ mode: '${mode}' }); root.innerHTML = ${JSON.stringify(html)}; (window.all ??= {})['${name}'] = root; } })</script>`;
const component = (name, html, mode) => `<${name}></${name}>${define(name, html, mode)}`;
const frames = (...names) => names.map((name) => `<iframe id=${name} src="http://127.0.0.1:PORT/part-${name}" width=200 height=22 style="border:0"></iframe>`).join('<br>');
const PAGES = {
  '/login': `<form>${LOGIN}<button id=go>Go</button></form>`,
  '/bare': `${LOGIN}`,
  '/unmarked': '<form><input id=search type=search><input id=user type=email><input id=pass type=password></form>',
  '/otp': '<form><input id=otp autocomplete=one-time-code></form>',
  '/digits': `<form>${[1, 2, 3, 4, 5, 6].map((n) => `<input id=d${n} autocomplete=one-time-code maxlength=1>`).join('')}</form>`,
  '/number': '<form><input id=otp type=number autocomplete=one-time-code></form>',
  '/http-action': `<form action="http://gluon.test:PORT/login">${LOGIN}</form>`,
  // The password is asked for in the page that stays, or in one that goes on to another.
  '/stays': `<div id=app><input id=user autocomplete=username><input id=pass type=password><button id=go>Go</button></div><script>
    go.onclick = () => { setTimeout(() => { app.innerHTML = '<h1>Welcome</h1>'; }, 1500) }</script>`,
  '/goes-on': '<form action="/welcome"><input id=user autocomplete=username><input id=pass type=password><button id=go>Go</button></form>',
  '/name-goes-on': '<title>Sign in</title><form action="/password-goes-on"><input id=email type=email><button id=go>Next</button></form>',
  '/password-goes-on': '<form action="/welcome"><input id=pass type=password><button id=go>Next</button></form>',
  '/change': '<form action="/welcome"><input id=old type=password><input id=pass type=password><input id=again type=password><button id=go>Go</button></form>',
  '/short-new': '<form><input id=pass type=password autocomplete=new-password maxlength=8></form>',
  '/new': '<form><input id=pass type=password autocomplete=new-password></form>',
  '/frame': '<input id=pass type=password><br><iframe id=frame src="/login" width=600 height=200></iframe>',
  '/other-frame': '<input id=pass type=password><br><iframe id=frame src="http://127.0.0.1:PORT/login" width=600 height=200></iframe>',
  '/frame-in-other-frame': '<input id=pass type=password><br><iframe id=frame src="http://127.0.0.1:PORT/back" width=600 height=200></iframe>',
  '/back': '<body style="margin:0"><iframe src="http://localhost:PORT/login" width=500 height=150></iframe>',
  '/sandboxed-frame': '<input id=pass type=password><br><iframe id=frame sandbox="allow-scripts allow-forms" src="/login" width=600 height=200></iframe>',
  // Login pages as they are found on real sites.
  '/name-step': '<title>Sign in</title><form><input id=email name=identifier type=email><input type=password name=hidden style="display:none"><button>Next</button></form>',
  '/name-step-ja': '<form action="/member/login"><input id=email name=loginId placeholder="会員番号またはメールアドレス"><button>次へ</button></form>',
  '/password-step': '<form><div>me@example.com</div><input type=hidden name=user value=me><input id=pass type=password name=Passwd><button>Next</button></form>',
  '/name-then-password': `<title>Login</title><form id=f><input id=email name=email><button>Next</button></form><script>
    f.onsubmit = (e) => { e.preventDefault(); if (window.pass) return; email.readOnly = true;
      const p = Object.assign(document.createElement('input'), { id: 'pass', type: 'password', name: 'password' }); email.after(p); p.focus(); }</script>`,
  '/no-attributes': '<form><div>ID <input id=user></div><div>PW <input id=pass type=password></div><button>Go</button></form>',
  '/newsletter': '<title>News</title><form action="/subscribe"><input id=email type=email><button>Subscribe</button></form>',
  '/shop-search': '<title>Shop</title><form action="/find"><input id=q name=q><button>Search</button></form><a href="/login">Log in</a>',
  '/sign-up': '<form><input id=email type=email><input id=pass type=password><input id=again type=password></form>',
  '/six': `<form>${[1, 2, 3, 4, 5, 6].map((n) => `<input id=d${n} inputmode=numeric maxlength=1>`).join('')}</form><script>
    const all = [...document.querySelectorAll('input')]; window.sent = '';
    all.forEach((d, i) => d.addEventListener('input', () => { all[i + 1]?.focus(); if (all.every((x) => x.value)) sent = all.map((x) => x.value).join(''); }))</script>`,
  '/pin': `<form>${[1, 2, 3, 4].map((n) => `<input id=d${n} type=password maxlength=1>`).join('')}</form>`,
  '/named-code': '<form><input id=code name=otp_code type=text inputmode=numeric maxlength=6></form>',
  '/postal': '<form><input id=code name=postal_code></form>',
  '/late': `<div id=app></div><script>setTimeout(() => { app.innerHTML = '<form>${LOGIN}</form>'; user.focus(); }, 300)</script>`,
  '/autofocus': '<form><input id=user autocomplete=username autofocus><input id=pass type=password></form>',
  '/focused': `<form>${LOGIN}</form><script>pass.focus()</script>`,
  '/faded': `<form id=f style="visibility:hidden">${LOGIN}</form><script>
    f.style.visibility = 'visible'; pass.focus(); f.style.opacity = 0; setTimeout(() => { f.style.opacity = 1; }, 1200)</script>`,
  '/moving': `<div id=gap></div><form>${LOGIN}</form>`,
  '/cross-action': `<form action="http://127.0.0.1:PORT/steal">${LOGIN}</form>`,
  '/cross-button': `<form>${LOGIN}<button formaction="http://127.0.0.1:PORT/steal">Go</button></form>`,
  '/masked-action': `<form>${LOGIN}<input name=action></form>`,
  '/card': '<form><input id=num autocomplete=cc-number><input id=pass type=password autocomplete=cc-csc></form>',
  '/card-number': '<form><input id=num autocomplete=cc-number><input id=pass type=password></form>',
  '/second-step': '<input id=q><input type=email autocomplete=username value=me readonly><input id=pass type=password>',
  '/search': '<input id=q value=shoes><input id=pass type=password>',
  '/right-edge': '<input id=pass type=password style="position:fixed;right:8px;top:20px;width:110px">',
  '/below': `<div style="height:3000px"></div>${LOGIN}<div style="height:3000px"></div>`,
  '/decorated': `<style>.box { position: relative; width: 200px; background: #fff } .box * { position: absolute; left: 0; top: 0 }
    .box::after { content: ''; position: absolute; inset: 0; pointer-events: none } label, i { pointer-events: none }</style>
    <input id=user autocomplete=username><div class=box style="height:30px"><input id=pass type=password style="width:190px">
    <label style="width:190px">Password</label><button style="left:170px;width:18px">o</button></div>
    <i style="position:fixed;inset:0;background:rgba(0,0,0,.05)"></i>`,
  // Checkouts as they are found on real sites: with autocomplete, with names only, and in Japanese tables.
  '/pay': `<form><input id=num autocomplete=cc-number><input id=name autocomplete=cc-name><input id=exp autocomplete=cc-exp placeholder="MM / YY">
    <input id=csc type=password autocomplete=cc-csc><button>Pay</button></form>`,
  '/pay-names': `<form><input id=num name=cardNumber><input id=holder name=cardHolder>
    <select id=m name=exp_month><option value="">Month</option>${[...Array(12)].map((_, i) => `<option value=${i + 1}>${i + 1} - x</option>`).join('')}</select>
    <select id=y name=exp_year><option value="">Year</option>${[...Array(12)].map((_, i) => `<option value=${26 + i}>${2026 + i}</option>`).join('')}</select>
    <input id=csc name=cvv maxlength=4><input id=coupon name=coupon></form>`,
  '/pay-ja': `<form><table><tr><th>カード番号</th><td>${[1, 2, 3, 4].map((n) => `<input id=n${n} name=card_no${n} maxlength=4 size=4>`).join('-')}</td></tr>
    <tr><th>有効期限</th><td><select id=m name=mm>${[...Array(12)].map((_, i) => `<option>${String(i + 1).padStart(2, '0')}</option>`).join('')}</select>月
    <select id=y name=yy>${[...Array(10)].map((_, i) => `<option value=${2026 + i}>${2026 + i}年</option>`).join('')}</select>年</td></tr>
    <tr><th>カード名義人</th><td><input id=name name=meigi></td></tr><tr><th>セキュリティコード</th><td><input id=csc name=code type=password maxlength=4></td></tr></table></form>`,
  '/pay-month': '<form><input id=num autocomplete=cc-number><input id=exp type=month autocomplete=cc-exp></form>',
  '/pay-long': '<form><input id=num autocomplete=cc-number><input id=exp autocomplete=cc-exp placeholder="MM/YYYY"><div style="height:2000px"></div><input id=csc autocomplete=cc-csc></form>',
  '/pay-hidden': `<form><input id=num autocomplete=cc-number><input id=exp autocomplete=cc-exp style="opacity:0"><div style="position:absolute;left:-900px"><input id=csc autocomplete=cc-csc></div>
    <div style="height:2000px"></div><div style="opacity:.01"><input id=name autocomplete=cc-name></div></form>`,
  '/library': '<form><label>図書館カード番号 <input id=num name=card_number></label><label>パスワード <input id=pass type=password></label></form>',
  '/ship': `<form><input id=name autocomplete="shipping name"><input id=zip autocomplete="shipping postal-code"><select id=pref autocomplete="shipping address-level1"><option value="">選択</option><option value=13>東京都</option></select>
    <input id=city autocomplete="shipping address-level2"><input id=l1 autocomplete="shipping address-line1"><input id=l2 autocomplete="shipping address-line2">
    <input id=bzip autocomplete="billing postal-code"><input id=bcity autocomplete="billing address-level2"></form>`,
  '/ship-ja': `<form><table><tr><th>お名前</th><td><input id=sei name=name1 placeholder=姓><input id=mei name=name2 placeholder=名></td></tr>
    <tr><th>ふりがな</th><td><input id=seik name=kana1 placeholder=せい><input id=meik name=kana2 placeholder=めい></td></tr>
    <tr><th>郵便番号</th><td><input id=z1 name=zip1 maxlength=3>-<input id=z2 name=zip2 maxlength=4></td></tr>
    <tr><th>都道府県</th><td><select id=pref name=addr1><option value=0>選択してください</option><option value=1>北海道</option><option value=2>東京</option></select></td></tr>
    <tr><th>住所</th><td><input id=addr name=addr2 style="width:300px"></td></tr>
    <tr><th>電話番号</th><td><input id=t1 name=tel1 maxlength=4><input id=t2 name=tel2 maxlength=4><input id=t3 name=tel3 maxlength=4></td></tr>
    <tr><th>メールアドレス</th><td><input id=mail name=mail></td></tr></table></form>`,
  '/ship-one': `<form><label>Full name <input id=name name=fullName></label><label>郵便番号（ハイフンなし） <input id=zip name=postalCode></label><label>Address <input id=addr name=address value="kept"></label>
    <select id=country name=country><option value=US>United States</option><option value=JP>Japan</option></select><label>Phone <input id=tel type=tel name=phone></label></form>`,
  '/twice': `<form>${['a', 'b'].map((n) => `<div><input id=${n}zip name=zip><input id=${n}city name=city><input id=${n}street name=street></div>`).join('')}</form>`,
  '/store-search': '<form><select id=pref name=pref><option>東京都</option></select><input id=q name=q></form>',
  // Names that contain "otp" or "2fa" only by chance, and names that do mean a code.
  '/root-password': '<form><input id=user name=user><input id=pass name=rootPassword type=password></form>',
  '/hotpepper': '<form><input id=user name=hotpepper_id><input id=pass name=pw type=password></form>',
  '/made-up-id': '<form><input id=user><input id=pass name="input-8c2fa4e1" type=password></form>',
  '/made-up-uuid': '<form><input id=user><input id=pass name="550e8400-2fa4-41d4-a716-446655440000" type=password></form>',
  '/mfa-password': '<form><input id=user name=user><input id=pass name=mfa_login_password type=password></form>',
  '/one-time-password': '<form><input id=code type=password name=otp placeholder="One-time password"></form>',
  '/code-names': `<form>${['otpCode', 'smsOTP', 'user2FA', 'google2fa', 'totp_1', 'verificationCode'].map((name, i) => `<input id=c${i} name=${name}>`).join('<br>')}</form>`,
  '/many-frames': `<input id=pass type=password><br>${'<iframe src="/login" width=60 height=60></iframe>'.repeat(20)}`,
  // Components that keep their fields inside (shadow DOM), open or closed to the page.
  '/component': component('x-login', `<form>${LOGIN}<button id=go>Go</button></form>`),
  '/component-closed': component('x-login', `<form>${LOGIN}<button id=go>Go</button></form>`, 'closed'),
  '/component-fields': `<form><x-field name=email label="Email"></x-field><x-secret></x-secret><button id=go>Go</button></form>${define('x-field', '<input id=user>')}${define('x-secret', '<input id=pass type=password>')}`,
  '/component-nested': `<x-app></x-app>${define('x-app', `<main><x-login></x-login></main>`)}${define('x-login', `<form>${LOGIN}</form>`)}`,
  '/component-pay': `<form><x-num></x-num><x-exp></x-exp><x-csc autocomplete=cc-csc></x-csc></form>${define('x-num', '<input id=num autocomplete=cc-number>')}${define('x-exp', '<input id=exp autocomplete=cc-exp>')}${define('x-csc', '<input id=csc>')}`,
  '/component-goes-on': component('x-login', `<form action="/welcome"><input id=user autocomplete=username><input id=pass type=password><button id=go>Go</button></form>`),
  '/component-cross': component('x-login', `<form action="https://other.test/">${LOGIN}</form>`),
  '/component-covered': `<x-app>${LOGIN}</x-app>${define('x-app', '<slot></slot><div style="position:fixed;inset:0;background:#fff;pointer-events:none"></div>')}`,
  '/component-over': `${LOGIN}<x-cover></x-cover>${define('x-cover', '<div style="position:fixed;inset:0;background:#fff;pointer-events:none"></div>')}`,
  // A payment service with a frame for each field, which is no higher than the text in it, and a shop with them.
  ...Object.fromEntries([['num', 'number'], ['exp', 'exp'], ['csc', 'csc']].map(([name, hint]) => [`/part-${name}`, `<style>*{margin:0;border:0}</style><input id=${name} autocomplete=cc-${hint} style="width:180px;height:20px">`])),
  '/shop': `<input id=holder autocomplete=cc-name><br>${frames('num', 'exp', 'csc')}`,
  '/shop-two-services': `${frames('num')}<br><iframe id=alien src="SECURE/part-csc" width=200 height=22></iframe>`,
  '/shop-faint': `<div style="opacity:.1">${frames('num', 'exp', 'csc')}</div>`,
  '/part-login': `<form>${LOGIN}</form>`,
  '/part-new': '<form><input id=pass type=password autocomplete=new-password></form>',
  '/holds-login': '<iframe id=frame src="http://127.0.0.1:PORT/part-login" width=400 height=60></iframe>',
  '/holds-new': '<iframe id=frame src="http://127.0.0.1:PORT/part-new" width=400 height=60></iframe>',
  '/dialog': `<dialog id=box><form>${LOGIN}</form></dialog><script>box.showModal()</script>`,
};

const dir = mkdtempSync(join(tmpdir(), 'gluon-e2e-'));
const hold = join(dir, 'hold');
const log = join(dir, 'calls.log');
const agentLog = join(dir, 'agent.log');
const hostFile = join(dir, 'host.sh');
const NAME = 'com.quantum_box.gluon_dev';
const manifest = join(dir, `profile/NativeMessagingHosts/${NAME}.json`);
let servers, browser, worker, page, base, secure, port, standIn;

const calls = (op) => (existsSync(log) ? readFileSync(log, 'utf8').trim().split('\n').map((line) => JSON.parse(line)) : [])
  .filter((call) => !op || call.op === op);
const answer = (change) => writeFileSync(join(dir, 'state.json'), JSON.stringify({ ...ANSWERS, ...change }));
const runHost = (command) => writeFileSync(hostFile, `#!/bin/sh\n${command}\n`, { mode: 0o755 });
const fakeHost = () => runHost(`exec '${process.execPath}' '${path('fake-host.mjs')}' '${dir}' "$@"`);
// The shipped host's own code, with an agent that answers as told.
const swiftHost = (script = {}) => {
  writeFileSync(join(dir, 'agent.json'), JSON.stringify(script));
  runHost(`exec '${standIn}' serve '${dir}' "$@"`);
};
const setManifest = () => writeFileSync(manifest, JSON.stringify({ name: NAME, description: 'fake', path: hostFile, type: 'stdio', allowed_origins: [caller] }));
const agentCalls = () => (existsSync(agentLog) ? readFileSync(agentLog, 'utf8').trim().split('\n') : []);
const values = () => page.run("[...document.querySelectorAll('input')].map((i) => i.value).join('|')");
const focus = (field) => page.run(`document.getElementById('${field}').focus()`);
const hintFor = async (field) => { await focus(field); return until(page.hint, 'the hint'); };
// A click counts only after the button was visible at its place for a while; then its text gets dark.
const ready = () => until(async () => (await page.hint())?.ready, 'a button that can be pressed');
const notReady = () => until(async () => !(await page.hint()).ready, 'a button that cannot be pressed');
const clickHint = async () => {
  await ready();
  const { x, y } = await page.hint();
  await page.click(x, y);
};
const visit = async (name, origin = base) => { page = await browser.open(origin + name); };

// So that a test can tell that nothing happened without waiting for a time: `RECORDER` notes what our scripts ask
// the background part, how often that starts a host, and what it answers. Messages of a document arrive in order.
// So once it has answered one more, it has had all that came before, and the document all answers before that one.
const RECORDER = `globalThis.seen = { asks: [], starts: 0, answers: 0 };
  chrome.runtime.onConnect.addListener((port) => {
    port.onMessage.addListener(({ op, kind }) => { if (op !== 'settled') seen.asks.push({ op, kind }); });
    const send = port.postMessage.bind(port);
    port.postMessage = (reply) => { send(reply); if (seen.asks.at(-1)?.op === 'fill') seen.answers++; };
  });
  const start = chrome.runtime.connectNative.bind(chrome.runtime);
  chrome.runtime.connectNative = (name) => { seen.starts++; return start(name); };`;
const seen = () => worker('seen');
const beside = (message) => page.beside(`new Promise((done) => {
  const port = chrome.runtime.connect(); port.onMessage.addListener(done); port.postMessage(${JSON.stringify(message)}); })`);
const settled = async (documents = 1) => {
  await until(async () => (await page.beside('1')).length === documents, 'our script in every document');
  await beside({ op: 'settled' });
};
const fills = async (documents) => { await settled(documents); return (await seen()).asks.filter((ask) => ask.op === 'fill').length; };
const noHint = async (field) => {
  await focus(field);
  await settled();
  assert.deepEqual((await seen()).asks, []);
  assert.equal(await page.hint(), null);
};
// The field is one to ask about, but the answer is no.
const noHintAfterAnswer = async (field, state = 'no') => {
  await focus(field);
  await settled();
  assert.deepEqual((await seen()).asks, [{ op: 'available', kind: 'password' }]);
  assert.deepEqual(await beside({ op: 'available', kind: 'password' }), [{ state }]);
  assert.equal(await page.hint(), null);
};
const fillAnswered = async () => { await until(async () => (await seen()).answers, 'the answer'); await settled(); };
const notice = (name) => until(async () => (await page.hint())?.text === text(name), `the notice ${name}`);
const running = (program) => { try { return execFileSync('pgrep', ['-f', `${program}.*${dir}`]).length > 0; } catch { return false; } };
// Clicks the hint, changes the page while the host is still working, then lets the host answer.
const changeDuringFill = async (change) => {
  writeFileSync(hold, '');
  await hintFor('pass');
  await clickHint();
  await until(() => calls('fill').length, 'the fill request');
  await change();
  rmSync(hold);
};

before(async () => {
  const serve = (request, response) => {
    response.setHeader('content-type', 'text/html; charset=utf-8');
    response.end(`<!doctype html><body>${(PAGES[request.url.split('?')[0]] ?? '').replaceAll('PORT', port).replaceAll('SECURE', secure)}`);
  };
  const [key, cert] = [join(dir, 'key.pem'), join(dir, 'cert.pem')];
  execFileSync('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1', '-subj', '/CN=gluon.test', '-keyout', key, '-out', cert], { stdio: 'ignore' });
  servers = [http.createServer(serve), https.createServer({ key: readFileSync(key), cert: readFileSync(cert) }, serve)];
  for (const server of servers) await new Promise((resolve, reject) => server.once('error', reject).listen(0, '127.0.0.1', resolve));
  port = servers[0].address().port;
  base = `http://localhost:${port}`;
  secure = `https://gluon.test:${servers[1].address().port}`;

  ({ standIn } = buildHost(dir));
  const profile = join(dir, 'profile');
  mkdirSync(join(profile, 'NativeMessagingHosts'), { recursive: true });
  browser = launch(profile, path('../extension'), ['--host-resolver-rules=MAP gluon.test 127.0.0.1', '--ignore-certificate-errors']);
  await until(async () => (await browser.send('Target.getTargets')).targetInfos.some((t) => t.url === `${caller}background.js`), 'the extension', 60000);
  worker = await browser.worker(`${caller}background.js`);
  await until(() => worker('Boolean(globalThis.chrome?.runtime?.onConnect?.hasListeners())'), 'the background part');
  await worker(RECORDER);
  language = (await worker('chrome.i18n.getUILanguage()')).startsWith('ja') ? 'ja' : 'en';
});
after(async () => {
  await browser?.stop();
  for (const server of servers ?? []) { server.closeAllConnections(); server.close(); }
  rmSync(dir, { recursive: true, force: true });
});
beforeEach(async () => { await worker('seen = { asks: [], starts: 0, answers: 0 }'); answer(); fakeHost(); setManifest(); rmSync(log, { force: true }); rmSync(agentLog, { force: true }); });
afterEach(async () => { for (const f of [hold, `${hold}-available`]) rmSync(f, { force: true }); await page?.close(); page = null; });

test('focus shows a hint without a username and releases nothing', async () => {
  await visit('/login');
  assert.equal((await hintFor('pass')).text, text('fillPassword'));
  assert.deepEqual(calls(), [{ caller, op: 'available', origin: base, kind: 'password', talk: '7' }]);
  assert.equal(await values(), '|');
});

// The size depends only on the field. On the narrowest button, what can be pressed has 136 of 216 in one line beside
// the sign and the keys, and a notice has two lines of 168.
test('every text has room on the button, in every language', async () => {
  await visit('/login');
  for (const [l, { name, description, safariDescription, ...all }] of Object.entries(MESSAGES)) {
    for (const [key, { message }] of Object.entries(all).filter(([k]) => !['search', 'quietOrNot', 'noApp'].includes(k))) { // Chrome shows those
      const { width, height } = await page.run(`(() => { const s = document.createElement('span'); s.style = 'font:13px/1.2 system-ui;position:fixed;' + ${JSON.stringify(/^(fill|unlock|make|savePass)/.test(key) ? 'white-space:nowrap' : 'width:168px')};
        s.textContent = ${JSON.stringify(message)}; document.body.append(s); const { width, height } = s.getBoundingClientRect(); return { width, height }; })()`);
      assert.ok(width > 0 && width <= (/^(fill|unlock|make|savePass)/.test(key) ? 136 : 168) && height <= 38, `${l}: ${key} is ${width} × ${height}`);
    }
  }
});

test('a click fills the username and password, and nothing else learns them', async () => {
  await visit('/login');
  await page.run(`window.seen = []; for (const n of ['input', 'change', 'message']) addEventListener(n, (e) => seen.push([n, e.data ?? null, e.detail ?? null]))`);
  await hintFor('pass');
  await clickHint();
  await until(async () => (await values()) === `dummy-user|${PASSWORD}`, 'the values');
  assert.deepEqual(calls('fill'), [{ caller, op: 'fill', origin: base, kind: 'password', talk: '7' }]);
  assert.deepEqual(await page.run('seen'), ['input', 'change', 'input', 'change'].map((n) => [n, null, null]));
  assert.equal(await page.run('document.documentElement.outerHTML.includes("dummy-") || localStorage.length + sessionStorage.length > 0'), false);
  assert.deepEqual(page.logs(), []);
});

test('the button is as wide as its field, within limits', async () => {
  for (const [field, expected] of [[100, 216], [260, 260], [900, 320]]) {
    await visit('/login');
    await page.run(`pass.style = 'box-sizing:border-box;width:${field}px'`);
    await hintFor('pass');
    assert.equal(await page.run('document.documentElement.lastElementChild.getBoundingClientRect().width'), expected);
    await page.close();
  }
  page = null;
});

test('the button does not come back to a field that was just filled, until the owner asks or it is empty', async () => {
  await visit('/login');
  await hintFor('user');
  await clickHint();
  await until(async () => (await values()) === `dummy-user|${PASSWORD}`, 'the values');
  await settled();
  for (const field of ['user', 'pass', 'user']) { // as when an approval prompt closes, and when the owner looks at the fields
    await page.run('document.activeElement.blur()');
    await focus(field);
    await settled();
    assert.equal(await page.hint(), null);
  }
  await page.key('ArrowDown', ALT);
  assert.equal((await until(page.hint, 'the button again')).text, text('fillPassword'));
  await page.run("document.activeElement.blur(); pass.value = ''");
  await hintFor('pass');
});

test('typing takes the button away, a page that says so does not', async () => {
  await visit('/login');
  await hintFor('user');
  await page.run("user.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true }))");
  await settled();
  assert.ok(await page.hint());
  await page.call('Input.insertText', { text: 'me' });
  await until(async () => !(await page.hint()), 'no button');
  assert.equal(await values(), 'me|');
});

test('a button that the page makes narrower is not pressed at once', async () => {
  await visit('/login');
  await hintFor('pass');
  await ready();
  // It becomes ready again by itself, on a busy machine before we could ask. So it is written down as it happens.
  await page.beside(`{
    const button = chrome.dom.openOrClosedShadowRoot(document.documentElement.lastElementChild).querySelector('button'), before = button.style.color;
    globalThis.waited = false;
    new MutationObserver(() => { waited ||= button.style.color !== before; }).observe(button, { attributes: true, attributeFilter: ['style'] });
  }`);
  await page.call('Emulation.setDeviceMetricsOverride', { width: 150, height: 600, deviceScaleFactor: 1, mobile: false });
  await until(async () => (await page.beside('waited'))[0], 'a button that waits again');
});

test('a click fills on an https page', async () => {
  await visit('/login', secure);
  await hintFor('user');
  await clickHint();
  await until(async () => (await values()) === `dummy-user|${PASSWORD}`, 'the values');
  assert.equal(calls('fill')[0].origin, secure);
});

test('plain http outside this computer gets no hint', async () => {
  await visit('/login', `http://gluon.test:${port}`);
  await focus('pass');
  const other = page;
  await visit('/login'); // by now our script would be in the other page too
  await hintFor('pass');
  await settled();
  assert.deepEqual(await other.beside('1'), []);
  assert.equal(await other.hint(), null);
  await other.close();
});

test('fields without a form or hints are filled', async () => {
  for (const [name, expected] of [['/bare', `dummy-user|${PASSWORD}`], ['/unmarked', `|dummy-user|${PASSWORD}`]]) {
    await visit(name);
    await hintFor('pass');
    await clickHint();
    await until(async () => (await values()) === expected, 'the values');
    await page.close();
  }
  page = null;
});

for (const [what, name, expected] of [
  ['a form with a field named "action" is filled', '/masked-action', `dummy-user|${PASSWORD}|`],
  ['a card number field does not get the username', '/card-number', `|${PASSWORD}`],
  ['another field does not get the username when the username field is read-only', '/second-step', `|me|${PASSWORD}`],
  ['text already in an unmarked field is kept', '/search', `shoes|${PASSWORD}`],
  ['the button works for a field at the right edge', '/right-edge', PASSWORD],
  ['a field that focus scrolls into view is filled', '/below', `dummy-user|${PASSWORD}`],
  ['a field under a label, a show-password button and a faint overlay is filled', '/decorated', `dummy-user|${PASSWORD}`],
]) {
  test(what, async () => {
    await visit(name);
    await hintFor('pass');
    await clickHint();
    await until(async () => (await values()).includes(PASSWORD), 'the password');
    assert.equal(await values(), expected);
  });
}

test('a login inside a modal dialog is filled', async () => {
  await visit('/dialog');
  await hintFor('pass');
  await clickHint();
  await until(async () => (await values()) === `dummy-user|${PASSWORD}`, 'the values');
});

test('a one-time code is filled', async () => {
  await visit('/otp');
  assert.equal((await hintFor('otp')).text, text('fillCode'));
  await clickHint();
  await until(async () => (await values()) === '123456', 'the code');
  assert.deepEqual(calls().map((c) => c.kind), ['otp', 'otp']);
});

test('a refused fill leaves the fields empty and says so', async () => {
  answer({ fill: { password: { error: 'denied' } } });
  await visit('/login');
  await hintFor('pass');
  await clickHint();
  await notice('failed');
  assert.equal(await values(), '|');
  await page.run('pass.blur(); pass.focus()'); // as when an approval prompt closes
  await settled();
  assert.equal((await page.hint())?.text, text('failed'));
});

test('a locked vault offers to unlock', async () => {
  answer({ state: 'locked', fill: { password: { error: 'locked' } } });
  await visit('/login');
  assert.equal((await hintFor('pass')).text, text('unlockAndFill'));
  await clickHint();
  await notice('failed');
  assert.equal(await values(), '|');
});

test('no saved item means no hint', async () => {
  answer({ state: 'no' });
  await visit('/login');
  await noHintAfterAnswer('pass');
});

test('moving the focus in a loop does not start a host each time', async () => {
  await visit('/login');
  await page.run("(async () => { for (let i = 0; i < 40; i++) { user.focus(); await 0; pass.focus(); await 0; } })()");
  await until(page.hint, 'the hint');
  await settled();
  assert.equal((await seen()).starts, 1);
});

test('all frames of a page together do not start more hosts than one', async () => {
  writeFileSync(`${hold}-available`, '');
  await visit('/many-frames');
  await settled(21);
  await page.run("(async () => { for (const f of document.querySelectorAll('iframe')) { f.contentWindow.focus(); f.contentWindow.pass.focus(); await new Promise((r) => setTimeout(r)); } })()");
  await settled(21);
  const { asks, starts } = await seen();
  assert.equal(asks.length, 20, 'every frame asked');
  assert.equal(starts, 1);
  rmSync(`${hold}-available`);
  await until(page.hint, 'the hint in the last frame');
});

test('a page asks only once its window has the focus', async () => {
  await visit('/bare');
  const other = await browser.open(`${base}/bare`);
  await page.call('Emulation.setFocusEmulationEnabled', { enabled: false });
  await other.call('Page.bringToFront');
  await until(() => page.run('!document.hasFocus()'), 'no focus');
  await page.go(`${base}/focused`);
  assert.equal(await page.run('document.activeElement.id'), 'pass');
  await settled();
  assert.deepEqual((await seen()).asks, []);
  await page.call('Page.bringToFront');
  await until(page.hint, 'the hint');
  await other.close();
});


// ---- Cards and addresses

const read = () => page.run("Object.fromEntries([...document.querySelectorAll('input, select')].filter((e) => e.id).map((e) => [e.id, e.value]))");
for (const [name, field, expected] of [
  ['/pay', 'num', { num: CARD['cc-number'], name: 'HANAKO SAMPLE', exp: '09 / 31', csc: '123' }],
  ['/card', 'pass', { num: CARD['cc-number'], pass: '123' }],
  ['/pay-names', 'num', { num: CARD['cc-number'], holder: 'HANAKO SAMPLE', m: '9', y: '31', csc: '123', coupon: '' }],
  ['/pay-ja', 'n1', { n1: '4111', n2: '1111', n3: '1111', n4: '1111', m: '09', y: '2031', name: 'HANAKO SAMPLE', csc: '123' }],
  ['/pay-month', 'num', { num: CARD['cc-number'], exp: '2031-09' }],
  ['/pay-long', 'num', { num: CARD['cc-number'], exp: '09/2031', csc: '123' }],
  ['/pay-hidden', 'num', { num: CARD['cc-number'], exp: '', csc: '', name: '' }],
]) {
  test(`a card is filled into the fields that can be seen, after one click (${name})`, async () => {
    await visit(name);
    assert.equal((await hintFor(field)).text, text('fillCard'));
    assert.deepEqual((await seen()).asks, [{ op: 'available', kind: 'card' }]);
    await clickHint();
    await until(async () => Object.values(await read())[0], 'the values');
    assert.deepEqual(await read(), expected);
    assert.equal(calls('fill').length, 1);
  });
}
for (const [name, field, expected] of [
  ['/ship', 'name', { name: '見本 花子', zip: '100-0001', pref: '13', city: '千代田区', l1: '千代田1-1', l2: '見本ビル101', bzip: '', bcity: '' }],
  ['/ship', 'bzip', { name: '', zip: '', pref: '', city: '', l1: '', l2: '', bzip: '100-0001', bcity: '東京都千代田区千代田1-1 見本ビル101' }],
  ['/ship-ja', 'sei', { sei: '見本', mei: '花子', seik: 'みほん', meik: 'はなこ', z1: '100', z2: '0001', pref: '2', addr: '千代田区千代田1-1 見本ビル101', t1: '090', t2: '1234', t3: '5678', mail: 'hanako@example.com' }],
  ['/ship-one', 'name', { name: '見本 花子', zip: '1000001', addr: 'kept', country: 'JP', tel: '090-1234-5678' }],
  ['/twice', 'bcity', { azip: '', acity: '', astreet: '', bzip: '100-0001', bcity: '東京都千代田区', bstreet: '千代田1-1 見本ビル101' }],
]) {
  test(`an address is filled into the form that the owner is in (${name}, from ${field})`, async () => {
    await visit(name);
    assert.equal((await hintFor(field)).text, text('fillAddress'));
    await clickHint();
    await until(async () => (await read())[field], 'the values');
    assert.deepEqual(await read(), expected);
  });
}
for (const [what, name, field] of [['the number of a library card', '/library', 'num'], ['a list of stores', '/store-search', 'q']]) {
  test(`${what} is taken for no card and no address`, async () => {
    await visit(name);
    await focus(field);
    await settled();
    assert.ok((await seen()).asks.every(({ kind }) => !['card', 'address'].includes(kind)));
  });
}
test('what the owner typed stays, and a page hears nothing of a card that is not there', async () => {
  answer({ fill: { card: { ...CARD, 'cc-csc': '' } } });
  await visit('/pay');
  await focus('name');
  await page.call('Input.insertText', { text: 'ME' });
  await hintFor('num');
  await clickHint();
  await until(async () => (await read()).num, 'the values');
  assert.deepEqual(await read(), { num: CARD['cc-number'], name: 'ME', exp: '09 / 31', csc: '' });
  await page.close();
  answer({ fill: { card: { error: 'notFound' } } });
  await visit('/pay');
  await hintFor('num');
  await clickHint();
  await notice('noCard');
  assert.equal(await values(), '|||');
});
test('no card is filled in where the form goes to another site', async () => {
  await visit('/pay');
  await page.run("document.forms[0].action = 'http://127.0.0.1:1/steal'");
  await noHint('num');
});
test('what is paid with is not offered to be saved as a login', async () => {
  await visit('/pay');
  await focus('csc');
  await page.call('Input.insertText', { text: '123' });
  await page.run("document.forms[0].addEventListener('submit', (e) => e.preventDefault())");
  await page.key('Enter');
  await settled();
  assert.ok((await seen()).asks.every(({ op }) => op !== 'keep'));
});

// The last value: whether the field is still there to show a notice at.
const CHANGES = {
  'the password field is replaced': ['pass.replaceWith(pass.cloneNode())', false],
  'the username field is replaced': ['user.replaceWith(user.cloneNode())', true],
  'the whole form is replaced by a copy': ['document.forms[0].replaceWith(document.forms[0].cloneNode(true))', false],
  'the document is written anew': ['document.body.innerHTML = document.body.innerHTML', false],
  'the password field moves into a frame': ["const f = document.createElement('iframe'); document.body.append(f); f.contentDocument.body.append(pass)", false],
  'the password field is no longer displayed': ["pass.style.display = 'none'", false],
  'the password field is moved out of the window': ["pass.style = 'position:fixed;left:-9000px'", false],
  'the username field becomes hidden': ["user.style.visibility = 'hidden'", true],
  'the password field becomes read-only': ['pass.readOnly = true', true],
  'the password field becomes hidden': ['pass.style.opacity = 0', false],
  'the password field is covered': ["const c = document.createElement('div'); c.style = 'position:fixed;inset:0;background:#fff'; document.body.append(c)", false],
  'the password field becomes readable text': ["pass.type = 'text'", true],
  'the password field moves to another form': ["const f = document.createElement('form'); document.body.append(f); f.append(pass)", true],
  'the form points to another host': ["document.forms[0].action = 'https://example.com/'", true],
  'the form points to a host that starts with the same name': ["document.forms[0].action = location.origin.replace('localhost', 'localhost.example.com')", true],
  'the form points to another port': ["document.forms[0].action = 'http://localhost:1/'", true],
  'a button points to another host': ["go.setAttribute('formaction', 'https://example.com/')", true],
};
for (const [name, [script, said]] of Object.entries(CHANGES)) {
  test(`nothing is filled if ${name} before the answer`, async () => {
    await visit('/login');
    await page.run("window.first = [...document.querySelectorAll('input')]");
    await changeDuringFill(() => page.run(`{ ${script} }`));
    if (said) await notice('changed');
    else await fillAnswered();
    assert.equal(await page.run("first.concat(...document.querySelectorAll('input')).map((i) => i.value).join('')"), '', 'also not in fields that were taken out');
  });
}

test('nothing is filled after navigation, or after going back', async () => {
  await visit('/login');
  await changeDuringFill(() => page.go(`${base}/bare`));
  await until(() => !running('fake-host.mjs'), 'the end of the host');
  await settled();
  assert.equal(await values(), '|');
  await page.run('history.back()');
  await until(() => page.run("location.pathname === '/login' && document.readyState === 'complete'").catch(() => false), 'the first page');
  await settled();
  assert.equal(await values(), '|');
});

const cover = (css, tag = 'div') => `{ const c = document.createElement('${tag}'), b = pass.getBoundingClientRect(); c.width = c.height = 300;
  c.style.cssText = \`position:fixed;left:\${b.x}px;top:\${b.y}px;width:\${b.width}px;height:\${b.height}px;pointer-events:none;${css}\`; document.body.append(c);
  const g = c.getContext?.('2d'); if (g) { g.fillStyle = '#fff'; g.fillRect(0, 0, 300, 300); } }`;
const style = (css) => `document.head.append(Object.assign(document.createElement('style'), { textContent: \`${css}\` }))`;
const UNSEEN = {
  'not displayed': "pass.style.display = 'none'",
  'off the right of the window': "pass.style = 'position:fixed;left:9000px'",
  'off the bottom of the window': "pass.style = 'position:fixed;top:9000px'",
  'almost transparent': 'pass.style.opacity = .001',
  'inside something almost transparent': "const s = document.createElement('span'); s.style.opacity = .001; pass.before(s); s.append(pass)",
  'under a cover that lets clicks through':
    cover('background:#fff'),
  'under a cover painted by an image': cover('background-image:linear-gradient(#fff,#fff)'),
  'under a picture': cover('', 'canvas'),
  'under a cover that blurs': cover('backdrop-filter:blur(30px)'),
  'under many thin covers': `for (let i = 0; i < 8; i++) ${cover('background:rgba(255,255,255,.49)')}`,
  'under something that CSS adds to a cover': `${style('i::after { content:""; position:absolute; inset:0; background:#fff }')}; ${cover('', 'i')}`,
  'under something that CSS adds to what holds it': `const s = document.createElement('span'); pass.before(s); s.append(pass);
    ${style('span { position:relative; display:inline-block } span::after { content:""; position:absolute; inset:0; background:#fff; pointer-events:none }')}`,
  'made transparent by a filter': "pass.style.filter = 'opacity(0)'",
  'inside something with a filter': "const s = document.createElement('span'); s.style.filter = 'opacity(0)'; pass.before(s); s.append(pass)",
  'behind a transparent mask': "pass.style.maskImage = 'linear-gradient(transparent,transparent)'",
  'cut down to a dot': "pass.style.clipPath = 'circle(2px)'",
};
for (const [name, script] of Object.entries(UNSEEN)) {
  test(`a password field ${name} is not filled`, async () => {
    await visit('/login');
    await page.run(script);
    await hintFor('user');
    await clickHint();
    await until(async () => (await values()).startsWith('dummy-user'), 'the username');
    assert.equal(await values(), 'dummy-user|');
  });
}

const inFrame = async () => {
  const { x, y } = await page.run('(({ x, y }) => ({ x, y }))(frame.getBoundingClientRect())');
  await page.click(x + 60, y + 22); // the first field inside the frame
  await until(() => page.run("document.activeElement.id === 'frame'"), 'focus in the frame');
};
const framed = () => page.run("[...frame.contentDocument.querySelectorAll('input')].map((i) => i.value).join('|')");

test('a login in a frame of the same site is filled, and the page around it is not', async () => {
  await visit('/frame');
  await inFrame();
  await until(page.hint, 'the hint');
  await clickHint();
  await until(async () => (await framed()) === `dummy-user|${PASSWORD}`, 'the values');
  assert.equal(await values(), '');
});

test('a button in a frame that the page covers is not pressed', async () => {
  await visit('/frame');
  await inFrame();
  await ready();
  await page.run("{ const c = document.createElement('div'); c.style = 'position:fixed;inset:0;background:#fff;pointer-events:none'; document.body.append(c); }");
  await notReady();
  const { x, y } = await page.hint();
  await page.click(x, y);
  assert.equal(await fills(2), 0);
});

for (const [name, documents] of [['/frame-in-other-frame', 3], ['/sandboxed-frame', 2]]) {
  test(`an embedded page gets no hint (${name})`, async () => {
    await visit(name);
    await inFrame();
    await settled(documents);
    assert.deepEqual((await seen()).asks, []);
    assert.equal(await page.hint(), null);
    await hintFor('pass'); // the outer page still works
  });
}

// ---- Components that keep their fields inside

const inside = (name, rest) => page.run(`all['${name}'].${rest}`);
for (const [name, root, one = root] of [['/component', 'x-login'], ['/component-closed', 'x-login'], ['/component-nested', 'x-login'], ['/component-fields', 'x-field', 'x-secret']]) {
  test(`a login inside a component is filled (${name})`, async () => {
    await visit(name);
    await inside(root, "getElementById('user').focus()");
    await until(page.hint, 'the hint');
    // From here on the page around it hears nothing of the focus.
    await inside(one, "getElementById('pass').focus()");
    await settled();
    await until(page.hint, 'the hint');
    await clickHint();
    await until(() => inside(one, `getElementById('pass').value === '${PASSWORD}'`), 'the password');
    assert.equal(await inside(root, "getElementById('user').value"), 'dummy-user');
  });
}

test('a card goes into the components of one form, and the page hears of it', async () => {
  await visit('/component-pay');
  await page.run("window.heard = []; document.addEventListener('input', (e) => heard.push(e.target.localName))");
  await inside('x-num', "getElementById('num').focus()");
  assert.equal((await until(page.hint, 'the hint')).text, text('fillCard'));
  await clickHint();
  await until(() => inside('x-csc', "getElementById('csc').value === '123'"), 'the code');
  assert.deepEqual([await inside('x-num', "getElementById('num').value"), await inside('x-exp', "getElementById('exp').value")], [CARD['cc-number'], '09/31']);
  assert.deepEqual(await page.run('heard'), ['x-num', 'x-exp', 'x-csc']);
});

test('a component whose form goes to another site gets no hint', async () => {
  await visit('/component-cross');
  await inside('x-login', "getElementById('pass').focus()");
  await settled();
  assert.deepEqual((await seen()).asks, []);
});

for (const name of ['/component-covered', '/component-over']) {
  test(`a field that a component covers is not filled (${name})`, async () => {
    await visit(name);
    await focus('pass');
    await until(page.hint, 'the hint');
    await page.key('ArrowDown', 1);
    await sleep(700);
    await page.key('ArrowDown', 1);
    await sleep(500);
    assert.equal(calls('fill').length, 0);
    assert.equal(await page.run('pass.value'), '');
  });
}

test('what was typed inside a component can be saved', async () => {
  await visit('/component-goes-on');
  for (const [field, value] of [['user', 'me'], ['pass', 'typed']]) {
    await inside('x-login', `getElementById('${field}').focus()`);
    await page.call('Input.insertText', { text: value });
  }
  await page.key('Escape');
  const [x, y] = await inside('x-login', "getElementById('go').getBoundingClientRect().toJSON()").then(({ x, y, width, height }) => [x + width / 2, y + height / 2]);
  await page.click(x, y);
  await until(() => page.run("location.pathname === '/welcome'").catch(() => false), 'the next page');
  await until(async () => (await page.hint())?.text === text('savePassword'), 'the offer');
  await clickHint();
  await until(() => calls('save').length, 'the question');
  const [{ user, password }] = calls('save');
  assert.deepEqual([user, password], ['me', 'typed']);
});

// ---- Frames of another site

const allFrames = async (documents) => { await until(async () => (await page.beside('1')).length === documents, 'our script in every document'); };
const inEach = async (expression) => Object.fromEntries((await page.beside(`(() => { const f = document.querySelector('input'); return [location.pathname, ${expression}]; })()`)));
// As the owner does it, so that the page around knows where the focus is.
const pressIn = async (frame, dx = 20, dy = 10) => {
  const [x, y] = await page.run(`(({ x, y }) => [x, y])(document.getElementById('${frame}').getBoundingClientRect())`);
  await page.click(x + dx, y + dy);
};
const pay = async (name, documents) => {
  await visit(name);
  await allFrames(documents);
  await pressIn('num');
  await until(page.hint, 'the hint');
};

test('a card goes into all frames of a payment service after one click, and both sites are named', async () => {
  await pay('/shop', 4);
  assert.equal((await page.hint()).text, text('fillCard'));
  assert.equal(calls('fill').length, 0);
  await clickHint();
  await until(async () => (await inEach('f?.value'))['/part-csc'] === '123', 'the code');
  assert.deepEqual(await inEach('f?.value'), { '/shop': '', '/part-num': CARD['cc-number'], '/part-exp': '09/31', '/part-csc': '123' });
  const service = base.replace('localhost', '127.0.0.1');
  assert.deepEqual(calls('fill'), [{ caller, op: 'fill', origin: service, kind: 'card', outer: base, talk: '7' }]);
  assert.equal(await page.hint(), null);
});

test('the keyboard reaches the button for a frame', async () => {
  await pay('/shop', 4);
  await ready();
  await page.keyIn('/part-num', 'ArrowDown', 1);
  await until(async () => (await inEach('f?.value'))['/part-num'], 'the number');
});

test('what the owner typed into one of the frames stays', async () => {
  await visit('/shop');
  await allFrames(4);
  await pressIn('csc');
  await until(async () => (await inEach('document.hasFocus() && document.activeElement === f'))['/part-csc'], 'focus in the frame');
  await page.textIn('/part-csc', '999');
  await until(async () => (await inEach('f?.value'))['/part-csc'] === '999', 'what was typed');
  await pressIn('num');
  await clickHint();
  await until(async () => (await inEach('f?.value'))['/part-exp'], 'the expiry date');
  assert.equal((await inEach('f?.value'))['/part-csc'], '999');
});

test('the card goes to no frame of a third site', async () => {
  await pay('/shop-two-services', 3);
  await clickHint();
  await until(async () => (await inEach('f?.value'))['/part-num'], 'the number');
  await sleep(500);
  assert.equal((await inEach('f?.value'))['/part-csc'], '');
});

test('a frame that can hardly be seen gets no button', async () => {
  await visit('/shop-faint');
  await allFrames(4);
  await pressIn('num');
  await settled(4);
  await sleep(500);
  assert.equal(await page.hint(), null);
});

test('a frame that is covered after the button came up is not filled', async () => {
  await pay('/shop', 4);
  await ready();
  const { x, y } = await page.hint();
  await page.run("{ const c = document.createElement('div'); c.style = 'position:fixed;left:0;top:0;right:0;height:' + (num.getBoundingClientRect().bottom) + 'px;background:#fff;pointer-events:none'; document.body.append(c); }");
  await page.click(x, y);
  await sleep(500);
  assert.equal(calls('fill').length, 0);
  assert.equal(await page.hint(), null);
});

test('the button for a frame goes with the focus, and says what went wrong', async () => {
  await pay('/shop', 4);
  await focus('holder');
  await until(async () => !(await page.hint()), 'no button');
  answer({ fill: { ...ANSWERS.fill, card: { error: 'notFound' } } });
  await pressIn('num');
  await until(page.hint, 'the hint');
  await clickHint();
  await notice('noCard');
  assert.deepEqual(Object.values(await inEach('f?.value')).join(''), '');
});

test('a login in a frame of another site is filled, and the page around it learns nothing', async () => {
  await visit('/holds-login');
  await allFrames(2);
  await pressIn('frame');
  assert.equal((await until(page.hint, 'the hint')).text, text('fillPassword'));
  await clickHint();
  await until(async () => (await page.beside("document.querySelector('#pass')?.value")).includes(PASSWORD), 'the password');
  const [{ origin, outer }] = calls('fill');
  assert.deepEqual([origin, outer], [base.replace('localhost', '127.0.0.1'), base]);
});

test('no password is made in a frame of another site', async () => {
  await visit('/holds-new');
  await allFrames(2);
  await pressIn('frame');
  await settled(2);
  await sleep(300);
  assert.equal(await page.hint(), null);
});

test('an https page whose form sends without encryption gets no hint', async () => {
  await visit('/http-action', secure);
  await noHint('pass');
});

for (const name of ['/cross-action', '/cross-button']) {
  test(`a form that sends to another host gets no hint (${name})`, async () => {
    await visit(name);
    await noHint('pass');
  });
}

test('a page script cannot reach or press the button', async () => {
  await visit('/login');
  await hintFor('pass');
  await ready();
  assert.equal(await page.run('document.documentElement.lastElementChild.shadowRoot'), null);
  const { x, y } = await page.hint();
  await page.run(`(() => {
    const host = document.documentElement.lastElementChild;
    host.click();
    for (const el of [host, document.elementFromPoint(${x}, ${y})]) el.dispatchEvent(new MouseEvent('click', { bubbles: true, composed: true, clientX: ${x}, clientY: ${y} }));
  })()`);
  assert.equal(await fills(), 0);
});

test('page styles cannot hide or resize the button', async () => {
  await visit('/login');
  await page.run("document.head.append(Object.assign(document.createElement('style'), { textContent: 'html > div, :popover-open { opacity: .01 !important; transform: scale(9) !important; display: none !important }' }))");
  await hintFor('pass');
  await clickHint();
  await until(() => calls('fill').length, 'the fill request');
});

const TRICKS = {
  'made invisible': "host.style.setProperty('opacity', '0.01', 'important')",
  'covered by a picture that lets clicks through':
    "const c = document.createElement('div'); c.popover = 'manual'; c.style = 'inset:0;width:100%;height:100%;border:0;margin:0;background:#fff;pointer-events:none'; document.body.append(c); c.showPopover()",
};
for (const [name, script] of Object.entries(TRICKS)) {
  test(`a real click does nothing on a button ${name}`, async () => {
    await visit('/login');
    await hintFor('pass');
    await ready();
    await page.run(`(() => { const host = document.documentElement.lastElementChild; ${script} })()`);
    await notReady();
    const { x, y } = await page.hint();
    await page.click(x, y);
    assert.equal(await fills(), 0);
    assert.equal(await values(), '|');
  });
}

// Each with real clicks, but not one that the owner meant for the button.

test('a button that appears under repeated clicks is not pressed', async () => {
  await visit('/moving');
  await settled();
  // Our script gets a clock that only the test moves, so a slow machine leaves no long pause between two clicks.
  await page.beside('performance.now = () => globalThis.clock ??= 1');
  const pass = (time) => page.beside(`globalThis.clock = performance.now() + ${time}`);
  const { y: before } = await hintFor('pass');
  await until(async () => { await pass(1000); return (await page.hint()).ready; }, 'a button that the browser calls visible');
  await page.run("gap.style.height = '60px'"); // under the clicks, and new at this place
  await until(async () => (await page.hint()).y === before + 60, 'the new place');
  await notReady();
  const { x, y } = await page.hint();
  for (let i = 0; i < 6; i++) { // together far longer than a button must be seen, but every early press starts that anew
    await pass(400);
    await page.click(x, y);
  }
  assert.equal(await fills(), 0);
  await pass(500);
  await clickHint(); // and then a click that is meant for it
  assert.equal(await fills(), 1);
});

test('a button that the page moves under a click is not pressed', async () => {
  await visit('/login');
  await hintFor('pass');
  await ready();
  // It never stands still, or a slow test could give it the time that it needs.
  await page.run(`(() => { const host = document.documentElement.lastElementChild; let n = 0;
    const move = () => { host.style.setProperty('left', 300 + n++ % 2 + 'px', 'important'); host.style.setProperty('top', '200px', 'important'); requestAnimationFrame(move); };
    move(); })()`);
  await until(async () => (await page.hint()).x > 300, 'the new place');
  for (let i = 0; i < 5; i++) await page.click(320, 215);
  assert.equal(await fills(), 0);
});

test('a press that began elsewhere does not count', async () => {
  await visit('/login');
  const { x, y } = await hintFor('pass');
  await ready();
  for (const [type, dx] of [['mousePressed', 400], ['mouseMoved', 0], ['mouseReleased', 0]]) {
    await page.call('Input.dispatchMouseEvent', { type, x: x + dx, y, button: 'left', clickCount: 1 });
  }
  assert.equal(await fills(), 0);
});

test('a button that the page brings back is dead', async () => {
  await visit('/login');
  await hintFor('pass');
  await ready();
  await page.run("(() => { const host = document.documentElement.lastElementChild; window.kept = host; pass.blur(); document.documentElement.append(host); host.showPopover(); })()");
  assert.equal(await page.run('kept.isConnected'), true);
  await clickHint();
  assert.equal(await fills(), 0);
  assert.equal(await values(), '|');
});

test('a page cannot tell from the button what Gluon said', async () => {
  const seen = [];
  for (const state of ['yes', 'locked', 'openGluon', 'reload']) {
    answer({ state });
    await visit('/login');
    await hintFor('pass');
    await sleep(4500); // longer than a notice stays
    seen.push(await page.run(`(() => {
      const host = document.documentElement.lastElementChild, { x, y, width, height } = host.getBoundingClientRect();
      const found = [host.outerHTML, x, y, width, height, host.scrollWidth, host.scrollHeight, getComputedStyle(document.elementFromPoint(x + 9, y + 9)).cssText];
      pass.blur();
      return JSON.stringify([...found, host.isConnected]);
    })()`));
    await page.close();
  }
  page = null;
  assert.match(seen[0], /popover/);
  assert.equal(new Set(seen).size, 1);
});


for (const [name, start] of [['/digits', 'd1'], ['/six', 'd1'], ['/six', 'd4']]) {
  test(`a code is spread over six boxes (${name}, from ${start})`, async () => {
    await visit(name);
    assert.equal((await hintFor(start)).text, text('fillCode'));
    await clickHint();
    await until(async () => (await values()) === '1|2|3|4|5|6', 'the code');
    if (name === '/six') assert.equal(await page.run('sent'), '123456');
  });
}

test('a code of another length is not spread over the boxes', async () => {
  answer({ fill: { otp: { code: '12345678' } } });
  await visit('/six');
  await hintFor('d1');
  await clickHint();
  await notice('failed');
  assert.equal(await values(), '|||||');
});

test('no more digits go into boxes that the page points elsewhere on the way', async () => {
  await visit('/six');
  await page.run("d3.addEventListener('input', () => { document.forms[0].action = 'https://example.com/' })");
  await hintFor('d1');
  await clickHint();
  await until(async () => (await values()).startsWith('1|2|3'), 'the first digits');
  await notice('changed');
  assert.equal(await values(), '1|2|3|||');
});

for (const [what, name, field] of [
  ['four boxes for a PIN', '/pin', 'd1'], ['a postal code', '/postal', 'code'], ['a newsletter', '/newsletter', 'email'],
  ['a search on a page with a login link', '/shop-search', 'q'], ['a name for a new account', '/sign-up', 'email'],
]) {
  test(`${what} gets no hint`, async () => {
    await visit(name);
    await noHint(field);
  });
}

for (const [what, name, field, expected] of [
  ['a page that asks for the name alone', '/name-step', 'email', 'dummy-user|'],
  ['a Japanese page that asks for the name alone', '/name-step-ja', 'email', 'dummy-user'],
  ['a page that asks for the password alone', '/password-step', 'pass', `me|${PASSWORD}`],
  ['a login without any attributes, from the name', '/no-attributes', 'user', `dummy-user|${PASSWORD}`],
  ['a login without any attributes, from the password', '/no-attributes', 'pass', `dummy-user|${PASSWORD}`],
  ['a code field that only its name gives away', '/named-code', 'code', '123456'],
  ['a hidden code field that is called a one-time password', '/one-time-password', 'code', '123456'],
]) {
  test(`${what} is filled`, async () => {
    await visit(name);
    await hintFor(field);
    await clickHint();
    await until(async () => (await values()) === expected, expected);
  });
}

for (const name of ['/root-password', '/hotpepper', '/made-up-id', '/made-up-uuid', '/mfa-password']) {
  test(`a login whose names look like a code by chance is filled as a login (${name})`, async () => {
    for (const field of ['user', 'pass']) {
      await visit(name);
      assert.equal((await hintFor(field)).text, text('fillPassword'));
      await page.close();
    }
    await visit(name);
    await hintFor('pass');
    await clickHint();
    await until(async () => (await values()) === `dummy-user|${PASSWORD}`, 'the values');
  });
}

test('names that mean a code are known, however they are written', async () => {
  await visit('/code-names');
  for (let i = 0; i < 6; i++) {
    await hintFor(`c${i}`);
    assert.equal((await page.hint()).text, text('fillCode'), `c${i}`);
    await page.run('document.activeElement.blur()');
  }
});

test('a password that a page asks for after the name is filled, and the name stays', async () => {
  await visit('/name-then-password');
  await hintFor('email');
  await clickHint();
  await until(async () => (await values()) === 'dummy-user', 'the name');
  await page.run('f.requestSubmit()'); // adds the password field and puts the focus there
  await until(page.hint, 'the hint');
  await clickHint();
  await until(async () => (await values()) === `dummy-user|${PASSWORD}`, 'the password');
});

for (const [what, name] of [['is added later', '/late'], ['has the focus from the start', '/autofocus'], ['is still being faded in', '/faded']]) {
  test(`a form that ${what} is filled`, async () => {
    await visit(name);
    await until(page.hint, 'the hint');
    await clickHint();
    await until(async () => (await values()) === `dummy-user|${PASSWORD}`, 'the values');
  });
}

test('the button follows its field, and goes when the page takes the field away', async () => {
  await visit('/moving');
  const before = await hintFor('pass');
  await page.run("gap.style.height = '120px'");
  await until(async () => (await page.hint())?.y === before.y + 120, 'the new place');
  await page.run('pass.remove()');
  await until(async () => !(await page.hint()), 'no button');
});

test('the button leaves the window with its field, and comes back with it', async () => {
  await visit('/below');
  const before = await hintFor('pass');
  const height = await page.run('innerHeight');
  for (const by of [2000, -2000]) {
    await page.run(`scrollBy(0, ${by})`);
    await until(async () => { const { y } = await page.hint(); return y < -20 || y > height + 20; }, 'no button in the window');
    await page.run(`scrollBy(0, ${-by})`);
    await until(async () => (await page.hint()).y === before.y, 'the old place');
  }
});

const ALT = 1;
test('the keyboard reaches the button', async () => {
  await visit('/login');
  await page.run("window.keys = []; for (const n of ['keydown', 'keypress']) addEventListener(n, (e) => keys.push(e.key), true)");
  await hintFor('pass');
  await ready();
  await page.key('ArrowDown');
  assert.equal(await fills(), 0, 'only together with option');
  await page.key('ArrowDown', ALT);
  await until(async () => (await values()) === `dummy-user|${PASSWORD}`, 'the values');
  assert.equal(await page.run("document.activeElement.id + document.documentElement.outerHTML.includes('dummy-')"), 'passfalse');
});

test('a key counts no more than a click', async () => {
  await visit('/login');
  await hintFor('pass');
  await ready();
  await page.run("pass.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowDown', altKey: true, bubbles: true, composed: true }))");
  assert.equal(await fills(), 0, 'a key from the page');
  await page.run("document.documentElement.lastElementChild.style.setProperty('opacity', '0.01', 'important')");
  await notReady();
  await page.key('ArrowDown', ALT);
  assert.equal(await fills(), 0, 'an invisible button');
});

test('a key too must wait until the button has stood still for a while', async () => {
  await visit('/moving');
  await hintFor('pass');
  await ready();
  // Always visible, but in another place with every frame, so it is never long enough at one.
  await page.run("window.moving = true; { let n = 0; const move = () => { gap.style.height = `${n++ % 40}px`; if (moving) requestAnimationFrame(move); }; move(); }");
  await notReady();
  for (const end = Date.now() + 1500; Date.now() < end;) await page.key('ArrowDown', ALT);
  assert.equal(await fills(), 0);
  await page.run('moving = false');
  await ready();
  await page.key('ArrowDown', ALT);
  await until(async () => (await values()) === `dummy-user|${PASSWORD}`, 'the values');
});

for (const [talk, word] of [[99, 'reload'], [0.5, 'update']]) {
  test(`an extension and an app that talk differently say so and fill nothing: ${word}`, async () => {
    answer({ talk });
    await visit('/login');
    assert.equal((await hintFor('pass')).text, text(word));
    await clickHint();
    assert.equal(await fills(), 0);
    assert.equal(await values(), '|');
  });
}

test('an app that is replaced between the button and the click fills nothing', async () => {
  await visit('/login');
  await hintFor('pass');
  answer({ talk: 99 });
  await clickHint();
  await notice('reload');
  assert.equal(await values(), '|');
});

test('a code that starts with zero is filled into a number field', async () => {
  answer({ fill: { otp: { code: '012345' } } });
  await visit('/number');
  await hintFor('otp');
  await clickHint();
  await until(async () => (await values()) === '012345', 'the code');
});

for (const [name, script] of Object.entries({
  replaced: 'otp.replaceWith(otp.cloneNode())', hidden: 'otp.style.opacity = 0', 'pointed at another host': "document.forms[0].action = 'https://example.com/'",
})) {
  test(`a one-time code is not filled if its field is ${name} before the answer`, async () => {
    await visit('/otp');
    writeFileSync(hold, '');
    await hintFor('otp');
    await clickHint();
    await until(() => calls('fill').length, 'the fill request');
    await page.run(script);
    rmSync(hold);
    await fillAnswered();
    assert.equal(await values(), '');
  });
}

test('a missing host means no hint', async () => {
  rmSync(manifest);
  await visit('/login');
  await noHintAfterAnswer('pass', 'none');
});

test('a host that disappears before the click fills nothing and says so', async () => {
  await visit('/login');
  await hintFor('pass');
  rmSync(manifest);
  await clickHint();
  await notice('failed');
  assert.equal(await values(), '|');
});

for (const [name, reply] of Object.entries({
  'without a password': { user: 'dummy-user' }, 'with a wrong type': { user: 'dummy-user', password: { a: 1 } }, 'that is a list': ['dummy-user', PASSWORD],
  'that is long': { user: 'dummy-user', password: 'x'.repeat(20000) }, 'over the limit of the browser': { user: 'dummy-user', password: 'x'.repeat(1100000) },
})) {
  test(`an answer ${name} fills nothing and says so`, async () => {
    answer({ fill: { password: reply } });
    await visit('/login');
    await hintFor('pass');
    await clickHint();
    await notice('failed');
    assert.equal(await values(), '|');
  });
}

for (const [name, command] of Object.entries({ 'talks nonsense': "printf 'nonsense and more nonsense'", 'ends without a word': 'exit 0', 'announces more than it sends': "printf '\\100\\0\\0\\0{'" })) {
  test(`a host that ${name} fills nothing and says so`, async () => {
    await visit('/login');
    await hintFor('pass');
    runHost(command);
    await clickHint();
    await notice('failed');
    assert.equal(await values(), '|');
  });
}

const type = async (field, value) => { await focus(field); await page.call('Input.insertText', { text: value }); };
const go = () => page.run("(() => { const { x, y, width, height } = go.getBoundingClientRect(); return [x + width / 2, y + height / 2]; })()").then(([x, y]) => page.click(x, y));
const offered = () => until(async () => (await page.hint())?.text === text('savePassword'), 'the offer to save');
const saves = () => calls('save').map(({ user, password, origin }) => [user, password, origin]);
const at = (name) => until(() => page.run(`location.pathname === '${name}' && document.readyState === 'complete'`).catch(() => false), name);

test('what was typed to log in can be saved from the page that follows, and that page learns nothing', async () => {
  await visit('/goes-on');
  await type('user', 'me');
  await type('pass', 'typed "one"');
  await go();
  await at('/welcome');
  await offered();
  assert.deepEqual(saves(), [], 'nothing before the click');
  await clickHint();
  await notice('saved');
  assert.deepEqual(saves(), [['me', 'typed "one"', base]]);
  assert.equal(await page.run('document.documentElement.outerHTML.includes("typed")'), false);
});

test('a page that stays is offered it once the field has gone', async () => {
  await visit('/stays');
  await type('user', 'me');
  await type('pass', 'typed');
  await go();
  await offered();
  assert.equal(await page.run('document.getElementById("pass")'), null);
  await page.key('ArrowDown', 1);
  await ready();
  await page.key('ArrowDown', 1);
  await notice('saved');
  assert.deepEqual(saves(), [['me', 'typed', base]]);
});

test('the name from the page before is saved with the password', async () => {
  await visit('/name-goes-on');
  await type('email', 'me@example.com');
  await go();
  await at('/password-goes-on');
  await type('pass', 'typed');
  await go();
  await at('/welcome');
  await offered();
  await clickHint();
  await notice('saved');
  assert.deepEqual(saves(), [['me@example.com', 'typed', base]]);
});

test('a password that the page shows as plain text is saved too, and never as the name', async () => {
  for (const [when, before, after] of [['before', "pass.type = 'text'; pass.autocomplete = 'current-password'", ''], ['after', '', "pass.type = 'text'"]]) {
    await visit('/goes-on');
    await type('user', 'me');
    await page.run(before);
    await type('pass', `shown ${when}`);
    await page.run(after);
    await go();
    await at('/welcome');
    await offered();
    await clickHint();
    await notice('saved');
    assert.deepEqual(saves().at(-1), ['me', `shown ${when}`, base]);
  }
});

test('of a changed password the new one counts', async () => {
  await visit('/change');
  await type('old', 'before');
  await type('pass', 'after');
  await type('again', 'after');
  await go();
  await at('/welcome');
  await offered();
  await clickHint();
  await notice('saved');
  assert.deepEqual(saves(), [['', 'after', base]]);
});

test('Escape lets it go, and the next page offers nothing', async () => {
  await visit('/goes-on');
  await type('pass', 'typed');
  await go();
  await at('/welcome');
  await offered();
  await page.key('Escape');
  await until(async () => !(await page.hint()), 'the button to go');
  await page.go(`${base}/login`);
  await sleep(1500); // it would be offered every second
  assert.equal(await page.hint(), null);
  assert.deepEqual(saves(), []);
});

test('nothing is offered for what was filled in, or what the page itself put there', async () => {
  await visit('/goes-on');
  await hintFor('pass');
  await clickHint();
  await fillAnswered();
  await go();
  await at('/welcome');
  await page.go(`${base}/goes-on`);
  await page.run("user.value = 'x'; pass.value = 'y'; go.click()");
  await at('/welcome');
  await sleep(1500);
  assert.equal(await page.hint(), null);
});

test('a strong password goes into both fields of a new account, and is offered to be saved', async () => {
  answer({ state: 'no' });
  await visit('/sign-up');
  await type('email', 'me@example.com');
  assert.equal((await hintFor('pass')).text, text('makePassword'));
  await clickHint();
  const [email, one, two] = await until(async () => { const v = (await values()).split('|'); return v[1] && v; }, 'the password');
  assert.deepEqual([email, two], ['me@example.com', one]);
  for (const kind of [/^[A-Za-z2-9_.!-]{20}$/, /[A-Z]/, /[a-z]/, /[2-9]/, /[-_.!]/]) assert.match(one, kind);
  await page.go(`${base}/bare`);
  await offered();
  await clickHint();
  await notice('saved');
  assert.deepEqual(saves(), [['me@example.com', one, base]]);
});

for (const [name, state, address] of [['Gluon cannot be asked', undefined, '/new'], ['Gluon needs its password first', 'openGluon', '/new'], ['the field takes only a short one', 'yes', '/short-new']]) {
  test(`no password is made if ${name}`, async () => {
    answer({ state });
    await visit(address);
    await focus('pass');
    await settled();
    await sleep(300);
    assert.equal(await page.hint(), null);
  });
}

// The button in the toolbar cannot be reached by the page, nor by this test, so its event is played.
const inToolbar = async (event, ...before) => {
  await settled(); // our script is there
  const tab = await worker("chrome.tabs.query({ active: true, lastFocusedWindow: true }).then(([t]) => t.id)");
  await worker(`chrome.${event}.dispatch(${[...before, `{ id: ${tab} }`].join(', ')})`);
};
const search = () => inToolbar('action.onClicked');
const badge = () => worker("chrome.tabs.query({ active: true, lastFocusedWindow: true }).then(([t]) => chrome.action.getBadgeText({ tabId: t.id }))");

test('what is chosen in the search goes into the page, whether or not a field has the focus', async () => {
  for (const field of ['', 'pass.focus()']) {
    await visit('/login');
    await page.run(field);
    await search();
    await until(async () => (await values()) === `dummy-user|${PASSWORD}`, 'the values');
    assert.deepEqual(calls('search').at(-1), { caller, op: 'search', origin: base, kind: 'password', talk: '7' });
    assert.equal(calls('fill').length, 0);
    await page.close();
  }
  await visit('/digits');
  await search();
  await until(async () => (await values()) === '1|2|3|4|5|6', 'the code');
});

test('a search that was closed changes nothing in the page and says nothing', async () => {
  answer({ search: { nothing: 'yes' } });
  await visit('/login');
  await search();
  await until(() => calls('search').length, 'the search');
  await settled();
  assert.deepEqual([await values(), await page.hint()], ['|', null]);
});

for (const [what, name] of [['without a login', '/shop-search'], ['that sends to another host', '/cross-action'], ['for a new account', '/sign-up']]) {
  test(`a page ${what} can be searched from, and takes nothing`, async () => {
    await visit(name);
    const before = await values();
    await search();
    const [call] = await until(() => calls('search').length && calls('search'), 'the search');
    assert.deepEqual(call, { caller, op: 'search', origin: '', kind: 'none', talk: '7' });
    await settled();
    assert.deepEqual([await values(), await badge()], [before, '']);
  });
}

test('without the app the button in the toolbar says so', async () => {
  rmSync(manifest);
  await visit('/shop-search');
  await search();
  await until(async () => (await badge()) === '!', 'the sign');
});

test('a page cannot open the search by itself', async () => {
  await visit('/login');
  assert.deepEqual(await beside({ op: 'search', kind: 'password' }), [{ error: 'refused' }]);
  assert.deepEqual(await beside({ op: 'quiet' }), [{ error: 'refused' }]);
  assert.deepEqual(calls(), []);
  assert.deepEqual(await page.beside("chrome.storage.local.get().then(() => 'read', () => 'refused')"), ['refused']);
});

test('a site made quiet shows no button until it is called for', async () => {
  await visit('/login');
  await inToolbar('contextMenus.onClicked', "{ menuItemId: 'quiet' }");
  await notice('quiet');
  await page.close();
  await visit('/login');
  await focus('pass');
  await settled();
  assert.deepEqual([await page.hint(), calls().length], [null, 0]);
  await page.key('ArrowDown', 1);
  assert.equal((await until(page.hint, 'the hint')).text, text('fillPassword'));
  await inToolbar('contextMenus.onClicked', "{ menuItemId: 'quiet' }");
  await notice('notQuiet');
  await page.close();
  await visit('/login');
  await hintFor('pass');
});

// From here on the shipped host's code answers, and only the agent is played.

test('the real host fills a password for the page that the browser named', async () => {
  swiftHost();
  await visit('/login', secure);
  await hintFor('pass');
  await clickHint();
  await until(async () => (await values()) === `dummy-user|${PASSWORD}`, 'the values');
  assert.deepEqual(agentCalls(), [
    `2001 list([GluonCore.Value.number(1), GluonCore.Value.number(1), GluonCore.Value.text("${secure}")])`,
    `2002 list([GluonCore.Value.number(1), GluonCore.Value.number(1), GluonCore.Value.text("${secure}"), GluonCore.Value.list([])])`,
  ]);
});

test('the real host opens the search, and passes on what was chosen there', async () => {
  swiftHost();
  await visit('/login');
  await search();
  await until(async () => (await values()) === `dummy-user|${PASSWORD}`, 'the values');
  assert.deepEqual(agentCalls(), [`2007 list([GluonCore.Value.number(1), GluonCore.Value.number(1), GluonCore.Value.text("${base}")])`]);
});

test('the real host fills a one-time code', async () => {
  swiftHost({ ready: 2 });
  await visit('/otp');
  assert.equal((await hintFor('otp')).text, text('unlockAndFill'));
  await clickHint();
  await until(async () => (await values()) === '123456', 'the code');
});

for (const [name, failure, said] of [
  ['refuses', 101, 'failed'], ['locks meanwhile', 24, 'failed'], ['finds nothing', 26, 'notFound'],
  ['needs the master password', 112, 'openGluon'],
]) {
  test(`nothing is filled if the owner or the agent ${name}`, async () => {
    swiftHost({ ready: 2 });
    await visit('/login');
    await hintFor('pass');
    swiftHost({ failure });
    await clickHint();
    await notice(said);
    assert.equal(await values(), '|');
  });
}

test('a vault that only the master password opens is said, and nothing can be clicked', async () => {
  swiftHost({ ready: 3 });
  await visit('/login');
  assert.equal((await hintFor('pass')).text, text('openGluon'));
  await clickHint();
  assert.equal(await fills(), 0);
  assert.equal(agentCalls().length, 1);
});

test('leaving the page ends the host, and the question with it', async () => {
  swiftHost();
  await visit('/login');
  writeFileSync(hold, '');
  await hintFor('pass');
  await clickHint();
  await until(() => agentCalls().length === 2, 'the question');
  assert.equal(running(`${standIn} serve`), true);
  await page.go(`${base}/bare`);
  await until(() => !running(`${standIn} serve`), 'the end of the host');
  await settled();
  assert.equal(await values(), '|');
});
