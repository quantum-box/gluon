const LOOPBACK = ['localhost', '127.0.0.1', '[::1]'];
const ANSWER = { password: ['user', 'password'], otp: ['code'] };
const TEXT_MAX = 10000;
// Milliseconds. For a fill a little more than the host takes to give up.
export const LIMIT = { available: 10_000, fill: 140_000 };

// Only the browser's own description of the sender counts, never what a message says about its site. In a
// frame, content.js runs only if everything around it is the same site; here that cannot be seen.
export function trustedOrigin(sender, extensionId) {
  if (sender?.id !== extensionId || !sender.tab || !(sender.frameId >= 0)) return null;
  if (sender.documentLifecycle !== 'active' || !URL.canParse(sender.origin)) return null;
  const { protocol, hostname, origin } = new URL(sender.origin);
  const allowed = protocol === 'https:' || (protocol === 'http:' && LOOPBACK.includes(hostname));
  return allowed && origin === sender.origin ? origin : null;
}

// The host is always of the app that is installed now. Chrome may still run an older one of us.
export function hostRequest(message, sender, { id: extensionId, version }) {
  const origin = trustedOrigin(sender, extensionId);
  const { op, kind } = message ?? {};
  if (!origin || !['available', 'fill'].includes(op) || !Object.hasOwn(ANSWER, kind)) return null;
  return { op, origin, kind, version };
}

// Passes on only the expected fields, so nothing else the host says can reach a page.
export function pageReply({ op, kind }, reply) {
  if (op === 'available') return { state: ['yes', 'locked', 'openGluon', 'reload'].includes(reply?.state) ? reply.state : 'no' };
  if (['openGluon', 'notFound', 'reload'].includes(reply?.error)) return { error: reply.error };
  const keys = ANSWER[kind];
  const fits = (key) => Object.hasOwn(reply, key) && typeof reply[key] === 'string' && reply[key].length <= TEXT_MAX;
  if (!reply || reply.error || !keys.every(fits) || (kind === 'otp' && !/^[0-9]+$/.test(reply.code))) return { error: 'refused' };
  return Object.fromEntries(keys.map((key) => [key, reply[key]]));
}
