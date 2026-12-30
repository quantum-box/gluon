import { createHash } from 'node:crypto';
import { readdirSync, readFileSync } from 'node:fs';
import { join, relative } from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import assert from 'node:assert/strict';
import { hostRequest, pageReply, trustedOrigin } from '../extension/policy.js';

const read = (path) => readFileSync(new URL(path, import.meta.url), 'utf8');
const id = read('../extension-id.txt').trim();
const manifest = JSON.parse(read('../extension/manifest.json'));
const sender = (change) => ({ id, tab: { id: 1 }, frameId: 0, documentLifecycle: 'active', origin: 'https://example.com', ...change });
const us = { id, version: manifest.version };
const refused = { error: 'refused' };

test('the manifest key gives the recorded extension id', () => {
  const hex = createHash('sha256').update(Buffer.from(manifest.key, 'base64')).digest('hex').slice(0, 32);
  assert.equal([...hex].map((c) => 'abcdefghijklmnop'[parseInt(c, 16)]).join(''), id);
});

test('the extension asks for native messaging only', () => {
  assert.deepEqual(manifest.permissions, ['nativeMessaging']);
  assert.equal(manifest.host_permissions, undefined);
  assert.equal(manifest.web_accessible_resources, undefined);
  assert.equal(manifest.content_scripts[0].match_about_blank, undefined);
  assert.equal(manifest.content_scripts[0].match_origin_as_fallback, undefined);
});

for (const origin of ['https://example.com', 'https://example.com:8443', 'http://localhost:8765', 'http://127.0.0.1', 'http://[::1]:3000']) {
  test(`trusts ${origin}`, () => assert.equal(trustedOrigin(sender({ origin }), id), origin));
}

const untrusted = {
  'another extension': { id: 'a'.repeat(32) },
  'no tab': { tab: undefined },
  'an unknown frame': { frameId: undefined },
  'a page kept for the back button': { documentLifecycle: 'cached' },
  'a preloaded page': { documentLifecycle: 'prerender' },
  'an unknown page state': { documentLifecycle: undefined },
  'plain http': { origin: 'http://example.com' },
  'a name that only starts with localhost': { origin: 'http://localhost.example.com' },
  'a sandboxed page': { origin: 'null' },
  'no origin': { origin: undefined },
  'a file': { origin: 'file://' },
  'another extension page': { origin: `chrome-extension://${id}` },
  'an address instead of an origin': { origin: 'https://example.com/login' },
  'user info': { origin: 'https://user@example.com' },
};
for (const [name, change] of Object.entries(untrusted)) {
  test(`refuses ${name}`, () => assert.equal(hostRequest({ op: 'fill', kind: 'password' }, sender(change), us), null));
}

test('the site in a message is ignored', () => {
  const message = { op: 'fill', kind: 'otp', origin: 'https://bank.example', version: '9', extra: 1 };
  assert.deepEqual(hostRequest(message, sender(), us), { op: 'fill', origin: 'https://example.com', kind: 'otp', version: manifest.version });
});

test('a frame is named by its own origin', () => {
  assert.equal(trustedOrigin(sender({ frameId: 3 }), id), 'https://example.com');
  assert.equal(trustedOrigin(sender({ frameId: 3, origin: 'null' }), id), null);
});

const messages = (language) => JSON.parse(read(`../extension/_locales/${language}/messages.json`));

