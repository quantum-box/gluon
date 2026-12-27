import { hostRequest, LIMIT, pageReply } from './policy.js';

const HOST = 'com.quantum_box.gluon_dev';

// One question for each connection. The connection ends with the page's document, and the host with it,
// so the owner is not left with a question for a page that has gone.
chrome.runtime.onConnect.addListener((page) => {
  let host = null;
  let timer;
  let over = false;
  const end = (reply) => {
    if (over) return;
    over = true;
    clearTimeout(timer);
    host?.disconnect();
    if (reply) page.postMessage(reply);
  };
  page.onDisconnect.addListener(() => end(null));
  page.onMessage.addListener((message) => {
    if (host || over) return;
    const request = hostRequest(message, page.sender, chrome.runtime.id);
    if (!request) return end({ error: 'refused' });
    host = chrome.runtime.connectNative(HOST);
    host.onMessage.addListener((reply) => end(pageReply(request, reply)));
    host.onDisconnect.addListener(() => {
      void chrome.runtime.lastError; // no host, or it ended without an answer; read, or Chrome would log it
      end(pageReply(request, null));
    });
    timer = setTimeout(() => end(pageReply(request, null)), LIMIT[request.op]);
    host.postMessage(request);
  });
});
