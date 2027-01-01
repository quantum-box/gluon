// The service worker alone, with a browser and a clock that the test controls.
import { beforeEach, mock, test } from 'node:test';
import assert from 'node:assert/strict';

const event = () => { const all = []; return { addListener: (f) => all.push(f), fire: (...a) => all.forEach((f) => f(...a)) }; };
const makePort = (sender) => ({
  sender, sent: [], closed: 0, onMessage: event(), onDisconnect: event(),
  postMessage(m) { this.sent.push(m); }, disconnect() { this.closed++; },
});
const id = 'a'.repeat(32);
let hosts, offers, shown, page, tab = 0;
const stored = {};
const actions = event(), menus = event();
globalThis.chrome = { runtime: { id, onConnect: event(), connectNative: (name) => { hosts.push({ name, ...makePort() }); return hosts.at(-1); } }, tabs: { sendMessage: async (...a) => { offers.push(a); return page?.(...a); } },
  action: { onClicked: actions, setBadgeText: async ({ text }) => { shown.push(text); }, setTitle: async ({ title }) => { shown.push(title); } },
  contextMenus: { onClicked: menus }, i18n: { getMessage: (name) => name },
  storage: { local: { setAccessLevel: async ({ accessLevel }) => { stored.level = accessLevel; }, get: async () => ({ quiet: ['https://quiet.example'] }), set: async (all) => { Object.assign(stored, all); } } } };
chrome.runtime.onInstalled = event();
mock.timers.enable({ apis: ['setTimeout', 'Date'] });
await import('../extension/background.js');
const soon = () => new Promise((resolve) => { setImmediate(resolve); });
await soon(); // it has read what is stored

const connect = (change) => {
  const port = makePort({ id, tab: { id: tab }, frameId: 0, documentLifecycle: 'active', origin: 'https://example.com', ...change });
  chrome.runtime.onConnect.fire(port);
  return port;
};
const fill = { op: 'fill', kind: 'password' };
const available = { op: 'available', kind: 'password' };
const secret = { user: 'u', password: 'dummy' };
beforeEach(() => { mock.timers.tick(400_000); hosts = []; offers = []; shown = []; page = null; tab++; });

