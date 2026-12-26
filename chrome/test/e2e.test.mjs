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

const path = (relative) => fileURLToPath(new URL(relative, import.meta.url));
const id = readFileSync(path('../extension-id.txt'), 'utf8').trim();
const caller = `chrome-extension://${id}/`;
const PASSWORD = 'dummy-password-not-secret';
const ANSWERS = { state: 'yes', fill: { password: { user: 'dummy-user', password: PASSWORD }, otp: { code: '123456' } } };
const LOGIN = '<input id=user autocomplete=username><input id=pass type=password autocomplete=current-password>';
const PAGES = {
  '/login': `<form>${LOGIN}<button id=go>Go</button></form>`,
  '/bare': `${LOGIN}`,
  '/unmarked': '<form><input id=search type=search><input id=user type=email><input id=pass type=password></form>',
  '/otp': '<form><input id=otp autocomplete=one-time-code></form>',
  '/new': '<form><input id=pass type=password autocomplete=new-password></form>',
  '/frame': '<input id=pass type=password><br><iframe id=frame src="/login" width=600 height=200></iframe>',
  '/other-frame': '<input id=pass type=password><br><iframe id=frame src="http://127.0.0.1:PORT/login" width=600 height=200></iframe>',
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
  '/dialog': `<dialog id=box><form>${LOGIN}</form></dialog><script>box.showModal()</script>`,
};

const dir = mkdtempSync(join(tmpdir(), 'gluon-e2e-'));
const hold = join(dir, 'hold');
const log = join(dir, 'calls.log');
let servers, browser, page, base, secure, port;

const calls = (op) => (existsSync(log) ? readFileSync(log, 'utf8').trim().split('\n').map((line) => JSON.parse(line)) : [])
  .filter((call) => !op || call.op === op);
const answer = (change) => writeFileSync(join(dir, 'state.json'), JSON.stringify({ ...ANSWERS, ...change }));
const values = () => page.run("[...document.querySelectorAll('input')].map((i) => i.value).join('|')");
const focus = (field) => page.run(`document.getElementById('${field}').focus()`);
const hintFor = async (field) => { await focus(field); return until(page.hint, 'the hint'); };
const clickHint = async () => {
  await sleep(400); // the browser needs a moment to confirm that the button is really visible
  const { x, y } = await page.hint();
  await page.click(x, y);
};
const visit = async (name, origin = base) => { page = await browser.open(origin + name); };
const noHint = async (field, asked = 0) => {
  await focus(field);
  await until(() => calls().length >= asked, 'the host');
  await sleep(600);
  assert.equal(await page.hint(), null);
  assert.equal(calls().length, asked);
};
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
    response.end(`<!doctype html><body>${(PAGES[request.url] ?? '').replaceAll('PORT', port)}`);
  };
  const [key, cert] = [join(dir, 'key.pem'), join(dir, 'cert.pem')];
  execFileSync('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1', '-subj', '/CN=gluon.test', '-keyout', key, '-out', cert], { stdio: 'ignore' });
  servers = [http.createServer(serve), https.createServer({ key: readFileSync(key), cert: readFileSync(cert) }, serve)];
  for (const server of servers) await new Promise((resolve, reject) => server.once('error', reject).listen(0, '127.0.0.1', resolve));
  port = servers[0].address().port;
  base = `http://localhost:${port}`;
  secure = `https://gluon.test:${servers[1].address().port}`;

  const host = join(dir, 'host.sh');
  writeFileSync(host, `#!/bin/sh\nexec '${process.execPath}' '${path('fake-host.mjs')}' '${dir}' "$@"\n`, { mode: 0o755 });
  const profile = join(dir, 'profile');
  mkdirSync(join(profile, 'NativeMessagingHosts'), { recursive: true });
  const name = 'com.quantum_box.gluon_dev';
  writeFileSync(join(profile, `NativeMessagingHosts/${name}.json`),
    JSON.stringify({ name, description: 'fake', path: host, type: 'stdio', allowed_origins: [caller] }));
  browser = launch(profile, path('../extension'), ['--host-resolver-rules=MAP gluon.test 127.0.0.1', '--ignore-certificate-errors']);
  await until(async () => (await browser.send('Target.getTargets')).targetInfos.some((t) => t.url === `${caller}background.js`), 'the extension', 20000);
});
after(async () => {
  await browser?.stop();
  for (const server of servers ?? []) { server.closeAllConnections(); server.close(); }
  rmSync(dir, { recursive: true, force: true });
});
beforeEach(() => { answer(); rmSync(log, { force: true }); });
afterEach(async () => { rmSync(hold, { force: true }); await page?.close(); page = null; });

