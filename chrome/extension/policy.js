const LOOPBACK = ['localhost', '127.0.0.1', '[::1]'];
const ANSWER = { password: ['user', 'password'], otp: ['code'] };

// Only the browser's own description of the sender counts, never what a message says about its site.
export function trustedOrigin(sender, extensionId) {
  if (sender?.id !== extensionId || !sender.tab || sender.frameId !== 0) return null;
  if (sender.documentLifecycle !== 'active' || !URL.canParse(sender.origin)) return null;
  const { protocol, hostname, origin } = new URL(sender.origin);
  const allowed = protocol === 'https:' || (protocol === 'http:' && LOOPBACK.includes(hostname));
  return allowed && origin === sender.origin ? origin : null;
}

export function hostRequest(message, sender, extensionId) {
  const origin = trustedOrigin(sender, extensionId);
  const { op, kind } = message ?? {};
  if (!origin || !['available', 'fill'].includes(op) || !Object.hasOwn(ANSWER, kind)) return null;
  return { op, origin, kind };
}

// Passes on only the expected fields, so nothing else the host says can reach a page.
export function pageReply({ op, kind }, reply) {
  if (op === 'available') return { state: ['yes', 'locked'].includes(reply?.state) ? reply.state : 'no' };
  const keys = ANSWER[kind];
  if (reply?.error || !keys.every((key) => typeof reply?.[key] === 'string')) return { error: 'refused' };
  return Object.fromEntries(keys.map((key) => [key, reply[key]]));
}
