// The browser-supplied sender is the only trusted source for the site.
// Nothing the page or content script claims about its own origin is used.
export const ALLOWED_ORIGINS = ['http://localhost:8765'];
export const KINDS = ['password', 'otp'];

export function allowedOrigin(sender, extensionId) {
  if (!sender || sender.id !== extensionId) return null;
  if (sender.frameId !== 0 || !sender.tab) return null; // top frame only
  if (sender.documentLifecycle && sender.documentLifecycle !== 'active') return null;
  return ALLOWED_ORIGINS.includes(sender.origin) ? sender.origin : null;
}
