// The service worker alone, with a browser and a clock that the test controls.
import { beforeEach, mock, test } from 'node:test';
import assert from 'node:assert/strict';

const event = () => { const all = []; return { addListener: (f) => all.push(f), fire: (...a) => all.forEach((f) => f(...a)) }; };
const makePort = (sender) => ({
  sender, sent: [], closed: 0, onMessage: event(), onDisconnect: event(),
  postMessage(m) { this.sent.push(m); }, disconnect() { this.closed++; },
});
const id = 'a'.repeat(32);
let hosts, tab = 0;
globalThis.chrome = { runtime: { id, getManifest: () => ({ version: '1.2.3' }), onConnect: event(), connectNative: (name) => { hosts.push({ name, ...makePort() }); return hosts.at(-1); } } };
mock.timers.enable({ apis: ['setTimeout'] });
await import('../extension/background.js');

const connect = (change) => {
  const page = makePort({ id, tab: { id: tab }, frameId: 0, documentLifecycle: 'active', origin: 'https://example.com', ...change });
  chrome.runtime.onConnect.fire(page);
  return page;
};
const fill = { op: 'fill', kind: 'password' };
const available = { op: 'available', kind: 'password' };
const secret = { user: 'u', password: 'dummy' };
beforeEach(() => { hosts = []; tab++; });

test('one question goes to the host and one answer comes back', () => {
  const page = connect();
  page.onMessage.fire({ ...fill, origin: 'https://bank.example' });
  assert.equal(hosts[0].name, 'com.quantum_box.gluon_dev');
  assert.deepEqual(hosts[0].sent, [{ ...fill, origin: 'https://example.com', version: '1.2.3' }]);
  page.onMessage.fire(fill);
  hosts[0].onMessage.fire(secret);
  hosts[0].onMessage.fire({ ...secret, password: 'second' });
  page.onMessage.fire(fill);
  assert.deepEqual(page.sent, [secret]);
  assert.deepEqual([hosts.length, hosts[0].closed], [1, 1]);
});

test('a sandboxed frame starts no host', () => {
  const page = connect({ frameId: 2, origin: 'null' });
  page.onMessage.fire(fill);
  page.onMessage.fire(fill);
  assert.deepEqual([hosts.length, page.sent], [0, [{ error: 'refused' }]]);
});

test('a page that leaves takes the question back, and a late answer goes nowhere', () => {
  const page = connect();
  page.onMessage.fire(fill);
  page.onDisconnect.fire();
  assert.equal(hosts[0].closed, 1);
  hosts[0].onMessage.fire(secret);
  assert.deepEqual(page.sent, []);
});

for (const [op, limit, reply] of [['fill', 140_000, { error: 'refused' }], ['available', 10_000, { state: 'no' }]]) {
  test(`an answer after the time limit is not used (${op})`, () => {
    const page = connect();
    page.onMessage.fire({ op, kind: 'password' });
    mock.timers.tick(limit - 1);
    assert.deepEqual(page.sent, []);
    mock.timers.tick(1);
    assert.deepEqual([page.sent, hosts[0].closed], [[reply], 1]);
    hosts[0].onMessage.fire({ ...secret, state: 'yes' });
    assert.deepEqual(page.sent, [reply]);
  });
}

test('a host that is missing or dies counts as a refusal', () => {
  const page = connect();
  page.onMessage.fire(fill);
  hosts[0].onDisconnect.fire();
  assert.deepEqual(page.sent, [{ error: 'refused' }]);
});

// A frame is a page of its own, and so is the next page after a reload.
const ask = (message = available, change = {}) => { const page = connect(change); page.onMessage.fire(message); return page; };

test('all frames of a tab share one look for items, and its answer for a while', () => {
  const pages = Array.from({ length: 60 }, (_, i) => ask(available, { frameId: i }));
  assert.equal(hosts.length, 1);
  pages[0].onDisconnect.fire(); // the others still wait
  hosts[0].onMessage.fire({ state: 'yes', user: 'someone' });
  assert.deepEqual(pages.map((page) => page.sent.length), [0, ...Array(59).fill(1)]);
  assert.deepEqual([ask().sent, hosts.length], [[{ state: 'yes' }], 1]);
  mock.timers.tick(2999);
  assert.deepEqual([ask().sent, hosts.length], [[{ state: 'yes' }], 1]);
  mock.timers.tick(1);
  assert.deepEqual([ask().sent, hosts.length], [[], 2], 'then it is asked anew');
});

test('the answer for one tab, site or kind is not the answer for another', () => {
  ask();
  hosts[0].onMessage.fire({ state: 'yes' });
  const others = [ask(available, { tab: { id: -tab } }), ask(available, { origin: 'https://other.example' }), ask({ ...available, kind: 'otp' })];
  assert.deepEqual(others.map((page) => page.sent), [[], [], []]);
  assert.deepEqual(hosts.slice(1).map(({ sent: [r] }) => [r.origin, r.kind]),
    [['https://example.com', 'password'], ['https://other.example', 'password'], ['https://example.com', 'otp']]);
});

test('a tab that goes through many sites has only a few hosts at a time', () => {
  const pages = Array.from({ length: 10 }, (_, i) => ask(available, { origin: `https://${i}.example` }));
  assert.equal(hosts.length, 4);
  assert.deepEqual(pages.map((page) => page.sent.length), [0, 0, 0, 0, 1, 1, 1, 1, 1, 1]);
  assert.deepEqual(pages[9].sent, [{ state: 'no' }]);
  ask(available, { tab: { id: -tab } });
  assert.equal(hosts.length, 5, 'another tab has its own');
  hosts[0].onMessage.fire({ state: 'no' });
  ask(available, { origin: 'https://10.example' });
  assert.equal(hosts.length, 6, 'and one that is done makes room');
});

test('after a fill the tab is told anew, because the vault may be open now', () => {
  ask();
  hosts[0].onMessage.fire({ state: 'locked' });
  const page = ask(fill);
  hosts[1].onMessage.fire(secret);
  assert.deepEqual(page.sent, [secret]);
  assert.deepEqual([ask().sent, hosts.length], [[], 3]);
});
