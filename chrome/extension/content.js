// Permissions: login fields can be on any https page, so this runs there; no tabs, storage or scripting access.
(() => {
  // In Safari, macOS fills in logins and codes. There this is for cards and addresses, and for what is new: to save it, and
  // to make it. Set by safari.js, which Chrome does not have. A page can put an element of that name there, but not `true`.
  const SAFARI = globalThis.gluonSafari === true;
  // Not location.origin: that of a sandboxed frame does not tell that it is one.
  if (self.origin === 'null') return;
  // A frame in a page of another site, which could place or cover it as it likes. Only one that stands in the outermost page:
  // that page's own copy of this script looks whether the frame can be seen, and shows the button for it. And the owner
  // is told both sites. Of other frames everything around must be the very same site.
  const around = [...location.ancestorOrigins];
  const EMBEDDED = around.some((origin) => origin !== self.origin);
  if (EMBEDDED && around.length > 1) return;
  const TEXT = ['text', 'email', 'tel'];
  // In the language of Chrome. All at once, because an extension that was reloaded can no longer ask for them.
  const TEXTS = Object.fromEntries(['openGluon', 'notFound', 'reload', 'update', 'changed', 'failed', 'fillPassword', 'fillCode', 'unlockAndFill', 'makePassword', 'savePassword', 'saved', 'notSaved', 'quiet', 'notQuiet', 'fillCard', 'fillAddress', 'noCard', 'noAddress']
    .map((name) => [name, chrome.i18n.getMessage(name)]));
  const { value, all, roots, shadowOf, formOf, closest, up, holds, active, names, autocomplete } = globalThis.gluonForms;
  const sectionOf = (el, kind) => globalThis.gluonForms.sectionOf(el, kind, EMBEDDED);
  const LABEL = { password: TEXTS.fillPassword, otp: TEXTS.fillCode, card: TEXTS.fillCard, address: TEXTS.fillAddress };
  const NONE = { card: TEXTS.noCard, address: TEXTS.noAddress };
  const PROBLEM = { openGluon: TEXTS.openGluon, notFound: TEXTS.notFound, reload: TEXTS.reload, update: TEXTS.update };
  // A form control named "action" hides form.action, so read it through the prototype.
  const actionOf = Object.getOwnPropertyDescriptor(HTMLFormElement.prototype, 'action').get;
  const STEADY = 500; // milliseconds
  // For fields that do not say what they are for.
  // Short words count only whole: "rootPassword", "hotpepper" and many a made-up id contain them by chance.
  const CODE = /\b((t?otp|mfa)(code|token|input|field)?\d*|([a-z]{4,})?2 ?fa(code|token|input|field)?)\b|\b(two.?factor|one.?time|(verif|auth)[a-z]*.?code)|確認コード|認証コード|ワンタイム|[2二]段階/i;
  const NAME = /user|log.?in|sign.?in|account|e.?mail|identifier|メール|ユーザー|アカウント|ログイン/i;
  const LOGIN = /\b(log|sign)[ _-]?(in|on)\b|\b(auth|sso)\b|ログイン|サインイン/i;
  const asked = {};
  let hint = null;
  let busy = false;
  const filled = new WeakSet(); // fields that still hold what was filled in
  const typed = new WeakSet(); // fields that the owner typed into
  const secret = new WeakSet(); // fields that were for a password when the owner was in them: many pages can show it as plain text
  const made = new WeakSet(); // fields with a password that was made here
  let sent = null; // the field of what was typed last, and where the offer to save it waits for the page to move on
  let calledAt = 0;

  const middle = (el) => { const box = el.getBoundingClientRect(); return [box.left + box.width / 2, box.top + box.height / 2]; };
  // What lies at a place, as seen from the component that `el` is in: from outside, all of a component is one.
  const rendered = (el, at = middle(el)) => {
    const box = el.getBoundingClientRect();
    if (!el.checkVisibility({ opacityProperty: true, visibilityProperty: true })) return false;
    if (box.width < 20 || box.height < 10 || box.right + scrollX <= 0 || box.bottom + scrollY <= 0) return false;
    const top = el.getRootNode().elementFromPoint(...at);
    return !top || top === el || top.closest('label')?.control === el; // null: scrolled out of view
  };
  const opacity = (el) => (el ? getComputedStyle(el).opacity * opacity(up(el)) : 1);
  const PICTURE = 'img, picture, canvas, video, iframe, embed, object, svg, svg *';
  const painted = (style) => (style.backgroundImage !== 'none' || style.backdropFilter !== 'none' ? 1
    : Number(/(?:^rgba.*,|\/) *([\d.]+)\)$/.exec(style.backgroundColor)?.[1] ?? 1));
  // How much of `el` still shows through `cover`. What holds the field covers it only by what CSS adds to it.
  const through = (cover, el) => {
    const own = holds(cover, el) ? 1 : 1 - (cover.matches(PICTURE) ? 1 : painted(getComputedStyle(cover))) * opacity(cover);
    const added = ['::before', '::after'].map((name) => getComputedStyle(cover, name))
      .filter((style) => !['none', 'normal'].includes(style.content));
    return added.reduce((rest, style) => rest * (1 - painted(style) * style.opacity * opacity(cover)), own);
  };
  // Effects that can make something vanish while it still takes up its place.
  const PLAIN = { filter: 'none', maskImage: 'none', clipPath: 'none', clip: 'auto', mixBlendMode: 'normal' };
  const plain = (el) => {
    if (!el) return true;
    const style = getComputedStyle(el);
    return Object.entries(PLAIN).every(([name, value]) => (style[name] ?? value) === value) && plain(up(el));
  };
  const clickable = new CSSStyleSheet(); // lets a hit test find covers that let clicks through
  clickable.replaceSync('*, ::before, ::after { pointer-events: auto !important }');
  const withClickable = (act) => {
    const every = roots();
    for (const root of every) root.adoptedStyleSheets.push(clickable);
    try { return act(); } finally { for (const root of every) root.adoptedStyleSheets.pop(); }
  };
  // What a component that lies over `el`, or around it, has there inside.
  const inside = (cover, el, at) => {
    const root = shadowOf(cover);
    if (!root) return [];
    const stack = root.elementsFromPoint(...at);
    const end = stack.findIndex((e) => e === el || e.getRootNode() !== root && holds(e, el));
    return stack.slice(0, end < 0 ? undefined : end).filter((e) => e.getRootNode() === root).flatMap((e) => [e, ...inside(e, el, at)]);
  };
  // Only a hint: there are more ways to hide something than can be listed here.
  // Not IntersectionObserver's isVisible: it rejects fields with a floating label or a show-password button.
  const visible = (el, at = middle(el)) => {
    if (!rendered(el, at) || !plain(el)) return false;
    return withClickable(() => {
      const stack = el.getRootNode().elementsFromPoint(...at);
      const depth = stack.indexOf(el);
      return depth >= 0 && stack.slice(0, depth).flatMap((cover) => [cover, ...inside(cover, el, at)])
        .reduce((rest, cover) => rest * through(cover, el), opacity(el)) >= 0.5;
    });
  };
  // Of our own button, where the browser has no check of its own. Nothing may lie on it, not even something faint.
  const uncovered = (host) => {
    if (!rendered(host) || !plain(host) || opacity(host) < 1) return false;
    const { left, top, width, height } = host.getBoundingClientRect();
    return withClickable(() => [[0.5, 0.5], [0.06, 0.5], [0.94, 0.5], [0.25, 0.1], [0.75, 0.1], [0.25, 0.9], [0.75, 0.9]]
      .every(([x, y]) => host.getRootNode().elementFromPoint(left + width * x, top + height * y) === host));
  };
  const editable = (el) => !el.matches(':disabled') && !el.readOnly;
  const usable = (el) => editable(el) && visible(el);
  // Long forms go on below the window. There nothing can cover a field yet, but it must be one that would be seen.
  const inWindow = (el) => { const { x, y, width, height } = el.getBoundingClientRect(); return x + width / 2 >= 0 && y + height / 2 >= 0 && x + width / 2 < innerWidth && y + height / 2 < innerHeight; };
  // But in a frame of another site this can mean that the page around made it too small to see anything.
  const fillable = (el) => editable(el) && (EMBEDDED || inWindow(el) ? visible(el) : rendered(el) && plain(el) && opacity(el) >= 0.5);

  const hintsOf = (el) => autocomplete(el).split(' ').filter((h) => h && h !== 'webauthn');
  const marked = (el) => hintsOf(el).includes('username');
  const unmarked = (el) => TEXT.includes(el.type) && hintsOf(el).every((h) => ['on', 'off', 'email', 'tel'].includes(h));
  // "smsOTPCode_1" becomes "sms OTP Code 1".
  const words = (el) => names(el)
    .replace(/([a-z0-9])(?=[A-Z])|([A-Z])(?=[A-Z][a-z])/g, '$& ').replaceAll(/[_-]/g, ' ');
  const inputs = (form) => all('input').filter((f) => formOf(f) === form);
  const groupOf = (el) => inputs(formOf(el));
  const CODES = [...TEXT, 'number', 'password'];
  // "mfa-login-password" is a password on a page about codes. A "one-time password" is a code.
  const namesCode = (el) => CODE.test(words(el))
    && !(el.type === 'password' && /pass|pw|パスワード/i.test(words(el)) && !/one.?time|ワンタイム/i.test(words(el)));

  // The boxes of a code with one box for each digit, in their order. Shorter rows are for other things, such as a PIN.
  const boxesOf = (el) => {
    const single = (f) => f.maxLength === 1 && CODES.includes(f.type);
    const row = groupOf(el).filter((f) => f === el || rendered(f));
    let [from, to] = [row.indexOf(el), row.indexOf(el) + 1];
    if (!single(el)) return null;
    while (from > 0 && single(row[from - 1])) from--;
    while (to < row.length && single(row[to])) to++;
    return to - from >= 6 && to - from <= 8 ? row.slice(from, to) : null;
  };
  // A page that asks for the user name alone, and for the password on the next one. Not a search or a newsletter.
  const asksForName = (el, fields) => {
    if (fields.filter((f) => TEXT.includes(f.type)).length !== 1 || !(el.type === 'email' || NAME.test(words(el)))) return false;
    const form = formOf(el);
    const buttons = all('button, input[type=submit]').filter((b) => !form || formOf(b) === form).map((b) => b.textContent + b.value + (b.getRootNode().host?.textContent ?? ''));
    const about = form ? [form.id, form.name, form.className, URL.parse(actionOf.call(form))?.pathname] : [];
    return LOGIN.test([document.title, location.pathname, ...about, ...buttons].join(' '));
  };
  const isCard = (el) => Boolean(sectionOf(el, 'card'));
  const kindOf = (el) => {
    if (!(el instanceof HTMLInputElement)) return null;
    if (isCard(el)) return 'card';
    return loginOf(el) ?? (el.type !== 'password' && !marked(el) && sectionOf(el, 'address') ? 'address' : null);
  };
  // A password or a code, and the user name that goes with it.
  const loginOf = (el) => {
    const hints = hintsOf(el);
    if (hints.some((h) => h === 'new-password' || h.startsWith('cc-'))) return null;
    if (CODES.includes(el.type) && boxesOf(el)) return 'otp';
    if (CODES.includes(el.type) && (hints.includes('one-time-code') || !hints.includes('current-password') && !marked(el) && namesCode(el))) {
      return el.maxLength >= 0 && el.maxLength < 6 ? null : 'otp';
    }
    if (el.type === 'password') return el.maxLength === 1 ? null : 'password'; // a box for one digit
    if (TEXT.includes(el.type) && marked(el)) return 'password';
    if (!unmarked(el)) return null;
    const fields = groupOf(el).filter((f) => f === el || editable(f) && rendered(f));
    const secrets = fields.filter((f) => f.type === 'password' && !isCard(f));
    if (!secrets.length) return asksForName(el, fields) ? 'password' : null;
    // With two it is for a new account or a new password.
    if (secrets.length > 1 || kindOf(secrets[0]) !== 'password' || fields.some(marked)) return null;
    return fields.slice(0, fields.indexOf(secrets[0])).findLast(unmarked) === el ? 'password' : null;
  };

  // Requires the page's own host, stricter than the design's registrable domain, so no suffix list is bundled.
  const staysHere = (form) => {
    if (!form) return true;
    const buttons = all('button[formaction], input[formaction]');
    const targets = [actionOf.call(form), ...buttons.filter((b) => formOf(b) === form).map((b) => b.formAction)];
    return targets.every((url) => URL.parse(url)?.href.startsWith(`${location.origin}/`));
  };

  const OLD = /\b(current|old|existing)\b|現在の|今の|古い/i;
  // For a password that is still to be thought of. Where only the number of fields says so, not in the first of three.
  const wantsNew = (el) => {
    if (EMBEDDED || !(el instanceof HTMLInputElement) || el.type !== 'password' || el.maxLength >= 0 && el.maxLength < 12) return false;
    const hints = hintsOf(el);
    if (hints.includes('new-password')) return true;
    if (hints.some((h) => h.startsWith('cc-') || ['current-password', 'one-time-code'].includes(h)) || namesCode(el) || OLD.test(words(el)) || isCard(el)) return false;
    const secrets = groupOf(el).filter((f) => f === el || f.type === 'password' && editable(f) && rendered(f));
    return secrets.length === 2 || secrets.length === 3 && secrets[0] !== el;
  };

  const choose = (el, kind) => {
    const target = (key, field) => field && { key, el: field, form: formOf(field), type: field.type };
    if (kind === 'card' || kind === 'address') {
      const section = sectionOf(el, kind) ?? [];
      // What the owner typed or the page knows already stays.
      const free = (f) => f === el || !typed.has(f) && (!f.value || filled.has(f) || f instanceof HTMLSelectElement);
      return section.filter((f) => fillable(f.el) && free(f.el)).map((f) => ({ ...target(f.part, f.el), value: (all) => value(section, f, all) }));
    }
    if (kind === 'otp') return (boxesOf(el) ?? [el]).map((field) => target('code', field));
    const group = groupOf(el);
    const fields = group.filter(usable);
    const isPassword = (f) => f.type === 'password' && kindOf(f) === 'password';
    const password = isPassword(el) ? el : fields.find(isPassword);
    const user = el !== password ? el
      : group.some(marked) ? fields.find((f) => TEXT.includes(f.type) && marked(f))
        : fields.slice(0, fields.indexOf(el)).findLast((f) => unmarked(f) && !f.value);
    return [target('user', user), target('password', password)].filter(Boolean);
  };
  const unchanged = ({ el, form, type }) =>
    el.isConnected && el.ownerDocument === document && formOf(el) === form && el.type === type
    && fillable(el) && staysHere(form);

  // A connection of its own, because it closes when this document goes away.
  const ask = (op, more) => new Promise((resolve) => {
    try {
      const port = chrome.runtime.connect();
      port.onMessage.addListener((reply) => { resolve(reply); port.disconnect(); });
      port.onDisconnect.addListener(() => resolve(null));
      // The page around a frame is told only to keep quiet where the owner wants it. Which one it is, its own script shows.
      port.postMessage({ op, ...more, ...EMBEDDED && { around: around[0] } });
    } catch {
      resolve(null); // the extension was reloaded
    }
  });
  // A page can move the focus in a loop: one question at a time. background.js sees to it that few start a host.
  const available = (kind, called) => (asked[kind + called] ??= ask('available', { kind, called }).finally(() => { delete asked[kind + called]; }));

  const close = () => { const h = hint; hint = null; h?.remove(); };

  // Without a field it is about the whole page, and stands in its corner.
  const putAt = (host, box) => {
    if (!box) return place(host, document.documentElement.clientWidth - host.offsetWidth - 12, 12);
    const inside = box.bottom > 0 && box.right > 0 && box.top < innerHeight && box.left < innerWidth;
    const top = !inside ? -100 // it leaves the window with its field
      : Math.max(0, box.bottom + 48 <= innerHeight ? box.bottom + 4 : Math.min(box.top - 46, innerHeight - 42)); // a frame may be small
    place(host, Math.min(box.left, document.documentElement.clientWidth - host.offsetWidth), top);
  };
  const place = (host, x, top) => {
    const left = Math.max(0, x);
    const style = { all: 'initial', position: 'fixed', left: `${Math.floor(left)}px`, top: `${Math.round(top)}px` };
    for (const [name, value] of Object.entries(style)) host.style.setProperty(name, value, 'important');
  };

  // The sign of the app: a keyhole, half dark and half light.
  const DARK = '#17655f';
  const LIGHT = '#ddefeb';
  const mark = () => {
    const draw = (tag, attributes, ...children) => {
      const node = document.createElementNS('http://www.w3.org/2000/svg', tag);
      for (const [name, value] of Object.entries(attributes)) node.setAttribute(name, value);
      node.append(...children);
      return node;
    };
    const svg = draw('svg', { viewBox: '0 0 1024 1024', width: 20, height: 20, 'aria-hidden': true },
      draw('path', { fill: DARK, d: 'M0 0H512V1024H0Z' }), draw('path', { fill: LIGHT, d: 'M512 0H1024V1024H512Z' }),
      draw('path', { fill: LIGHT, d: 'M512 235.52A143.36 143.36 0 0 0 450.3 508.29L399.36 788.48H512Z' }),
      draw('path', { fill: DARK, d: 'M512 235.52A143.36 143.36 0 0 1 573.7 508.29L624.64 788.48H512Z' }));
    svg.style.cssText = 'flex:none;border-radius:5px';
    return svg;
  };
  const LOOK = {
    light: { back: '#fff', over: '#eef6f4', line: '#b9c4c2', ready: '#111', wait: '#777', key: '#5c6664' },
    dark: { back: '#2a2d2d', over: '#364240', line: '#59615f', ready: '#f4f4f4', wait: '#999', key: '#b4bcba' },
  };

  // `onClick` is missing for a notice that goes by itself. The page can measure what is added to it, so
  // the size depends only on the field, never on the text. `lent` is for a field in a frame of another site: `el` is the frame.
  const show = (el, text, onClick, keys = false, onRefuse = null, lent = null) => {
    if (EMBEDDED) return borrow(el, text, onClick);
    close();
    const host = document.createElement('div');
    const boxOf = () => (lent ? within(el, lent.box) : el?.getBoundingClientRect());
    hint = { host, el, lent, notice: !onClick, corner: !el, remove: () => host.remove(), move: () => putAt(host, boxOf()), refuse: () => { close(); onRefuse?.(); } };
    host.popover = 'manual'; // drawn above everything in the page
    const button = document.createElement('button');
    const look = matchMedia('(prefers-color-scheme: dark)').matches ? LOOK.dark : LOOK.light;
    const part = (content, css) => {
      const span = Object.assign(document.createElement('span'), { textContent: content });
      span.style.cssText = css;
      return span;
    };
    button.append(mark(), part(text, 'flex:1;min-width:0'));
    if (keys) button.append(part('⌥↓', `flex:none;font-size:12px;color:${look.key}`));
    const cross = onRefuse && part('✕', `flex:none;font-size:13px;padding:10px 6px;margin-right:-6px;color:${look.key}`);
    if (cross) button.append(cross);
    const width = Math.round(Math.max(216, Math.min(boxOf()?.width ?? 260, 320)));
    button.style.cssText = `display:flex;align-items:center;gap:8px;font:13px/1.2 system-ui;text-align:left;padding:0 10px 0 9px;border:1px solid ${look.line};border-radius:10px;background:${look.back};color:${look.wait};box-shadow:0 4px 14px rgba(0,0,0,.18);overflow:hidden;box-sizing:border-box;width:${width}px;max-width:100vw;height:40px`;
    let seen = false; // the browser's own check that nothing covers, fades or distorts the button
    const observer = new IntersectionObserver((entries) => { seen = entries.at(-1).isVisible; },
      { threshold: 0.9, trackVisibility: true, delay: 100 });
    if (!SAFARI) observer.observe(button);
    let lookedAt = -Infinity;
    // A page could bring the button under a click that was meant for something else. So a click counts only
    // if the owner could see the button at this place for a while, and pressing too early starts that anew.
    let spot = '';
    let at = '';
    let since = Infinity;
    const steady = (pressing = false) => {
      // Safari has no isVisible. Looking costs the page some time, so not in every frame, but always when it counts.
      if (SAFARI && (pressing || performance.now() - lookedAt >= 250)) [seen, lookedAt] = [uncovered(host), performance.now()];
      const { x, y, width: wide } = button.getBoundingClientRect();
      const now = `${x},${y},${wide}`;
      if (!seen || spot !== now) [spot, since] = [now, performance.now()];
      return hint?.host === host && performance.now() - since >= STEADY; // not for a button the page has kept
    };
    const watch = () => {
      if (hint?.host === host && el && !el.isConnected) close(); // a page that draws itself anew says nothing of it
      if (hint?.host === host && onRefuse && performance.now() - calledAt > 4000) close(); // what it offers is gone
      if (hint?.host === host && lent && active() !== el) close(); // the owner is somewhere else now
      if (hint?.host !== host) return observer.disconnect();
      const { x, y, bottom } = boxOf() ?? { x: innerWidth, y: 0, bottom: 0 };
      if (at !== `${x},${y},${bottom}`) {
        at = `${x},${y},${bottom}`;
        hint.move();
      }
      button.style.color = steady() ? look.ready : look.wait;
      requestAnimationFrame(watch);
    };
    let pressed = false;
    button.addEventListener('pointerdown', (e) => {
      pressed = e.isTrusted && steady(true);
      if (!pressed) since = performance.now();
    });
    button.addEventListener('mousedown', (e) => e.preventDefault()); // keeps the field focused
    button.addEventListener('click', (e) => {
      const meant = pressed && e.isTrusted && steady(true);
      pressed = false;
      if (e.isTrusted && cross?.contains(e.target)) return hint?.host === host && hint.refuse(); // takes nothing, so at any time
      if (meant) onClick?.();
    });
    // The same rules as for a click.
    hint.press = () => { if (steady(true)) onClick?.(); else since = performance.now(); };
    const root = host.attachShadow({ mode: 'closed' });
    const over = new CSSStyleSheet();
    over.replaceSync(onClick ? `button:hover { background: ${look.over} !important }` : '');
    root.adoptedStyleSheets = [over];
    root.append(button);
    ((el ? closest(el, 'dialog:modal') : roots().flatMap((root) => [...root.querySelectorAll('dialog:modal')]).at(-1)) ?? document.documentElement).append(host); // outside a modal dialog it could not be clicked
    host.showPopover();
    hint.move(); // needs the button's width
    watch();
    if (!onClick) setTimeout(() => { if (hint?.host === host) close(); }, 4000);
  };

  // ---- A field in a frame of another site. The frame can be smaller than the button, and what covers the frame can be seen
  // only from the page around it. So that page shows the button, and the background part passes on what either of them says.

  const pause = (time) => new Promise((resolve) => { setTimeout(resolve, time); });
  // In the frame. Instead of the text goes its name, so that no frame can have the page say anything else.
  const borrow = (el, text, onClick) => {
    close();
    const box = () => { const { x, y, width, height } = el.getBoundingClientRect(); return [x, y, width, height]; };
    let port;
    try { port = chrome.runtime.connect(); } catch { return; } // the extension was reloaded
    const since = performance.now();
    const say = (message) => { try { port.postMessage(message); } catch { /* it ends, see below */ } };
    const h = hint = { el, notice: !onClick, remove: () => port.disconnect(), move: () => {}, press: () => say({ op: 'press' }), refuse: close };
    port.onMessage.addListener(({ op }) => { if (op === 'pressed' && hint === h) onClick?.(); });
    // The background part ends when it has had nothing to do for a while.
    port.onDisconnect.addListener(() => {
      if (hint !== h) return;
      hint = null;
      if (onClick && active() === el && performance.now() - since > 5000) borrow(el, text, onClick);
    });
    let at = box();
    say({ op: 'lend', kind: kindOf(el), text: Object.keys(TEXTS).find((name) => TEXTS[name] === text), button: Boolean(onClick), box: at });
    const watch = () => {
      if (hint === h && !el.isConnected) close();
      if (hint !== h) return;
      if (String(box()) !== String(at)) say({ op: 'move', box: at = box() });
      requestAnimationFrame(watch);
    };
    watch();
    if (!onClick) setTimeout(() => { if (hint === h) close(); }, 4000);
  };
  // In the page around it.
  const within = (frame, [x, y, width, height]) => {
    const box = frame.getBoundingClientRect();
    const [left, top] = [box.left + frame.clientLeft + x, box.top + frame.clientTop + y];
    return { x: left, y: top, left, top, width, height, right: Math.min(left + width, box.right), bottom: Math.min(top + height, box.bottom) };
  };
  const shown = (frame, box) => {
    const [outer, field] = [frame.getBoundingClientRect(), within(frame, box)];
    const [x, y] = [field.left + field.width / 2, field.top + field.height / 2];
    return x > outer.left && x < outer.right && y > outer.top && y < outer.bottom && visible(frame, [x, y]);
  };
  let wanted = null; // the button that a frame asks for now
  const lend = async ({ id, text, button, box }) => {
    wanted = id;
    // That the focus went into the frame may be known there first.
    for (let i = 0; i < 20 && !(active() instanceof HTMLIFrameElement); i++) await pause(50);
    const frame = active();
    if (wanted !== id || busy || !(frame instanceof HTMLIFrameElement) || !Object.hasOwn(TEXTS, text)) return;
    // The same one again, from a background part that had ended.
    if (button && hint?.lent && !hint.notice && hint.el === frame && hint.lent.text === text) return void Object.assign(hint.lent, { id, box });
    if (!shown(frame, box)) return;
    const mine = { id, text, box };
    show(frame, TEXTS[text], button ? () => {
      const sure = shown(frame, mine.box);
      close();
      if (sure) ask('lent', { id: mine.id });
    } : null, button, null, mine);
  };

  const put = (field, value) => {
    field.value = value;
    filled.add(field);
    typed.delete(field);
    made.delete(field);
    return () => { for (const name of ['input', 'change']) field.dispatchEvent(new Event(name, { bubbles: true, composed: name === 'input' })); };
  };
  // All values first: the events run page code, which could change the form before the next field.
  const putAll = (targets, reply) => {
    const told = targets.map((t) => [t.el, t.value ? t.value(reply) : reply[t.key]]).filter(([, text]) => text).map(([field, text]) => put(field, text));
    for (const tell of told) tell();
    return told.length > 0;
  };

  // Returns what went wrong, if anything did. With `search` the owner looks for the item in Gluon's own window first.
  const fillNow = async (targets, kind, op) => {
    const reply = targets.every(unchanged) ? await ask(op, { kind }) : null;
    if (reply?.error === 'notFound' && NONE[kind]) return NONE[kind];
    if (!reply || reply.error) return PROBLEM[reply?.error] ?? TEXTS.failed;
    if (reply.nothing) return null;
    if (!targets.every(unchanged)) return TEXTS.changed;
    if (kind === 'otp' && targets.length > 1) {
      if (reply.code.length !== targets.length) return TEXTS.failed;
      // One after the other: the page moves on by itself, and may need a moment to remember each digit.
      for (const [i, { el: field }] of targets.entries()) {
        if (!targets.slice(i).every(unchanged)) return TEXTS.changed;
        put(field, reply.code[i])();
        await pause(0);
      }
      return null;
    }
    return putAll(targets, reply) ? null : TEXTS.failed;
  };
  // The owner has agreed to a card in another frame of this payment service, on the same page. The rest of it goes here.
  const fillRest = async () => {
    const el = all('input').find((f) => isCard(f) && fillable(f) && !typed.has(f) && !f.value);
    if (!el || busy) return;
    const targets = choose(el, 'card');
    const reply = await ask('rest');
    if (reply && !reply.error && targets.every((t) => unchanged(t) && !typed.has(t.el))) putAll(targets, reply);
  };
  const fill = async (el, kind, op = 'fill') => {
    close();
    if (busy) return;
    const targets = choose(el, kind);
    busy = true;
    const problem = await fillNow(targets, kind, op).finally(() => { busy = false; });
    if (problem && rendered(el)) show(el, problem);
  };

  // Letters that do not look alike, and one of each kind that sites ask for, as in Draft.swift.
  const newPassword = (length) => {
    const all = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789-_.!';
    const one = () => { for (;;) { const [n] = crypto.getRandomValues(new Uint8Array(1)); if (n < 256 - 256 % all.length) return all[n % all.length]; } };
    for (;;) {
      const text = Array.from({ length }, one).join('');
      if ([/[A-Z]/, /[a-z]/, /[0-9]/, /[-_.!]/].every((kind) => kind.test(text))) return text;
    }
  };
  const make = (el) => {
    close();
    const fields = groupOf(el).filter((f) => f === el || wantsNew(f) && usable(f) && !f.value);
    if (busy || !editable(el) || !usable(el) || !staysHere(formOf(el))) return;
    const lengths = fields.map((f) => f.maxLength).filter((n) => n >= 0);
    const text = newPassword(Math.min(20, ...lengths));
    const told = fields.map((f) => put(f, text));
    for (const f of fields) made.add(f);
    keep(groupOf(el)); // before the page is told: nobody else knows this password
    for (const tell of told) tell();
  };

  // What the owner typed, or had made here, goes to the background part when the form is sent off. Not what was filled
  // in: that is from Gluon. Of several passwords the new one counts, which is marked so or was typed twice.
  const isSecret = (f) => f.type === 'password' || made.has(f) || TEXT.includes(f.type) && (secret.has(f) || hintsOf(f).some((h) => h === 'current-password' || h === 'new-password'));
  const keep = (fields) => {
    if (EMBEDDED) return;
    const secrets = fields.filter((f) => isSecret(f) && f.value && f.maxLength !== 1
      && !hintsOf(f).some((h) => h.startsWith('cc-') || h === 'one-time-code') && !namesCode(f) && !isCard(f));
    const field = secrets.find((f) => hintsOf(f).includes('new-password'))
      ?? secrets.find((f, i) => secrets.slice(i + 1).some((g) => g.value === f.value)) ?? (secrets.length === 1 ? secrets[0] : null);
    const texts = fields.filter((f) => TEXT.includes(f.type) && !isSecret(f) && f.value);
    if (!secrets.length) {
      const name = texts.find((f) => typed.has(f) && (marked(f) || unmarked(f)) && asksForName(f, fields.filter((g) => g === f || editable(g) && rendered(g))));
      if (name) ask('keep', { user: name.value.trim(), password: '' });
      return;
    }
    if (!field || !(typed.has(field) || made.has(field))) return;
    const name = texts.find(marked) ?? texts.filter((f) => unmarked(f) && !namesCode(f) && fields.indexOf(f) < fields.indexOf(field)).at(-1);
    sent = field;
    ask('keep', { user: name?.value.trim() ?? '', password: field.value, made: made.has(field) });
  };
  // What an event is about, also inside a component that is closed to the page.
  const targetOf = (e) => {
    let [el] = e.composedPath();
    for (let root; el instanceof Element && (root = shadowOf(el));) {
      const next = e.type === 'click' ? root.elementFromPoint(e.clientX, e.clientY) : root.activeElement;
      if (next?.getRootNode() !== root) break;
      el = next;
    }
    return el;
  };
  addEventListener('click', (e) => { // many pages send without a form
    const target = e.isTrusted && targetOf(e);
    const button = target instanceof Element && closest(target, 'button, input[type=submit], input[type=button], [role=button]');
    if (button) keep(inputs(button.form ?? closest(button, 'form')));
  }, true);

  const save = async () => {
    close();
    if (busy) return;
    busy = true;
    const reply = await ask('save').finally(() => { busy = false; });
    show(null, reply?.saved ? TEXTS.saved : PROBLEM[reply?.error] ?? TEXTS.notSaved);
  };
  // The button in the toolbar. Returns whether the page takes what is found. Otherwise it can only be copied.
  const search = () => {
    if (busy) return true; // a question of Gluon is open already
    const field = [active(), ...all('input')].find((el) => toFill(el) && !wantsNew(el) && usable(el) && staysHere(formOf(el)));
    if (field) fill(field, toFill(field), 'search');
    return Boolean(field);
  };
  const setQuiet = async () => {
    const reply = await ask('quiet');
    if (reply?.quiet) show(null, reply.quiet === 'yes' ? TEXTS.quiet : TEXTS.notQuiet);
  };
  // Asked for every second while there is something to save. The page that it was typed in still shows the field if
  // the site did not take it.
  chrome.runtime.onMessage.addListener((message, from, done) => {
    const { op } = message;
    if (op === 'rest' && EMBEDDED) return void fillRest();
    if (self !== top) return;
    if (op === 'lend') return void lend(message);
    if (['move', 'press', 'unlend'].includes(op)) {
      if (op === 'unlend' && wanted === message.id) wanted = null;
      if (!message.id || hint?.lent?.id !== message.id) return;
      if (op === 'move') hint.lent.box = message.box;
      if (op === 'press') hint.press();
      if (op === 'unlend' && !hint.notice) close();
      return;
    }
    if (op === 'search') return done(search());
    if (op === 'quiet') { setQuiet(); return done(true); }
    if (op !== 'offer') return;
    if (SAFARI) ask('here'); // or it would stop the background part, with what was typed
    if (busy) return;
    calledAt = performance.now();
    if (hint?.corner || hint?.notice || sent?.isConnected && sent.value && sent.checkVisibility({ visibilityProperty: true })) return;
    if (hint) return; // the button beside a field is what the owner wants now
    show(null, TEXTS.savePassword, save, true, () => ask('drop'));
  });

  const toFill = (el) => { const kind = kindOf(el); return SAFARI && !['card', 'address'].includes(kind) ? null : kind; };
  let later;
  const offer = async (el, called = false, tries = 25) => {
    clearTimeout(later);
    if (hint?.notice && hint.el === el) return; // focus came back, for example from the approval prompt
    if (!hint?.corner) close();
    if (busy || !(el instanceof HTMLInputElement)) return;
    if (filled.has(el) && el.value) return; // done: focus comes back, for example from the approval prompt
    const fresh = wantsNew(el);
    const kind = fresh ? 'password' : toFill(el);
    // Every frame has an active element, but only one of them has the focus.
    const possible = () => !busy && document.hasFocus() && active() === el && editable(el) && rendered(el) && staysHere(formOf(el));
    if (!kind || !possible()) {
      // Some pages set the focus while the form is still being faded in or put together.
      if (tries && active() === el) later = setTimeout(() => offer(el, called, tries - 1), 200);
      return;
    }
    const state = (await available(kind, called))?.state;
    if (fresh) {
      if (['yes', 'no', 'locked'].includes(state) && possible() && !el.value) show(el, TEXTS.makePassword, () => make(el), true);
      return;
    }
    if (!['yes', 'locked', 'openGluon', 'reload', 'update'].includes(state) || !possible()) return;
    if (PROBLEM[state]) return show(el, PROBLEM[state], () => {}); // no notice: the page could tell by how it goes away
    show(el, state === 'locked' ? TEXTS.unlockAndFill : LABEL[kind], () => fill(el, kind), true);
  };

  // A component tells the page around it neither of a focus that moves inside it, nor that a form in it is sent.
  const heard = new WeakSet();
  const done = new WeakSet(); // events that come by more than once
  const hear = (root) => {
    if (heard.has(root)) return;
    heard.add(root);
    const on = (name, act) => root.addEventListener(name, (e) => { if (!done.has(e)) { done.add(e); act(e); } }, name === 'submit');
    on('focusin', (e) => {
      const el = targetOf(e);
      hearAll(el);
      if (el.type === 'password') secret.add(el);
      offer(el);
    });
    on('focusout', () => { clearTimeout(later); if (!hint?.notice && !hint?.corner) close(); });
    on('submit', (e) => { const [form] = e.composedPath(); if (form instanceof HTMLFormElement) keep(inputs(form)); });
  };
  const hearAll = (el) => { for (let root = el?.getRootNode(); root; root = root.host?.getRootNode()) hear(root); };
  hear(document);
  for (const name of ['scroll', 'resize']) addEventListener(name, () => hint?.move(), true);
  // Who types does not need the button, and it may lie over the next field.
  addEventListener('input', (e) => {
    if (!e.isTrusted) return;
    const el = targetOf(e);
    // Typing and pasting say what they are. macOS does not, when it fills in what is saved already.
    if (SAFARI && !e.inputType) { typed.delete(el); filled.add(el); return; }
    filled.delete(el);
    typed.add(el);
    if (el.type === 'password') secret.add(el);
    if (hint?.el === el && !hint.notice) close();
  }, true);
  addEventListener('keydown', (e) => {
    const field = active();
    if (e.key === 'Escape' && e.isTrusted) hint?.refuse();
    if (e.key === 'Enter' && e.isTrusted && field instanceof HTMLInputElement) keep(groupOf(field));
    if (e.key !== 'ArrowDown' || !e.altKey || e.metaKey || e.ctrlKey || e.shiftKey || !e.isTrusted || hint?.notice) return;
    if (!hint || hint.corner && (wantsNew(field) || toFill(field))) { // brings the button back, for example to choose another item
      filled.delete(field);
      if (!e.repeat) offer(field, true);
      return;
    }
    if (!hint.corner && field !== hint.el) return;
    e.preventDefault();
    e.stopImmediatePropagation();
    if (!e.repeat) hint.press();
  }, true);
  if (active()) { hearAll(active()); offer(active()); }
})();