test('focus shows a hint without a username and releases nothing', async () => {
  await visit('/login');
  assert.equal((await hintFor('pass')).text, 'Gluon でパスワードを入力');
  assert.deepEqual(calls(), [{ caller, op: 'available', origin: base, kind: 'password' }]);
  assert.equal(await values(), '|');
});

test('a click fills the username and password, and nothing else learns them', async () => {
  await visit('/login');
  await page.run(`window.seen = []; for (const n of ['input', 'change', 'message']) addEventListener(n, (e) => seen.push([n, e.data ?? null, e.detail ?? null]))`);
  await hintFor('pass');
  await clickHint();
  await until(async () => (await values()) === `dummy-user|${PASSWORD}`, 'the values');
  assert.deepEqual(calls('fill'), [{ caller, op: 'fill', origin: base, kind: 'password' }]);
  assert.deepEqual(await page.run('seen'), ['input', 'change', 'input', 'change'].map((n) => [n, null, null]));
  assert.equal(await page.run('document.documentElement.outerHTML.includes("dummy-") || localStorage.length + sessionStorage.length > 0'), false);
  assert.deepEqual(page.logs(), []);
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
  await noHint('pass');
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
  assert.equal((await hintFor('otp')).text, 'Gluon で確認コードを入力');
  await clickHint();
  await until(async () => (await values()) === '123456', 'the code');
  assert.deepEqual(calls().map((c) => c.kind), ['otp', 'otp']);
});

test('a refused fill leaves the fields empty and says so', async () => {
  answer({ fill: { password: { error: 'denied' } } });
  await visit('/login');
  await hintFor('pass');
  await clickHint();
  await until(async () => (await page.hint())?.text === '入力できませんでした', 'the notice');
  assert.equal(await values(), '|');
  await page.run('pass.blur(); pass.focus()'); // as when an approval prompt closes
  await sleep(600);
  assert.equal((await page.hint())?.text, '入力できませんでした');
});

test('a locked vault offers to unlock', async () => {
  answer({ state: 'locked', fill: { password: { error: 'locked' } } });
  await visit('/login');
  assert.equal((await hintFor('pass')).text, 'Gluon のロックを解除して入力');
  await clickHint();
  await until(async () => (await page.hint())?.text === '入力できませんでした', 'the notice');
  assert.equal(await values(), '|');
});

test('no saved item means no hint', async () => {
  answer({ state: 'no' });
  await visit('/login');
  await noHint('pass', 1);
});

test('moving the focus in a loop does not start a host each time', async () => {
  await visit('/login');
  await page.run("(async () => { for (let i = 0; i < 40; i++) { user.focus(); await 0; pass.focus(); await 0; } })()");
  await until(page.hint, 'the hint');
  assert.equal(calls().length, 1);
});

for (const [what, name] of [['new-password', '/new'], ['card security code', '/card']]) {
  test(`a ${what} field gets no hint`, async () => {
    await visit(name);
    await noHint('pass');
  });
}

