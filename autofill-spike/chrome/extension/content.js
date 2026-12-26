(() => {
  let menu = null;

  const kindOf = (el) => {
    if (!(el instanceof HTMLInputElement) || el.disabled || el.readOnly) return null;
    const hint = el.autocomplete;
    if (hint.includes('one-time-code')) return 'otp';
    if (el.type === 'password' && !hint.includes('new-password')) return 'password';
    return hint.includes('username') ? 'password' : null;
  };

  const close = () => { menu?.remove(); menu = null; };

  const setValue = (el, value) => {
    Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(el, value);
    el.dispatchEvent(new Event('input', { bubbles: true }));
    el.dispatchEvent(new Event('change', { bubbles: true }));
  };

  const fill = async (el, kind) => {
    const reply = await chrome.runtime.sendMessage({ type: 'fill', kind });
    if (!el.isConnected || !reply || reply.error) return;
    if (kind === 'otp') return setValue(el, reply.code);
    const fields = [...(el.form ?? document).querySelectorAll('input')];
    const user = fields.find((f) => f.autocomplete.includes('username'));
    const pass = fields.find((f) => f.type === 'password' && kindOf(f) === 'password');
    if (user) setValue(user, reply.user);
    if (pass) setValue(pass, reply.password);
  };

  const show = (el, kind, label) => {
    close();
    const box = el.getBoundingClientRect();
    menu = document.createElement('autofill-spike-menu');
    menu.style.cssText = `all:initial;position:absolute;z-index:2147483647;left:${box.left + scrollX}px;top:${box.bottom + scrollY + 2}px`;
    const root = menu.attachShadow({ mode: 'closed' }); // the page cannot reach inside
    const button = document.createElement('button');
    button.textContent = `${label}（Autofill Spike・${kind === 'otp' ? 'コード' : 'パスワード'}）`;
    button.style.cssText = 'font:14px system-ui;padding:10px 14px;border:1px solid #888;border-radius:8px;background:#fff;color:#111;cursor:pointer;box-shadow:0 4px 14px #0003';
    button.addEventListener('mousedown', (e) => e.preventDefault());
    button.addEventListener('click', (e) => {
      if (!e.isTrusted) return; // ignore clicks made by page scripts
      close();
      fill(el, kind);
    });
    root.append(button);
    document.documentElement.append(menu);
  };

  const offer = async (el) => {
    const kind = kindOf(el);
    if (!kind) return close();
    const reply = await chrome.runtime.sendMessage({ type: 'candidates', kind });
    if (reply?.label && document.activeElement === el) show(el, kind, reply.label);
  };

  document.addEventListener('focusin', (e) => offer(e.target));
  document.addEventListener('focusout', close);
  document.addEventListener('keydown', (e) => { if (e.key === 'Escape') close(); });
  if (document.activeElement) offer(document.activeElement);
})();
