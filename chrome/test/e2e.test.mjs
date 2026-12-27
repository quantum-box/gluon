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
const PASSWORD = 'dummy-password-not-secret';
const ANSWERS = { state: 'yes', fill: { password: { user: 'dummy-user', password: PASSWORD }, otp: { code: '123456' } } };
const LOGIN = '<input id=user autocomplete=username><input id=pass type=password autocomplete=current-password>';
const PAGES = {
  '/login': `<form>${LOGIN}<button id=go>Go</button></form>`,
  '/bare': `${LOGIN}`,
  '/unmarked': '<form><input id=search type=search><input id=user type=email><input id=pass type=password></form>',
  '/otp': '<form><input id=otp autocomplete=one-time-code></form>',
  '/digits': `<form>${[1, 2, 3, 4, 5, 6].map((n) => `<input id=d${n} autocomplete=one-time-code maxlength=1>`).join('')}</form>`,
  '/number': '<form><input id=otp type=number autocomplete=one-time-code></form>',
  '/http-action': `<form action="http://gluon.test:PORT/login">${LOGIN}</form>`,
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
const agentLog = join(dir, 'agent.log');
const hostFile = join(dir, 'host.sh');
const NAME = 'com.quantum_box.gluon_dev';
const manifest = join(dir, `profile/NativeMessagingHosts/${NAME}.json`);
let servers, browser, page, base, secure, port, standIn;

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
const clickHint = async () => {
  await sleep(900); // the button must have been visible at its place for a while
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

  ({ standIn } = buildHost(dir));
  const profile = join(dir, 'profile');
  mkdirSync(join(profile, 'NativeMessagingHosts'), { recursive: true });
  browser = launch(profile, path('../extension'), ['--host-resolver-rules=MAP gluon.test 127.0.0.1', '--ignore-certificate-errors']);
  await until(async () => (await browser.send('Target.getTargets')).targetInfos.some((t) => t.url === `${caller}background.js`), 'the extension', 20000);
});
after(async () => {
  await browser?.stop();
  for (const server of servers ?? []) { server.closeAllConnections(); server.close(); }
  rmSync(dir, { recursive: true, force: true });
});
beforeEach(() => { answer(); fakeHost(); setManifest(); rmSync(log, { force: true }); rmSync(agentLog, { force: true }); });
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
for (const [name, [script, notice]] of Object.entries(CHANGES)) {
  test(`nothing is filled if ${name} before the answer`, async () => {
    await visit('/login');
    await page.run("window.first = [...document.querySelectorAll('input')]");
    await changeDuringFill(() => page.run(`{ ${script} }`));
    if (notice) await until(async () => (await page.hint())?.text === '画面が変わったため入力しませんでした', 'the notice');
    else await sleep(1000);
    assert.equal(await page.run("first.concat(...document.querySelectorAll('input')).map((i) => i.value).join('')"), '', 'also not in fields that were taken out');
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

// Each with real clicks, but not one that the owner meant for the button.
const pressed = async () => { await sleep(500); return calls('fill').length; };

test('a button that appears under repeated clicks is not pressed', async () => {
  await visit('/login');
  const { x, y } = await hintFor('pass');
  await page.run('pass.blur()');
  for (let i = 0; i < 12; i++) {
    await page.click(x, y);
    if (i === 1) await focus('pass');
    await sleep(100);
  }
  assert.notEqual(await page.hint(), null);
  assert.equal(await pressed(), 0);
  await clickHint(); // and then a click that is meant for it
  assert.equal(await pressed(), 1);
});

test('a button that the page moves under a click is not pressed', async () => {
  await visit('/login');
  await hintFor('pass');
  await sleep(900);
  await page.run("(() => { const host = document.documentElement.lastElementChild; host.style.setProperty('left', '300px', 'important'); host.style.setProperty('top', '200px', 'important'); })()");
  await page.click(320, 215);
  assert.equal(await pressed(), 0);
});

test('a press that began elsewhere does not count', async () => {
  await visit('/login');
  const { x, y } = await hintFor('pass');
  await sleep(900);
  for (const [type, dx] of [['mousePressed', 400], ['mouseMoved', 0], ['mouseReleased', 0]]) {
    await page.call('Input.dispatchMouseEvent', { type, x: x + dx, y, button: 'left', clickCount: 1 });
  }
  assert.equal(await pressed(), 0);
});

test('a button that the page brings back is dead', async () => {
  await visit('/login');
  await hintFor('pass');
  await sleep(900);
  await page.run("(() => { const host = document.documentElement.lastElementChild; window.kept = host; pass.blur(); document.documentElement.append(host); host.showPopover(); })()");
  assert.equal(await page.run('kept.isConnected'), true);
  await clickHint();
  assert.equal(await pressed(), 0);
  assert.equal(await values(), '|');
});

test('a page cannot tell from the button what Gluon said', async () => {
  const seen = [];
  for (const state of ['yes', 'locked', 'openGluon']) {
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

const NOTHING = '入力できませんでした';
const notice = (text) => until(async () => (await page.hint())?.text === text, `the notice ${text}`);

test('boxes for single digits get no hint', async () => {
  await visit('/digits');
  await noHint('d1');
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
    await sleep(1000);
    assert.equal(await values(), '');
  });
}

test('a missing host means no hint', async () => {
  rmSync(manifest);
  await visit('/login');
  await noHint('pass');
});

test('a host that disappears before the click fills nothing and says so', async () => {
  await visit('/login');
  await hintFor('pass');
  rmSync(manifest);
  await clickHint();
  await notice(NOTHING);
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
    await notice(NOTHING);
    assert.equal(await values(), '|');
  });
}

for (const [name, command] of Object.entries({ 'talks nonsense': "printf 'nonsense and more nonsense'", 'ends without a word': 'exit 0', 'announces more than it sends': "printf '\\100\\0\\0\\0{'" })) {
  test(`a host that ${name} fills nothing and says so`, async () => {
    await visit('/login');
    await hintFor('pass');
    runHost(command);
    await clickHint();
    await notice(NOTHING);
    assert.equal(await values(), '|');
  });
}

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

test('the real host fills a one-time code', async () => {
  swiftHost({ ready: 2 });
  await visit('/otp');
  assert.equal((await hintFor('otp')).text, 'Gluon のロックを解除して入力');
  await clickHint();
  await until(async () => (await values()) === '123456', 'the code');
});

for (const [name, failure, text] of [
  ['refuses', 101, NOTHING], ['locks meanwhile', 24, NOTHING], ['finds nothing', 26, 'このページに合う項目がありません'],
  ['needs the master password', 112, 'Gluon を開いてロックを解除してください'],
]) {
  test(`nothing is filled if the owner or the agent ${name}`, async () => {
    swiftHost({ ready: 2 });
    await visit('/login');
    await hintFor('pass');
    swiftHost({ failure });
    await clickHint();
    await notice(text);
    assert.equal(await values(), '|');
  });
}

test('a vault that only the master password opens is said, and nothing can be clicked', async () => {
  swiftHost({ ready: 3 });
  await visit('/login');
  assert.equal((await hintFor('pass')).text, 'Gluon を開いてロックを解除してください');
  await clickHint();
  await sleep(500);
  assert.equal(agentCalls().length, 1);
});

test('leaving the page ends the host, and the question with it', async () => {
  swiftHost();
  await visit('/login');
  const running = () => { try { return execFileSync('pgrep', ['-f', `${standIn} serve`]).length > 0; } catch { return false; } };
  writeFileSync(hold, '');
  await hintFor('pass');
  await clickHint();
  await until(() => agentCalls().length === 2, 'the question');
  assert.equal(running(), true);
  await page.go(`${base}/bare`);
  await until(() => !running(), 'the end of the host', 1500);
  await sleep(500);
  assert.equal(await values(), '|');
});
