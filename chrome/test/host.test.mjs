// The native host. The program as shipped can only refuse here, because it accepts nobody but Google Chrome
// and a signed agent. So its code also runs with a stand-in agent; see host/main.swift.
import { spawn, spawnSync } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test, { after, before, beforeEach } from 'node:test';
import assert from 'node:assert/strict';
import { until } from './browser.mjs';
import { buildHost } from './build-host.mjs';

const read = (path) => readFileSync(path.startsWith('/') ? path : new URL(path, import.meta.url), 'utf8');
const id = read('../extension-id.txt').trim();
const caller = `chrome-extension://${id}/`;
const PASSWORD = 'dummy-password-not-secret';
const dir = mkdtempSync(join(tmpdir(), 'gluon-host-'));
const refused = { error: 'refused' };
const ask = { op: 'fill', origin: 'https://example.com', kind: 'password', talk: '6' };
const save = { op: 'save', origin: 'https://example.com', user: 'me', password: PASSWORD, talk: '6' };
let host, standIn;

const packed = (body, length) => {
  const json = Buffer.from(typeof body === 'string' ? body : JSON.stringify(body));
  const head = Buffer.alloc(4);
  head.writeUInt32LE(length ?? json.length);
  return Buffer.concat([head, json]);
};
const reply = (out) => {
  assert.equal(out.readUInt32LE(), out.length - 4, 'exactly one message');
  return JSON.parse(out.subarray(4));
};
const run = (program, args, input) => {
  const child = spawn(program, args, { stdio: ['pipe', 'pipe', 'pipe'] });
  const out = { child, bytes: Buffer.alloc(0), errors: '' };
  child.stdout.on('data', (d) => { out.bytes = Buffer.concat([out.bytes, d]); });
  child.stderr.on('data', (d) => { out.errors += d; });
  child.stdin.on('error', () => {});
  child.stdin.write(input);
  out.exit = new Promise((resolve) => child.once('close', resolve));
  return out;
};
// Keeps the input open, as Chrome does.
const call = async (body, { script = {}, args = [caller], length, mode = 'serve', program } = {}) => {
  writeFileSync(join(dir, 'agent.json'), JSON.stringify(script));
  const p = run(program ?? standIn, program ? args : [mode, dir, ...args], packed(body, length));
  assert.equal(await p.exit, 0);
  assert.equal(p.errors, '');
  return reply(p.bytes);
};
const asked = () => (existsSync(join(dir, 'agent.log')) ? read(join(dir, 'agent.log')).trim().split('\n') : []);

before(() => { ({ host, standIn } = buildHost(dir)); });
beforeEach(() => { for (const f of ['agent.log', 'hold']) rmSync(join(dir, f), { force: true }); });
after(() => rmSync(dir, { recursive: true, force: true }));

test('the host and the installer know the recorded extension id, and the host checks its parent', () => {
  assert.ok(read('../../apple/Core/Edition.swift').includes(`chromeExtension = "${caller}"`));
  assert.ok(read('../../apple/edition.sh').includes(`gluon_extension=${id}\n`));
  assert.ok(read('../../apple/ChromeHost/main.swift').includes('startedByChrome: { ChromeHost.isChrome(getppid()) }, FillClient(as: .chromeHost)'));
});

test('the program itself refuses everybody but Chrome', async () => {
  assert.deepEqual(await call(ask, { program: host }), refused);
  assert.deepEqual(await call(ask, { mode: 'checked' }), refused);
  assert.deepEqual(asked(), []);
  assert.equal(spawnSync(standIn, ['chrome', String(process.pid)]).stdout.toString(), 'false\n');
});

test('the program itself contains no vault and no stand-in', () => {
  const symbols = spawnSync('nm', [host], { maxBuffer: 1 << 28 }).stdout.toString();
  assert.ok(symbols.length > 1000);
  assert.doesNotMatch(symbols, /_gl_call|StandIn/);
});

test('a card and an address are handed over as the parts that the agent gave', async () => {
  const parts = { 'cc-number': '4111111111111111', 'cc-csc': '123' };
  for (const kind of ['card', 'address']) assert.deepEqual(await call({ ...ask, kind }, { script: { parts } }), parts);
});

test('for a frame the agent is told both sites', async () => {
  const parts = { 'cc-number': '4111111111111111' };
  assert.deepEqual(await call({ ...ask, kind: 'card', outer: 'https://shop.example' }, { script: { parts } }), parts);
  assert.match(asked().join(), /https:\/\/example\.com.*https:\/\/shop\.example/);
});

