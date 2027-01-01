import { connectHost, senderOf } from './host.js';
import { hostRequest, LIMIT, madeRequest, pageReply, saveRequest, searchAlone, trustedOrigin, typedAt } from './policy.js';

const FRESH = 3000; // milliseconds that an answer to `available` counts
const LOOKING = 4; // hosts that may look for items at a time for one tab
const looks = new Set();

// Starts the host for one question. `done` gets one answer, unless the returned function was called before.
const askHost = (request, done) => {
  let over = false;
  const host = connectHost();
  const stop = () => {
    over = true;
    clearTimeout(timer);
    host.disconnect();
  };
  const end = (reply) => {
    if (over) return;
    stop();
    done(pageReply(request, reply));
  };
  const timer = setTimeout(() => end(null), LIMIT[request.op]);
  host.onMessage.addListener(end);
  host.onDisconnect.addListener(() => {
    void chrome.runtime.lastError; // no host, or it ended without an answer; read, or Chrome would log it
    end(null);
  });
  host.postMessage(request);
  return stop;
};

// Every frame and every reload is a new document and may ask, without the owner. So the limit is here, where
// all of them share it: they get the same answer for a while.
const look = (request, tab, done) => {
  const mine = [...looks].filter((l) => l.tab === tab);
  const same = mine.find((l) => l.origin === request.origin && l.kind === request.kind);
  if (same) return same.reply ? done(same.reply) : same.waiting.push(done);
  if (mine.filter((l) => !l.reply).length >= LOOKING) return done(pageReply(request, null));
  const l = { tab, origin: request.origin, kind: request.kind, waiting: [done] };
  looks.add(l);
  askHost(request, (reply) => {
    l.reply = reply;
    setTimeout(() => looks.delete(l), FRESH);
    for (const tell of l.waiting) tell(reply);
  });
};
// A fill may have opened the vault.
const forget = (tab) => { for (const l of looks) if (l.tab === tab && l.reply) looks.delete(l); };

// What was typed, until the owner has answered whether to save it: mostly the page is another one by then. Only in
// memory, one for each tab, and not for long. The page in the tab is asked again and again to offer it, because
// nothing tells us that there is a new one without a permission for it. That also keeps this worker running.
const KEPT = 60_000;
const KEPT_IF_MADE = 300_000; // nobody knows a password that we made
const NAME_KEPT = 300_000;
const AGAIN = 1000;
const kept = new Map();
const names = new Map(); // from a page that asked for the name alone

const drop = (tab) => { clearTimeout(kept.get(tab)?.timer); kept.delete(tab); };
const keep = (typed, tab, made) => {
  if (!typed.password) {
    names.set(tab, typed);
    setTimeout(() => { if (names.get(tab) === typed) names.delete(tab); }, NAME_KEPT);
    return;
  }
  const name = names.get(tab);
  if (made && kept.get(tab)?.password !== typed.password) askHost(madeRequest(typed), () => {});
  drop(tab);
  const user = typed.user || (name?.origin === typed.origin ? name.user : '');
  const k = { ...typed, user, until: Date.now() + (made ? KEPT_IF_MADE : KEPT), made, saving: false };
  const offer = () => {
    if (Date.now() >= k.until) return drop(tab);
    k.timer = setTimeout(offer, AGAIN);
    // Fails where our script does not run. Nothing of what was typed is said.
    if (!k.saving) chrome.tabs.sendMessage(tab, { op: 'offer' }, { frameId: 0 })?.catch(() => {});
  };
  k.timer = setTimeout(offer, AGAIN);
  kept.set(tab, k);
};

// Sites where the owner wants no button to come up by itself. Only here, where no page can read them.
const quiet = new Set();
const store = chrome.storage?.local; // not in Safari
let reading = store && (async () => {
  try {
    await store.setAccessLevel({ accessLevel: 'TRUSTED_CONTEXTS' });
    for (const origin of (await store.get('quiet')).quiet ?? []) quiet.add(origin);
  } catch (e) { console.warn(e); } // then the buttons come up, as without it
  reading = null;
})();
const whenRead = (act) => { if (reading) reading.then(act); else act(); };
const toggle = async (origin) => {
  if (!quiet.delete(origin)) quiet.add(origin);
  await store.set({ quiet: [...quiet] });
  return { quiet: quiet.has(origin) ? 'yes' : 'no' };
};

