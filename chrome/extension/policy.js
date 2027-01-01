const LOOPBACK = ['localhost', '127.0.0.1', '[::1]'];
const ANSWER = { password: ['user', 'password'], otp: ['code'] };
// Of these an item has only some. As in form.rs of vault-use.
const PARTS = {
  card: ['cc-number', 'cc-name', 'cc-exp-month', 'cc-exp-year', 'cc-csc'],
  address: ['name', 'given-name', 'family-name', 'name-kana', 'given-name-kana', 'family-name-kana', 'organization', 'postal-code', 'address-level1', 'address-level2',
    'address-line1', 'address-line2', 'country', 'tel', 'email'],
};
const TEXT_MAX = 10000;
// Of what we and the app say to each other, as in PageRequest.swift, where it says when to raise it. The app may be older or
// newer than this extension. It answers `reload` if we are the older one, and `update` if it is.
const TALK = '7';
// Milliseconds. For what asks the owner a little more than the host takes to give up.
export const LIMIT = { available: 10_000, made: 10_000, fill: 140_000, save: 140_000, search: 310_000 };
// As in Filling.swift. Both together fit into one message to the host.
const NAME_MAX = 256;
const PASSWORD_MAX = 512;

// Only the browser's own description of the sender counts, never what a message says about its site. That a frame is in a
// page of another site is known here only from content.js in that frame. Which page that is, the page's own sender tells.
export function trustedOrigin(sender, extensionId) {
  if (sender?.id !== extensionId || !sender.tab || !(sender.frameId >= 0)) return null;
  if (sender.documentLifecycle !== 'active' || !URL.canParse(sender.origin)) return null;
  const { protocol, hostname, origin } = new URL(sender.origin);
  const allowed = protocol === 'https:' || (protocol === 'http:' && LOOPBACK.includes(hostname));
  return allowed && origin === sender.origin ? origin : null;
}

// `outer`: the site of the page that holds this frame, if it is another one. The owner is told both.
export function hostRequest(message, sender, extensionId, outer = null) {
  const origin = trustedOrigin(sender, extensionId);
  const { op, kind } = message ?? {};
  if (!origin || !['available', 'fill', 'search'].includes(op) || !(Object.hasOwn(ANSWER, kind) || Object.hasOwn(PARTS, kind))) return null;
  return { op, origin, kind, ...outer && { outer }, talk: TALK };
}

// Where there is nothing to fill in, the owner can still search and copy.
export const searchAlone = { op: 'search', origin: '', kind: 'none', talk: TALK };

// What the owner typed, with the site of the page where it was. The password is empty where a page asks for the name alone.
export function typedAt(message, sender, extensionId) {
  const origin = trustedOrigin(sender, extensionId);
  const { user, password } = message ?? {};
  const fits = (text, most) => typeof text === 'string' && text.length <= most && !/\p{Cc}/u.test(text);
  return origin && fits(user, NAME_MAX) && fits(password, PASSWORD_MAX) && (user || password) ? { origin, user, password } : null;
}

export const saveRequest = ({ origin, user, password }) => ({ op: 'save', origin, user, password, talk: TALK });

// One that we made, in case it is never saved. Gluon asks nobody, and tells nothing but whether it has it.
export const madeRequest = ({ origin, user, password }) => ({ op: 'made', origin, user, password, talk: TALK });

// Passes on only the expected fields, so nothing else the host says can reach a page.
export function pageReply({ op, kind }, reply) {
  if (op === 'available') return { state: ['yes', 'locked', 'openGluon', 'reload', 'update'].includes(reply?.state) ? reply.state : reply?.state === 'no' ? 'no' : 'none' }; // none: Gluon cannot be asked
  if (['openGluon', 'notFound', 'reload', 'update'].includes(reply?.error)) return { error: reply.error };
  if (op === 'save') return reply?.saved === 'yes' ? { saved: 'yes' } : { error: 'refused' };
  if (op === 'search' && reply?.nothing === 'yes') return { nothing: 'yes' }; // copied, or closed again
  const fits = (key) => Object.hasOwn(reply, key) && typeof reply[key] === 'string' && reply[key].length <= TEXT_MAX;
  if (reply && !reply.error && Object.hasOwn(PARTS, kind)) {
    const given = PARTS[kind].filter(fits);
    return given.length ? Object.fromEntries(given.map((key) => [key, reply[key]])) : { error: 'refused' };
  }
  const keys = ANSWER[kind];
  if (!reply || reply.error || !keys?.every(fits) || (kind === 'otp' && !/^[0-9]+$/.test(reply.code))) return { error: 'refused' };
  return Object.fromEntries(keys.map((key) => [key, reply[key]]));
}
