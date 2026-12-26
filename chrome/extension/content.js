// Permissions: login fields can be on any https page, so this runs there, in the top frame only; no tabs, storage or scripting access.
(() => {
  const TEXT = ['text', 'email', 'tel'];
  // A form control named "action" hides form.action, so read it through the prototype.
  const actionOf = Object.getOwnPropertyDescriptor(HTMLFormElement.prototype, 'action').get;
  const asked = {};
  let hint = null;
  let busy = false;

  const kindOf = (el) => {
    if (!(el instanceof HTMLInputElement)) return null;
    const hints = el.autocomplete.split(' ');
    if (hints.includes('one-time-code') && [...TEXT, 'number', 'password'].includes(el.type)) return 'otp';
    if (el.type === 'password') return hints.some((h) => h === 'new-password' || h.startsWith('cc-')) ? null : 'password';
    return hints.includes('username') && TEXT.includes(el.type) ? 'password' : null;
  };

  const rendered = (el) => {
    const box = el.getBoundingClientRect();
    if (!el.checkVisibility({ opacityProperty: true, visibilityProperty: true })) return false;
    if (box.width < 20 || box.height < 10 || box.right + scrollX <= 0 || box.bottom + scrollY <= 0) return false;
    const top = document.elementFromPoint(box.left + box.width / 2, box.top + box.height / 2);
    return !top || top === el || top.closest('label')?.control === el; // null: scrolled out of view
  };
  const opacity = (el) => (el ? getComputedStyle(el).opacity * opacity(el.parentElement) : 1);
  const solid = (el) => {
    const alpha = /(?:^rgba.*,|\/) *([\d.]+)\)$/.exec(getComputedStyle(el).backgroundColor)?.[1] ?? 1;
    return alpha * opacity(el) >= 0.5;
  };
  const clickable = new CSSStyleSheet(); // lets a hit test find covers that let clicks through
  clickable.replaceSync('* { pointer-events: auto !important }');
  // Not IntersectionObserver's isVisible: it rejects fields with a floating label or a show-password button.
  const visible = (el) => {
    if (!rendered(el) || opacity(el) < 0.5) return false;
    const box = el.getBoundingClientRect();
    document.adoptedStyleSheets.push(clickable);
    const stack = document.elementsFromPoint(box.left + box.width / 2, box.top + box.height / 2);
    document.adoptedStyleSheets.pop();
    const depth = stack.indexOf(el);
    return depth >= 0 && !stack.slice(0, depth).some((cover) => !cover.contains(el) && solid(cover));
  };
  const editable = (el) => !el.matches(':disabled') && !el.readOnly;
  const usable = (el) => editable(el) && visible(el);

  // Requires the page's own host, stricter than the design's registrable domain, so no suffix list is bundled.
  const staysHere = (form) => {
    if (!form) return true;
    const buttons = [...document.querySelectorAll('button[formaction], input[formaction]')];
    const targets = [actionOf.call(form), ...buttons.filter((b) => b.form === form).map((b) => b.formAction)];
    return targets.every((url) => URL.parse(url)?.href.startsWith(`${location.origin}/`));
  };

  const choose = (el, kind) => {
    const target = (key, field) => field && { key, el: field, form: field.form, type: field.type };
    if (kind === 'otp') return [target('code', el)];
    const group = [...document.querySelectorAll('input')].filter((f) => f.form === el.form);
    const fields = group.filter(usable);
    const isPassword = (f) => f.type === 'password' && kindOf(f) === 'password';
    const password = isPassword(el) ? el : fields.find(isPassword);
    const marked = (f) => f.autocomplete.split(' ').includes('username');
    const unmarked = (f) => TEXT.includes(f.type) && !f.value && ['', 'on', 'off', 'email'].includes(f.autocomplete);
    const user = el !== password ? el
      : group.some(marked) ? fields.find((f) => TEXT.includes(f.type) && marked(f))
        : fields.slice(0, fields.indexOf(el)).findLast(unmarked);
    return [target('user', user), target('password', password)].filter(Boolean);
  };
  const unchanged = ({ el, form, type }) =>
    el.isConnected && el.ownerDocument === document && el.form === form && el.type === type
    && usable(el) && staysHere(form);

  const ask = async (op, kind) => {
    try {
      return await chrome.runtime.sendMessage({ op, kind });
    } catch {
      return null; // the extension was reloaded
    }
  };
  // A page can move the focus in a loop; do not start a host process each time.
  const available = (kind) => {
    if (!(asked[kind]?.at > Date.now() - 3000)) asked[kind] = { at: Date.now(), reply: ask('available', kind) };
    return asked[kind].reply;
  };

  const close = () => { hint?.host.remove(); hint = null; };

  const place = (host, el) => {
    const box = el.getBoundingClientRect();
    const top = box.bottom + 48 > innerHeight ? box.top - 46 : box.bottom + 4;
    const left = Math.max(0, Math.min(box.left, document.documentElement.clientWidth - host.offsetWidth));
    const style = { all: 'initial', position: 'fixed', left: `${Math.floor(left)}px`, top: `${Math.round(top)}px` };
    for (const [name, value] of Object.entries(style)) host.style.setProperty(name, value, 'important');
  };

  const show = (el, text, onClick) => {
    close();
    const host = document.createElement('div');
    hint = { host, el, notice: !onClick };
    host.popover = 'manual'; // drawn above everything in the page
    const button = document.createElement('button');
    button.textContent = text;
    button.style.cssText = 'font:14px system-ui;padding:10px 14px;border:1px solid #888;border-radius:8px;background:#fff;color:#111;white-space:nowrap';
    let seen = false; // the browser's own check that nothing covers, fades or distorts the button
    new IntersectionObserver((entries) => { seen = entries.at(-1).isVisible; },
      { threshold: 0.9, trackVisibility: true, delay: 100 }).observe(button);
    button.addEventListener('mousedown', (e) => e.preventDefault()); // keeps the field focused
    button.addEventListener('click', (e) => { if (e.isTrusted && seen) onClick?.(); });
    host.attachShadow({ mode: 'closed' }).append(button);
    (el.closest('dialog:modal') ?? document.documentElement).append(host); // outside a modal dialog it could not be clicked
    host.showPopover();
    place(host, el); // needs the button's width
    if (!onClick) setTimeout(() => { if (hint?.host === host) close(); }, 4000);
  };

  const fill = async (el, kind) => {
    close();
    const targets = choose(el, kind);
    if (busy) return;
    busy = true;
    const reply = targets.every(unchanged) ? await ask('fill', kind) : null;
    busy = false;
    let problem = null;
    if (!reply || reply.error) problem = '入力できませんでした';
    else if (!targets.every(unchanged)) problem = '画面が変わったため入力しませんでした';
    if (problem) return rendered(el) && show(el, problem);
    // All values first: the events run page code, which could change the form before the next field.
    const filled = targets.filter(({ key }) => reply[key]);
    for (const { key, el: field } of filled) field.value = reply[key];
    for (const { el: field } of filled) {
      for (const name of ['input', 'change']) field.dispatchEvent(new Event(name, { bubbles: true }));
    }
  };

  const offer = async (el) => {
    const kind = kindOf(el);
    const possible = () => !busy && document.activeElement === el && editable(el) && rendered(el) && staysHere(el.form);
    if (hint?.notice && hint.el === el) return; // focus came back, for example from the approval prompt
    close();
    if (!kind || !possible()) return;
    const state = (await available(kind))?.state;
    if (!['yes', 'locked'].includes(state) || !possible()) return;
    const label = kind === 'otp' ? 'Gluon で確認コードを入力' : 'Gluon でパスワードを入力';
    show(el, state === 'locked' ? 'Gluon のロックを解除して入力' : label, () => fill(el, kind));
  };

  document.addEventListener('focusin', (e) => offer(e.target));
  document.addEventListener('focusout', () => { if (!hint?.notice) close(); });
  for (const name of ['scroll', 'resize']) addEventListener(name, () => hint && place(hint.host, hint.el), true);
  document.addEventListener('keydown', (e) => { if (e.key === 'Escape') close(); });
  if (document.activeElement) offer(document.activeElement);
})();