const wrongArguments = {
  'another extension': [`chrome-extension://${'a'.repeat(32)}/`], 'no caller': [], 'no final slash': [caller.slice(0, -1)], 'a path': [`${caller}x`],
  'upper case': [caller.toUpperCase()], 'something before': [` ${caller}`], 'one more argument': [caller, 'x'], 'our caller second': ['x', caller],
};
for (const [name, args] of Object.entries(wrongArguments)) {
  test(`refuses ${name}`, async () => {
    assert.deepEqual(await call(ask, { args }), refused);
    assert.deepEqual(asked(), []);
  });
}

const wrongMessages = {
  'broken JSON': ['{'], 'no JSON': ['hello'], 'a list': [['fill']], 'text after the message': [`${JSON.stringify(ask)}{}`], nothing: ['', 0],
  'an unknown operation': [{ ...ask, op: 'list' }], 'an unknown kind': [{ ...ask, kind: 'all' }], 'no kind': [{ op: 'fill', origin: 'x', talk: '6' }],
  'no origin': [{ op: 'fill', kind: 'otp', talk: '6' }], 'no number of the talk': [{ op: 'fill', kind: 'otp', origin: 'x' }],
  'a number that is no text': [{ ...ask, talk: 1 }], 'a text that is no number': [{ ...ask, talk: 'x' }], 'an extra field': [{ ...ask, item: 'x' }], 'an origin that is no text': [{ ...ask, origin: { a: 1 } }],
  'a site around that is no text': [{ ...ask, outer: 1 }], 'a site around, only to ask': [{ ...ask, op: 'available', outer: 'https://shop.example' }],
  'a save without a name': [(({ user, ...rest }) => rest)(save)], 'a save of a kind': [{ ...save, kind: 'password' }], 'a fill with a password': [{ ...ask, password: 'x' }], 'a fill of nothing': [{ ...ask, kind: 'none' }], 'a search of nothing for a page': [{ ...ask, op: 'search', kind: 'none' }],
  'more than 4096 bytes': [{ ...ask, origin: `https://${'a'.repeat(4096)}` }], 'a huge length': [ask, 0xffffffff],
};
for (const [name, [body, length]] of Object.entries(wrongMessages)) {
  test(`refuses ${name}`, async () => {
    assert.deepEqual(await call(body, { length }), refused);
    assert.deepEqual(asked(), []);
  });
}

test('takes a message of exactly 4096 bytes', async () => {
  const origin = 'a'.repeat(4096 - JSON.stringify({ ...ask, origin: '' }).length);
  assert.deepEqual(await call({ ...ask, origin }), { user: 'dummy-user', password: PASSWORD });
});

test('refuses a message that is cut off, and says nothing', async () => {
  const p = run(standIn, ['serve', dir, caller], packed(ask, 200));
  p.child.stdin.end();
  await p.exit;
  assert.deepEqual(reply(p.bytes), refused);
  assert.deepEqual(asked(), []);
});

test('talks as the extension in the same app does', () => {
  assert.ok(read('../../apple/Core/PageRequest.swift').includes('static let talk = 6\n'));
  assert.ok(read('../extension/policy.js').includes("const TALK = '4';"));
});

test('has the older one of the two renewed, whatever is asked', async () => {
  const reload = { state: 'reload', error: 'reload' }, update = { state: 'update', error: 'update' };
  const { talk, ...before } = ask;
  for (const body of [{ ...before, version: '0.4.0' }, { ...ask, talk: '1' }, { version: '0.1.9', op: 'something old' }]) assert.deepEqual(await call(body), reload);
  for (const body of [{ ...ask, talk: '5' }, { ...ask, op: 'available', talk: '99' }, { talk: '5', op: 'something new', more: 'x' }]) assert.deepEqual(await call(body), update);
  assert.deepEqual(await call({ ...ask, talk: '6' }, { program: host }), refused, 'only Chrome is told');
  assert.deepEqual(asked(), []);
});

test('says only whether something fits, never what', async () => {
  for (const [ready, state] of [[0, 'no'], [1, 'yes'], [2, 'locked'], [3, 'openGluon']]) {
    assert.deepEqual(await call({ ...ask, op: 'available' }, { script: { ready } }), { state });
  }
});

test('passes on the origin as the browser wrote it, and the kind', async () => {
  assert.deepEqual(await call({ ...ask, kind: 'otp', origin: 'https://example.com:8443' }), { code: '123456' });
  assert.match(asked()[0], /^2002 .*number\(2\), .*number\(1\), .*text\("https:\/\/example\.com:8443"\), .*list\(\[\]\)\]\)$/);
  assert.equal(asked().length, 1);
});