test('every text is there in every language, and none is in the code', () => {
  const script = read('../extension/content.js');
  const listed = /const TEXTS = Object\.fromEntries\(\[([^\]]*)\]/.exec(script)[1].match(/\w+/g);
  const names = ['name', 'description', ...listed].sort();
  for (const language of readdirSync(new URL('../extension/_locales/', import.meta.url)).filter((n) => n !== '.DS_Store')) {
    const all = messages(language);
    assert.deepEqual(Object.keys(all).sort(), names, language);
    // Chrome would take $ for a place to put something, and nothing is put anywhere.
    for (const [name, { message }] of Object.entries(all)) assert.match(message, /^[^\s$][^$\n]*[^\s$]$/, `${language}: ${name}`);
  }
  const used = [...script.matchAll(/TEXTS\.(\w+)/g)].map((m) => m[1]);
  assert.deepEqual([...new Set(used)].sort(), listed.sort());
  assert.deepEqual([manifest.name, manifest.description, manifest.default_locale], ['__MSG_name__', '__MSG_description__', 'en']);
  // What pages call their fields is in regular expressions, not in quotes.
  for (const file of ['content.js', 'background.js', 'policy.js', 'manifest.json']) {
    assert.doesNotMatch(read(`../extension/${file}`), /(['"`])(?:(?!\1).)*[\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Han}](?:(?!\1).)*\1/u, file);
  }
  assert.ok(Object.values(messages('en')).every(({ message }) => /^[ -~]+$/.test(message)), 'English in the English file');
});

// The host can tell the owner that Chrome still runs older files only if other files have another version.
test('the version is the one of these files', () => {
  const folder = new URL('../extension/', import.meta.url);
  const hash = createHash('sha256');
  const files = readdirSync(folder, { recursive: true, withFileTypes: true }).filter((f) => f.isFile() && f.name !== '.DS_Store')
    .map((f) => relative(fileURLToPath(folder), join(f.parentPath, f.name)));
  for (const name of files.sort()) hash.update(`${name}\0`).update(readFileSync(new URL(name, folder))).update('\0');
  assert.equal(read('../extension-version.txt').trim(), `${manifest.version} ${hash.digest('hex')}`,
    'the extension changed: raise the version in manifest.json and Host.swift, then write this line to extension-version.txt');
});

test('unknown requests are refused', () => {
  for (const message of [null, undefined, {}, { op: 'fill' }, { op: 'list', kind: 'otp' }, { op: 'fill', kind: 'toString' }, { op: 'fill', kind: 'all' }]) {
    assert.equal(hostRequest(message, sender(), us), null);
  }
});

test('availability never carries a username', () => {
  const ask = { op: 'available', kind: 'password' };
  assert.deepEqual(pageReply(ask, { state: 'yes', user: 'someone' }), { state: 'yes' });
  assert.deepEqual(pageReply(ask, { state: 'locked' }), { state: 'locked' });
  for (const reply of [null, {}, { state: 'maybe' }, { error: 'x' }]) assert.deepEqual(pageReply(ask, reply), { state: 'no' });
});

test('a fill reply carries only the fields of its kind', () => {
  const all = { user: 'u', password: 'p', code: '1', title: 't' };
  assert.deepEqual(pageReply({ op: 'fill', kind: 'password' }, all), { user: 'u', password: 'p' });
  assert.deepEqual(pageReply({ op: 'fill', kind: 'otp' }, all), { code: '1' });
});

test('an incomplete or failed fill releases nothing', () => {
  for (const reply of [null, {}, { user: 'u' }, { user: 'u', password: 1 }, { user: 'u', password: 'p', error: 'x' }]) {
    assert.deepEqual(pageReply({ op: 'fill', kind: 'password' }, reply), refused);
  }
});

test('only the reasons that help the owner are passed on', () => {
  for (const kind of ['password', 'otp']) {
    for (const error of ['openGluon', 'notFound', 'reload']) assert.deepEqual(pageReply({ op: 'fill', kind }, { error, code: '1', password: 'p', user: 'u' }), { error });
    for (const error of ['locked', 'toString', 1, {}]) assert.deepEqual(pageReply({ op: 'fill', kind }, { error }), refused);
  }
  assert.deepEqual(pageReply({ op: 'available', kind: 'otp' }, { state: 'openGluon', error: 'x' }), { state: 'openGluon' });
});

test('an oversized or malformed answer releases nothing', () => {
  const long = 'x'.repeat(10001);
  for (const reply of ['text', 7, [], ['u', 'p'], { user: 'u', password: long }, { user: long, password: 'p' }, Object.create({ user: 'u', password: 'p' })]) {
    assert.deepEqual(pageReply({ op: 'fill', kind: 'password' }, reply), refused);
  }
  for (const code of ['', 'abc', '12 34 56', '123456\n', '１２３４５６', 123456, null]) assert.deepEqual(pageReply({ op: 'fill', kind: 'otp' }, { code }), refused);
});
