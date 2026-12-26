import { hostRequest, pageReply } from './policy.js';

const HOST = 'com.quantum_box.gluon_dev';

chrome.runtime.onMessage.addListener((message, sender, respond) => {
  const request = hostRequest(message, sender, chrome.runtime.id);
  if (!request) {
    respond({ error: 'refused' });
    return;
  }
  chrome.runtime.sendNativeMessage(HOST, request)
    .then((reply) => respond(pageReply(request, reply)), () => respond(pageReply(request, null)));
  return true;
});