// What the owner pressed in Chrome itself. The page in the tab has to do it, because it alone says which site it is and
// what it asks for. But it may do so only right after the press: a page must never open the search on its own.
const PRESSED = 1000;
const presses = new Map();
const press = (tab, op) => new Promise((resolve) => {
  const p = { op };
  presses.set(tab, p);
  setTimeout(() => { if (presses.get(tab) === p) presses.delete(tab); resolve(false); }, PRESSED);
  chrome.tabs.sendMessage(tab, { op }, { frameId: 0 }).then((taken) => resolve(taken === true), () => resolve(false));
});
const pressed = (sender, op) => trustedOrigin(sender, chrome.runtime.id) !== null && sender.frameId === 0
  && presses.get(sender.tab.id)?.op === op && presses.delete(sender.tab.id);
// Beside the button in the toolbar, for where no page of ours can say it.
const tell = (tab, error) => {
  const text = { reload: 'reload', update: 'update', openGluon: 'openGluon' }[error] ?? 'noApp';
  // Fails if the tab has gone.
  chrome.action.setBadgeText({ tabId: tab, text: error ? '!' : '' }).catch(() => {});
  chrome.action.setTitle({ tabId: tab, title: chrome.i18n.getMessage(error ? text : 'search') }).catch(() => {});
};
chrome.action?.onClicked.addListener(async ({ id: tab }) => {
  tell(tab, null);
  if (!await press(tab, 'search')) askHost(searchAlone, ({ error }) => { if (error) tell(tab, error); });
});
chrome.contextMenus?.onClicked.addListener(({ menuItemId }, tab) => { if (menuItemId === 'quiet') press(tab.id, 'quiet'); });
if (chrome.contextMenus) {
  chrome.runtime.onInstalled.addListener(async () => {
    await chrome.contextMenus.removeAll(); // it may be there from before an update
    chrome.contextMenus.create({ id: 'quiet', contexts: ['action'], title: chrome.i18n.getMessage('quietOrNot') });
  });
}

// One question for each connection. The connection ends with the page's document, and the host of a fill with
// it, so the owner is not left with a question for a page that has gone.
chrome.runtime.onConnect.addListener((page) => {
  let asked = false;
  let gone = false;
  let stop = null;
  page.onDisconnect.addListener(() => { gone = true; stop?.(); });
  const answer = (reply) => { stop = null; if (!gone) page.postMessage(reply); };
  const take = (message) => {
    const sender = senderOf(page.sender);
    if (message?.op === 'keep') {
      const typed = typedAt(message, sender, chrome.runtime.id);
      const made = message.made === true;
      if (typed && (made || !quiet.has(typed.origin))) keep(typed, sender.tab.id, made);
      return answer({});
    }
    if (gone) return;
    if (message?.op === 'quiet') {
      if (!pressed(sender, 'quiet')) return answer({ error: 'refused' });
      toggle(sender.origin).then(answer, () => answer({ error: 'refused' }));
      return;
    }
    if (['save', 'drop'].includes(message?.op)) {
      const k = trustedOrigin(sender, chrome.runtime.id) && sender.frameId === 0 ? kept.get(sender.tab.id) : null;
      if (!k || k.saving) return answer({ error: 'refused' });
      if (message.op === 'drop') { drop(sender.tab.id); return answer({}); }
      k.saving = true;
      const cancel = askHost(saveRequest(k), (reply) => {
        k.saving = false;
        forget(sender.tab.id);
        // Offered once more where the owner can do something about it first, or may not know the password.
        const again = !reply.saved && (k.made || ['openGluon', 'reload', 'update'].includes(reply.error));
        if (!again && kept.get(sender.tab.id) === k) drop(sender.tab.id);
        answer(reply);
      });
      stop = () => { k.saving = false; cancel(); }; // the page has gone: the next one offers it again
      return;
    }
    const request = hostRequest(message, sender, chrome.runtime.id);
    if (!request || request.op === 'search' && !pressed(sender, 'search')) return answer({ error: 'refused' });
    const tab = sender.tab.id;
    if (request.op === 'available') {
      // Unless the owner called for it.
      return quiet.has(request.origin) && message.called !== true ? answer({ state: 'none' }) : look(request, tab, answer);
    }
    stop = askHost(request, (reply) => { forget(tab); answer(reply); });
  };
  page.onMessage.addListener((message) => {
    if (asked || gone) return;
    asked = true;
    whenRead(() => take(message));
  });
});
