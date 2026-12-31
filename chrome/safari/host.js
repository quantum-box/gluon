// Stands in the place of Chrome's host.js. Safari starts no program for us: it asks the part of our app that this
// extension comes with, whatever name is given. It answers once, and cannot be hung up on, so a question that is
// taken back is named in a second message.
export const connectHost = () => {
  const [answered, ended] = [[], []];
  const call = crypto.randomUUID();
  const send = (message) => browser.runtime.sendNativeMessage('gluon', { ...message, call });
  let waiting = false;
  const end = (all, reply) => { if (waiting) { waiting = false; for (const tell of all) tell(reply); } };
  return {
    onMessage: { addListener: (f) => answered.push(f) },
    onDisconnect: { addListener: (f) => ended.push(f) },
    postMessage: (request) => { waiting = true; send(request).then((reply) => end(answered, reply), () => end(ended)); },
    disconnect: () => { if (waiting) { waiting = false; send({ op: 'cancel' }).catch(() => {}); } },
  };
};

// Safari does not say whether the page is the one on the screen: it asks for none before it is. An older one does not
// say the origin either. content.js does not run where that would differ from the address, in a sandboxed page.
export const senderOf = ({ id = browser.runtime.id, tab, frameId, origin, url }) => ({
  id, tab, frameId, documentLifecycle: 'active', origin: origin ?? (URL.canParse(url) ? new URL(url).origin : undefined),
});