test('one question goes to the host and one answer comes back', () => {
  const page = connect();
  page.onMessage.fire({ ...fill, origin: 'https://bank.example' });
  assert.equal(hosts[0].name, 'com.quantum_box.gluon_dev');
  assert.deepEqual(hosts[0].sent, [{ ...fill, origin: 'https://example.com', talk: '7' }]);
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

for (const [op, limit, reply] of [['fill', 140_000, { error: 'refused' }], ['available', 10_000, { state: 'none' }]]) {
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
  assert.deepEqual(pages[9].sent, [{ state: 'none' }]);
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

const typed = { op: 'keep', user: 'me', password: 'typed' };
const save = { op: 'save' };

test('what was typed is offered to the page in the tab every second, without saying what it is, and for a minute', () => {
  assert.deepEqual(ask(typed).sent, [{}]);
  assert.deepEqual([hosts.length, offers.length], [0, 0]);
  for (let i = 0; i < 3; i++) mock.timers.tick(1000);
  assert.deepEqual(offers, Array(3).fill([tab, { op: 'offer' }, { frameId: 0 }]));
  for (let i = 0; i < 100; i++) mock.timers.tick(1000);
  assert.equal(offers.length, 59);
  assert.deepEqual([ask(save).sent, hosts.length], [[{ error: 'refused' }], 0]);
});

test('it is saved for the site where it was typed, whatever page the tab shows then', () => {
  ask(typed);
  const page = ask({ ...save, password: 'another', origin: 'https://bank.example' }, { origin: 'https://next.example' });
  assert.deepEqual(hosts[0].sent, [{ op: 'save', origin: 'https://example.com', user: 'me', password: 'typed', talk: '7' }]);
  mock.timers.tick(1000);
  assert.equal(offers.length, 0, 'not while the owner is asked');
  assert.deepEqual(ask(save).sent, [{ error: 'refused' }], 'nor twice');
  hosts[0].onMessage.fire({ saved: 'yes' });
  assert.deepEqual(page.sent, [{ saved: 'yes' }]);
  mock.timers.tick(5000);
  assert.deepEqual([ask(save).sent, hosts.length, offers.length], [[{ error: 'refused' }], 1, 0]);
});

test('only the outer page of the same tab can save it or let it go', () => {
  ask(typed);
  for (const change of [{ tab: { id: -tab } }, { frameId: 2 }, { origin: 'http://next.example' }]) {
    for (const op of ['save', 'drop']) assert.deepEqual(ask({ op }, change).sent, [{ error: 'refused' }]);
  }
  assert.equal(hosts.length, 0);
  assert.deepEqual(ask({ op: 'drop' }).sent, [{}]);
  mock.timers.tick(2000);
  assert.equal(offers.length, 0);
});

test('a page that leaves during the question takes it back, and the next one is offered it again', () => {
  ask(typed);
  ask(save).onDisconnect.fire();
  assert.equal(hosts[0].closed, 1);
  mock.timers.tick(1000);
  assert.equal(offers.length, 1);
});

test('a no is final, except where the owner can do something first, or where nobody knows the password', () => {
  for (const [message, reply, again] of [[typed, { error: 'refused' }, 0], [typed, { error: 'openGluon' }, 1], [{ ...typed, made: true }, { error: 'refused' }, 1], [{ ...typed, made: true }, { saved: 'yes' }, 0]]) {
    tab++;
    offers = [];
    ask(message);
    ask(save);
    hosts.at(-1).onMessage.fire(reply);
    mock.timers.tick(1000);
    assert.equal(offers.length, again);
    ask({ op: 'drop' });
  }
});

test('a name from the page before goes with the password, on the same site only', () => {
  const name = { op: 'keep', user: 'first', password: '' };
  ask(name);
  mock.timers.tick(1000);
  assert.equal(offers.length, 0, 'a name alone is not offered');
  ask({ ...typed, user: '' });
  ask(save);
  assert.equal(hosts[0].sent[0].user, 'first');
  hosts[0].onMessage.fire({ saved: 'yes' });
  ask({ ...typed, user: '' }, { origin: 'https://other.example' });
  ask(save);
  assert.equal(hosts[1].sent[0].user, '');
});

// As Chrome does it, and as the page then does.
const searches = { op: 'search', kind: 'password' };
const pressed = async (event, ...a) => { event.fire(...a); await soon(); };

test('the button in the toolbar has the page ask, once and at once', async () => {
  assert.deepEqual(ask(searches).sent, [{ error: 'refused' }], 'never by itself');
  let asking;
  page = (_, { op }) => { asking = ask({ op, kind: 'password' }); return true; };
  await pressed(actions, { id: tab });
  assert.deepEqual(offers, [[tab, { op: 'search' }, { frameId: 0 }]]);
  assert.deepEqual(hosts.map((h) => h.sent), [[{ ...searches, origin: 'https://example.com', talk: '7' }]]);
  assert.deepEqual(ask(searches).sent, [{ error: 'refused' }], 'one press, one search');
  hosts[0].onMessage.fire({ ...secret, title: 't' });
  assert.deepEqual(asking.sent, [secret]);
  assert.deepEqual(shown, ['', 'search']);
});

test('a press counts for the outer page of its tab, and not for long', async () => {
  page = () => true;
  await pressed(actions, { id: tab });
  for (const change of [{ tab: { id: -tab } }, { frameId: 2 }, { origin: 'http://example.com' }]) assert.deepEqual(ask(searches, change).sent, [{ error: 'refused' }]);
  assert.deepEqual(ask({ op: 'quiet' }).sent, [{ error: 'refused' }], 'nor for something else');
  mock.timers.tick(1000);
  assert.deepEqual([ask(searches).sent, hosts.length], [[{ error: 'refused' }], 0]);
});

test('where the page takes nothing, the search opens without a page', async () => {
  for (const answer of [() => false, () => undefined, () => { throw new Error('no script there'); }]) {
    page = answer;
    hosts = [];
    await pressed(actions, { id: tab });
    assert.deepEqual(hosts.map((h) => h.sent), [[{ op: 'search', origin: '', kind: 'none', talk: '7' }]]);
    hosts[0].onMessage.fire({ nothing: 'yes' });
  }
  hosts = [];
  page = () => new Promise(() => {}); // a page that hangs
  await pressed(actions, { id: tab });
  assert.equal(hosts.length, 0);
  mock.timers.tick(1000);
  await soon();
  assert.equal(hosts.length, 1);
});

test('what went wrong without a page is said at the button', async () => {
  for (const [end, said] of [[(h) => h.onDisconnect.fire(), 'noApp'], [(h) => h.onMessage.fire({ error: 'reload' }), 'reload'], [(h) => h.onMessage.fire({ error: 'toString' }), 'noApp']]) {
    await pressed(actions, { id: tab });
    shown = [];
    end(hosts.at(-1));
    assert.deepEqual(shown, ['!', said]);
  }
});

test('on a site that the owner made quiet nothing comes up by itself', async () => {
  assert.equal(stored.level, 'TRUSTED_CONTEXTS');
  const there = { origin: 'https://quiet.example' };
  assert.deepEqual([ask(available, there).sent, hosts.length], [[{ state: 'none' }], 0]);
  assert.deepEqual([ask({ ...available, around: there.origin }, service).sent, hosts.length], [[{ state: 'none' }], 0], 'nor in a frame there');
  ask(typed, there);
  mock.timers.tick(3000);
  assert.equal(offers.length, 0);
  ask({ ...available, called: true }, there);
  assert.equal(hosts.length, 1, 'but it does when it is called');
  ask({ ...typed, made: true }, there);
  mock.timers.tick(1000);
  assert.equal(offers.length, 1, 'and nobody else knows a password that we made');
  ask({ op: 'drop' }, there);

  page = () => true;
  await pressed(menus, { menuItemId: 'quiet' }, { id: tab });
  const off = ask({ op: 'quiet' }, there);
  await soon();
  assert.deepEqual([off.sent, stored.quiet], [[{ quiet: 'no' }], []]);
  await pressed(menus, { menuItemId: 'quiet' }, { id: tab });
  const on = ask({ op: 'quiet', origin: 'https://bank.example' });
  await soon();
  assert.deepEqual([on.sent, stored.quiet], [[{ quiet: 'yes' }], ['https://example.com']]);
  await pressed(menus, { menuItemId: 'quiet' }, { id: tab });
  ask({ op: 'quiet' });
  await soon();
});

test('a password that we made goes to Gluon at once, in case it is never saved', () => {
  ask(typed);
  assert.equal(hosts.length, 0, 'what the owner typed waits for a yes');
  const other = { ...typed, password: 'made here', made: true };
  ask(other);
  ask(other); // as with every button of the page
  assert.deepEqual(hosts.map((h) => h.sent), [[{ op: 'made', origin: 'https://example.com', user: 'me', password: 'made here', talk: '7' }]]);
  ask(save);
  assert.equal(hosts.at(-1).sent[0].op, 'save', 'and it is offered all the same');
});

// A frame of a payment service at pay.example, in the page of example.com.
const around = 'https://example.com';
const service = { frameId: 3, origin: 'https://pay.example' };
const lend = { op: 'lend', kind: 'card', text: 'fillCard', button: true, box: [1, 2, 30, 20] };
const card = { 'cc-number': '4111111111111111', 'cc-csc': '123' };
const cardIn = (change = {}) => ask({ op: 'fill', kind: 'card', around }, { ...service, ...change });
const told = (op) => offers.filter(([, m]) => m.op === op);

test('a frame of another site is filled only after a press in the page around it, which is named to the owner', () => {
  assert.deepEqual([cardIn().sent, hosts.length], [[{ error: 'refused' }], 0], 'never by itself');
  const frame = ask(lend, service);
  const [[to, { id, ...message }, options]] = told('lend');
  assert.deepEqual([to, message, options], [tab, { op: 'lend', text: 'fillCard', button: true, box: [1, 2, 30, 20] }, { frameId: 0 }]);
  for (const change of [{ frameId: 2 }, { tab: { id: -tab } }, { origin: 'http://example.com' }]) assert.deepEqual(ask({ op: 'lent', id }, change).sent, [{ error: 'refused' }]);
  assert.deepEqual(ask({ op: 'lent', id: 'x' }).sent, [{ error: 'refused' }]);
  assert.deepEqual([cardIn().sent, frame.sent], [[{ error: 'refused' }], []]);

  assert.deepEqual(ask({ op: 'lent', id }, { origin: 'https://shop.example' }).sent, [{}]);
  assert.deepEqual(frame.sent, [{ op: 'pressed' }]);
  const asking = cardIn();
  assert.deepEqual(hosts[0].sent, [{ op: 'fill', origin: 'https://pay.example', kind: 'card', outer: 'https://shop.example', talk: '7' }], 'the page is the one that the browser names');
  assert.deepEqual(cardIn().sent, [{ error: 'refused' }], 'one press, one question');
  hosts[0].onMessage.fire({ ...card, title: 't' });
  assert.deepEqual(asking.sent, [card]);
});

test('a press counts for the frame, the site and the kind that it was for, and not for long', () => {
  for (const [change, message] of [[{ frameId: 4 }, {}], [{ origin: 'https://other.example' }, {}], [{ frameId: 0 }, {}], [{}, { kind: 'password' }], [{}, { op: 'search' }], [{}, { op: 'later' }]]) {
    offers = [];
    ask(lend, service);
    ask({ op: 'lent', id: told('lend')[0][1].id });
    if (message.op === 'later') mock.timers.tick(1000);
    const got = ask({ op: 'fill', kind: 'card', around, ...message.op === 'later' ? {} : message }, { ...service, ...change });
    assert.deepEqual([got.sent, hosts.length], [[{ error: 'refused' }], 0]);
  }
});

test('the page around is told where the field goes, and when it has gone', () => {
  const frame = ask(lend, service);
  const { id } = told('lend')[0][1];
  frame.onMessage.fire({ op: 'move', box: [5, 6, 30, 20] });
  frame.onMessage.fire({ op: 'move', box: [5, 6, 30, 'x'] });
  frame.onMessage.fire({ op: 'press' });
  frame.onDisconnect.fire();
  assert.deepEqual(offers.slice(1).map(([, m]) => m), [{ op: 'move', box: [5, 6, 30, 20], id }, { op: 'press', id }, { op: 'unlend', id }]);
  assert.deepEqual(ask({ op: 'lent', id }).sent, [{ error: 'refused' }]);
  offers = [];
  ask(lend);
  ask({ ...lend, box: null }, service);
  ask(lend, { ...service, origin: 'null' });
  assert.deepEqual(offers, [], 'nor does the page itself, or anything odd, get one');
});

test('the other frames of the same service get the rest of the card, once each and at once', () => {
  const pay = () => {
    offers = [];
    ask(lend, service);
    ask({ op: 'lent', id: told('lend')[0][1].id });
    cardIn();
  };
  const rest = (change, more) => ask({ op: 'rest', around, ...more }, { ...service, frameId: 5, ...change }).sent[0];
  const refused = { error: 'refused' };
  pay();
  assert.deepEqual(rest(), refused, 'not before the owner has agreed');
  hosts.at(-1).onMessage.fire({ error: 'refused' });
  assert.deepEqual([rest(), told('rest')], [refused, []], 'nor if not');
  pay();
  hosts.at(-1).onMessage.fire(card);
  assert.deepEqual(told('rest'), [[tab, { op: 'rest' }]]);
  for (const change of [{ frameId: 3 }, { frameId: 0 }, { origin: 'https://other.example' }, { tab: { id: -tab } }]) assert.deepEqual(rest(change), refused);
  assert.deepEqual(rest({}, { around: 'https://other.example' }), refused);
  assert.deepEqual([rest(), rest(), rest({ frameId: 6 })], [card, refused, card]);
  mock.timers.tick(2000);
  assert.deepEqual(rest({ frameId: 7 }), refused);
});

test('no login is shared among frames', () => {
  ask({ ...lend, kind: 'password' }, service);
  ask({ op: 'lent', id: told('lend')[0][1].id });
  ask({ op: 'fill', kind: 'password', around }, service);
  hosts[0].onMessage.fire(secret);
  assert.deepEqual(told('rest'), []);
});
