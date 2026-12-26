import { allowedOrigin, KINDS } from './policy.js';

const HOST = 'com.quantum_box.autofill_spike';

chrome.runtime.onMessage.addListener((message, sender, respond) => {
  const origin = allowedOrigin(sender, chrome.runtime.id);
  if (!origin || !KINDS.includes(message?.kind)) {
    respond({ error: 'denied' });
    return;
  }
  if (message.type === 'candidates') {
    respond({ label: 'spike-user' });
    return;
  }
  if (message.type !== 'fill') {
    respond({ error: 'denied' });
    return;
  }
  chrome.runtime.sendNativeMessage(HOST, { origin, kind: message.kind })
    .then((reply) => respond(reply), () => respond({ error: 'host-unavailable' }));
  return true;
});