// The last value: whether the field is still there to show a notice at.
const CHANGES = {
  'the password field is replaced': ['pass.replaceWith(pass.cloneNode())', false],
  'the password field becomes hidden': ['pass.style.opacity = 0', false],
  'the password field is covered': ["const c = document.createElement('div'); c.style = 'position:fixed;inset:0;background:#fff'; document.body.append(c)", false],
  'the password field becomes readable text': ["pass.type = 'text'", true],
  'the password field moves to another form': ["const f = document.createElement('form'); document.body.append(f); f.append(pass)", true],
  'the form points to another host': ["document.forms[0].action = 'https://example.com/'", true],
  'the form points to a host that starts with the same name': ["document.forms[0].action = location.origin.replace('localhost', 'localhost.example.com')", true],
  'the form points to another port': ["document.forms[0].action = 'http://localhost:1/'", true],
  'a button points to another host': ["go.setAttribute('formaction', 'https://example.com/')", true],
};
for (const [name, [script, notice]] of Object.entries(CHANGES)) {
  test(`nothing is filled if ${name} before the answer`, async () => {
    await visit('/login');
    await changeDuringFill(() => page.run(script));
    if (notice) await until(async () => (await page.hint())?.text === '画面が変わったため入力しませんでした', 'the notice');
    else await sleep(1000);
    assert.equal(await values(), '|');
  });
}

test('nothing is filled after navigation, or after going back', async () => {
  await visit('/login');
  await changeDuringFill(() => page.go(`${base}/bare`));
  await sleep(700);
  assert.equal(await values(), '|');
  await page.run('history.back()');
  await until(() => page.run("location.pathname === '/login' && document.readyState === 'complete'").catch(() => false), 'the first page');
  await sleep(300);
  assert.equal(await values(), '|');
});

const UNSEEN = {
  'not displayed': "pass.style.display = 'none'",
  'off the right of the window': "pass.style = 'position:fixed;left:9000px'",
  'off the bottom of the window': "pass.style = 'position:fixed;top:9000px'",
  'almost transparent': 'pass.style.opacity = .001',
  'inside something almost transparent': "const s = document.createElement('span'); s.style.opacity = .001; pass.before(s); s.append(pass)",
  'under a cover that lets clicks through':
    "const c = document.createElement('div'), b = pass.getBoundingClientRect(); c.style = `position:fixed;left:${b.x}px;top:${b.y}px;width:${b.width}px;height:${b.height}px;background:#fff;pointer-events:none`; document.body.append(c)",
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

for (const name of ['/frame', '/other-frame']) {
  test(`an embedded page gets no hint (${name})`, async () => {
    await visit(name);
    const { x, y } = await page.run('(({ x, y }) => ({ x, y }))(frame.getBoundingClientRect())');
    await page.click(x + 60, y + 22); // the first field inside the frame
    await until(() => page.run("document.activeElement.id === 'frame'"), 'focus in the frame');
    await sleep(600);
    assert.equal(await page.hint(), null);
    assert.equal(calls().length, 0);
    await hintFor('pass'); // the outer page still works
  });
}

for (const name of ['/cross-action', '/cross-button']) {
  test(`a form that sends to another host gets no hint (${name})`, async () => {
    await visit(name);
    await noHint('pass');
  });
}

test('a page script cannot reach or press the button', async () => {
  await visit('/login');
  await hintFor('pass');
  await sleep(400);
  assert.equal(await page.run('document.documentElement.lastElementChild.shadowRoot'), null);
  const { x, y } = await page.hint();
  await page.run(`(() => {
    const host = document.documentElement.lastElementChild;
    host.click();
    for (const el of [host, document.elementFromPoint(${x}, ${y})]) el.dispatchEvent(new MouseEvent('click', { bubbles: true, composed: true, clientX: ${x}, clientY: ${y} }));
  })()`);
  await sleep(500);
  assert.equal(calls('fill').length, 0);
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
    await page.run(`(() => { const host = document.documentElement.lastElementChild; ${script} })()`);
    await clickHint();
    await sleep(500);
    assert.equal(calls('fill').length, 0);
    assert.equal(await values(), '|');
  });
}
