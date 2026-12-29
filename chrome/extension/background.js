import { hostRequest, LIMIT, pageReply } from './policy.js';

const HOST = 'com.quantum_box.gluon_dev';
// Of the files that Chrome has loaded, whatever is in their folder by now.
const US = { id: chrome.runtime.id, version: chrome.runtime.getManifest().version };
const FRESH = 3000; // milliseconds that an answer to `available` counts
const LOOKING = 4; // hosts that may look for items at a time for one tab
const looks = new Set();

// Starts the host for one question. `done` gets one answer, unless the returned function was called before.
const askHost = (request, done) => {
  let over = false;
  const host = chrome.runtime.connectNative(HOST);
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

// One question for each connection. The connection ends with the page's document, and the host of a fill with
// it, so the owner is not left with a question for a page that has gone.
chrome.runtime.onConnect.addListener((page) => {
  let asked = false;
  let gone = false;
  let stop = null;
  page.onDisconnect.addListener(() => { gone = true; stop?.(); });
  page.onMessage.addListener((message) => {
    if (asked || gone) return;
    asked = true;
    const answer = (reply) => { stop = null; if (!gone) page.postMessage(reply); };
    const request = hostRequest(message, page.sender, US);
    if (!request) return answer({ error: 'refused' });
    const tab = page.sender.tab.id;
    if (request.op === 'available') return look(request, tab, answer);
    stop = askHost(request, (reply) => { forget(tab); answer(reply); });
  });
});