test('passes on what is to be saved, and says only that it was', async () => {
  assert.deepEqual(await call(save), { saved: 'yes' });
  assert.match(asked()[0], /^2006 .*number\(1\), .*text\("https:\/\/example\.com"\), .*text\("me"\), .*text\("dummy-password-not-secret"\)\]\)$/);
  assert.deepEqual(await call(save, { script: { failure: 112 } }), { error: 'openGluon' });
  assert.deepEqual(await call(save, { script: { failure: 101 } }), refused);
});

test('passes on a search with its page or without one, and what was chosen, if anything', async () => {
  const search = { ...ask, op: 'search' }, alone = { ...search, origin: '', kind: 'none' };
  assert.deepEqual(await call(search), { user: 'dummy-user', password: PASSWORD });
  assert.deepEqual(await call({ ...search, kind: 'otp' }), { code: '123456' });
  assert.deepEqual(await call(alone), { nothing: 'yes' });
  assert.deepEqual(await call(search, { script: { closed: true } }), { nothing: 'yes' });
  assert.match(asked()[0], /^2007 .*number\(1\), .*number\(1\), .*text\("https:\/\/example\.com"\)\]\)$/);
  assert.match(asked()[2], /^2007 .*number\(0\), .*number\(1\), .*text\(""\)\]\)$/);
  assert.deepEqual(await call(search, { script: { failure: 101 } }), refused);
  assert.equal(asked().length, 5);
});

test('an error carries a fixed word and nothing else', async () => {
  for (const [failure, error] of [[112, 'openGluon'], [26, 'notFound'], [101, 'refused'], [24, 'refused'], [15, 'refused'], [14, 'refused'], [9999, 'refused']]) {
    for (const op of ['fill', 'available']) assert.deepEqual(await call({ ...ask, op }, { script: { failure } }), { error });
  }
  assert.deepEqual(await call({ ...ask, op: 'available' }, { script: { ready: 9 } }), refused, 'an unknown answer');
});

test('an agent of another build is asked nothing', async () => {
  assert.deepEqual(await call(ask, { script: { build: 'other' } }), refused);
  assert.deepEqual(asked(), []);
});

for (const [name, act] of Object.entries({ 'closes the pipe': (p) => p.stdin.end(), 'sends more': (p) => p.stdin.write('x') })) {
  test(`ends at once, without the secret, when Chrome ${name}`, async () => {
    writeFileSync(join(dir, 'hold'), '');
    writeFileSync(join(dir, 'agent.json'), '{}');
    const p = run(standIn, ['serve', dir, caller], packed(ask));
    await until(() => asked().length, 'the question');
    act(p.child);
    const late = setTimeout(() => p.child.kill('SIGKILL'), 3000);
    assert.equal(await p.exit, 0);
    clearTimeout(late);
    assert.equal(p.bytes.length, 0);
  });
}

test('the installer writes one exact file, and only where Chrome and the host are', () => {
  const app = join(dir, 'My Gluon.app');
  const chrome = join(dir, 'Chrome');
  const program = join(app, 'Contents/Helpers/gluon-chrome-host');
  const setup = (what, from = app) => spawnSync(standIn, ['setup', what, from, chrome]).stdout.toString().trim();
  assert.equal(setup('install'), 'noChrome');
  assert.equal(existsSync(chrome), false);
  mkdirSync(chrome);
  assert.equal(setup('install'), 'noHost');
  mkdirSync(join(app, 'Contents/Helpers'), { recursive: true });
  writeFileSync(program, '');
  assert.equal(setup('install'), 'noHost', 'not a program');
  assert.deepEqual(readdirSync(chrome), []);
  chmodSync(program, 0o755);
  assert.equal(setup('installed'), 'false');
  assert.equal(setup('install'), 'true');
  assert.equal(setup('install'), 'true');
  const folder = join(chrome, 'NativeMessagingHosts');
  assert.deepEqual(readdirSync(folder), ['com.quantum_box.gluon_dev.json']);
  assert.deepEqual(JSON.parse(read(join(folder, 'com.quantum_box.gluon_dev.json'))),
    { name: 'com.quantum_box.gluon_dev', description: 'Gluon Dev', path: program, type: 'stdio', allowed_origins: [caller] });
  assert.equal(setup('installed', join(dir, 'Other.app')), 'false', 'names another place');
  assert.equal(setup('remove'), 'false');
  assert.equal(setup('remove'), 'false');
  assert.deepEqual(readdirSync(folder), []);
});
