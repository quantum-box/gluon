// The service worker alone, with a browser and a clock that the test controls.
import { beforeEach, mock, test } from 'node:test';
import assert from 'node:assert/strict';

const event = () => { const all = []; return { addListener: (f) => all.push(f), fire: (...a) => all.forEach((f) => f(...a)) }; };
const makePort = (sender) => ({
  sender, sent: [], closed: 0, onMessage: event(), onDisconnect: event(),
  postMessage(m) { this.sent.push(m); }, disconnect() { this.closed++; },
});
const id = 'a'.repeat(32);
let hosts;
globalThis.chrome = { runtime: { id, onConnect: event(), connectNative: (name) => { hosts.push({ name, ...makePort() }); return hosts.at(-1); } } };
mock.timers.enable({ apis: ['setTimeout'] });
await import('../extension/background.js');

const connect = (change) => {
  const page = makePort({ id, tab: { id: 1 }, frameId: 0, documentLifecycle: 'active', origin: 'https://example.com', ...change });
  chrome.runtime.onConnect.fire(page);
  return page;
};
const fill = { op: 'fill', kind: 'password' };
const secret = { user: 'u', password: 'dummy' };
beforeEach(() => { hosts = []; });

test('one question goes to the host and one answer comes back', () => {
  const page = connect();
  page.onMessage.fire({ ...fill, origin: 'https://bank.example' });
  assert.equal(hosts[0].name, 'com.quantum_box.gluon_dev');
  assert.deepEqual(hosts[0].sent, [{ ...fill, origin: 'https://example.com' }]);
  page.onMessage.fire(fill);
  hosts[0].onMessage.fire(secret);
  hosts[0].onMessage.fire({ ...secret, password: 'second' });
  page.onMessage.fire(fill);
  assert.deepEqual(page.sent, [secret]);
  assert.deepEqual([hosts.length, hosts[0].closed], [1, 1]);
});

test('a frame starts no host', () => {
  const page = connect({ frameId: 2 });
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
