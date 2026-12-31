// Permissions: login fields can be on any https page, so this runs there; no tabs, storage or scripting access.
(() => {
  // In Safari, macOS fills in what is saved. There this is only for what is new: to save it, and to make it. Set by
  // safari.js, which Chrome does not have. A page can put an element of that name there, but not `true`.
  const SAFARI = globalThis.gluonSafari === true;
  // A frame counts only if everything around it is the very same site. Another one could place or cover it as it likes.
  // Not location.origin: that of a sandboxed frame does not tell that it is one.
  if (self.origin === 'null' || [...location.ancestorOrigins].some((origin) => origin !== self.origin)) return;
  const TEXT = ['text', 'email', 'tel'];
  // In the language of Chrome. All at once, because an extension that was reloaded can no longer ask for them.
  const TEXTS = Object.fromEntries(['openGluon', 'notFound', 'reload', 'update', 'changed', 'failed', 'fillPassword', 'fillCode', 'unlockAndFill', 'makePassword', 'savePassword', 'saved', 'notSaved', 'quiet', 'notQuiet', 'fillCard', 'fillAddress', 'noCard', 'noAddress']
    .map((name) => [name, chrome.i18n.getMessage(name)]));
  const { sectionOf, value } = globalThis.gluonForms;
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

  const rendered = (el) => {
    const box = el.getBoundingClientRect();
    if (!el.checkVisibility({ opacityProperty: true, visibilityProperty: true })) return false;
    if (box.width < 20 || box.height < 10 || box.right + scrollX <= 0 || box.bottom + scrollY <= 0) return false;
    const top = document.elementFromPoint(box.left + box.width / 2, box.top + box.height / 2);
    return !top || top === el || top.closest('label')?.control === el; // null: scrolled out of view
  };
  const opacity = (el) => (el ? getComputedStyle(el).opacity * opacity(el.parentElement) : 1);
  const PICTURE = 'img, picture, canvas, video, iframe, embed, object, svg, svg *';
  const painted = (style) => (style.backgroundImage !== 'none' || style.backdropFilter !== 'none' ? 1
    : Number(/(?:^rgba.*,|\/) *([\d.]+)\)$/.exec(style.backgroundColor)?.[1] ?? 1));
  // How much of `el` still shows through `cover`. What holds the field covers it only by what CSS adds to it.
  const through = (cover, el) => {
    const own = cover.contains(el) ? 1 : 1 - (cover.matches(PICTURE) ? 1 : painted(getComputedStyle(cover))) * opacity(cover);
    const added = ['::before', '::after'].map((name) => getComputedStyle(cover, name))
      .filter((style) => !['none', 'normal'].includes(style.content));
    return added.reduce((rest, style) => rest * (1 - painted(style) * style.opacity * opacity(cover)), own);
  };
  // Effects that can make something vanish while it still takes up its place.
  const PLAIN = { filter: 'none', maskImage: 'none', clipPath: 'none', clip: 'auto', mixBlendMode: 'normal' };
  const plain = (el) => {
    if (!el) return true;
    const style = getComputedStyle(el);
    return Object.entries(PLAIN).every(([name, value]) => (style[name] ?? value) === value) && plain(el.parentElement);
  };
  const clickable = new CSSStyleSheet(); // lets a hit test find covers that let clicks through
  clickable.replaceSync('*, ::before, ::after { pointer-events: auto !important }');
  // Only a hint: there are more ways to hide something than can be listed here.
  // Not IntersectionObserver's isVisible: it rejects fields with a floating label or a show-password button.
  const visible = (el) => {
    if (!rendered(el) || !plain(el)) return false;
    const box = el.getBoundingClientRect();
    document.adoptedStyleSheets.push(clickable);
    const stack = document.elementsFromPoint(box.left + box.width / 2, box.top + box.height / 2);
    document.adoptedStyleSheets.pop();
    const depth = stack.indexOf(el);
    return depth >= 0 && stack.slice(0, depth).reduce((rest, cover) => rest * through(cover, el), opacity(el)) >= 0.5;
  };
  // Of our own button, where the browser has no check of its own. Nothing may lie on it, not even something faint.
  const uncovered = (host) => {
    if (!rendered(host) || !plain(host) || opacity(host) < 1) return false;
    const { left, top, width, height } = host.getBoundingClientRect();
    document.adoptedStyleSheets.push(clickable);
    const clear = [[0.5, 0.5], [0.06, 0.5], [0.94, 0.5], [0.25, 0.1], [0.75, 0.1], [0.25, 0.9], [0.75, 0.9]]
      .every(([x, y]) => document.elementFromPoint(left + width * x, top + height * y) === host);
    document.adoptedStyleSheets.pop();
    return clear;
  };
  const editable = (el) => !el.matches(':disabled') && !el.readOnly;
  const usable = (el) => editable(el) && visible(el);
  // Long forms go on below the window. There nothing can cover a field yet, but it must be one that would be seen.
  const inWindow = (el) => { const { x, y, width, height } = el.getBoundingClientRect(); return x + width / 2 >= 0 && y + height / 2 >= 0 && x + width / 2 < innerWidth && y + height / 2 < innerHeight; };
  const fillable = (el) => editable(el) && (inWindow(el) ? visible(el) : rendered(el) && plain(el) && opacity(el) >= 0.5);

  const hintsOf = (el) => el.autocomplete.split(' ').filter((h) => h && h !== 'webauthn');
  const marked = (el) => hintsOf(el).includes('username');
  const unmarked = (el) => TEXT.includes(el.type) && hintsOf(el).every((h) => ['on', 'off', 'email', 'tel'].includes(h));
  // "smsOTPCode_1" becomes "sms OTP Code 1".
  const words = (el) => [el.name, el.id, el.placeholder, el.ariaLabel].join(' ')
    .replace(/([a-z0-9])(?=[A-Z])|([A-Z])(?=[A-Z][a-z])/g, '$& ').replaceAll(/[_-]/g, ' ');
  const groupOf = (el) => [...document.querySelectorAll('input')].filter((f) => f.form === el.form);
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
    const { form } = el;
    const buttons = [...(form ?? document).querySelectorAll('button, input[type=submit]')].map((b) => b.textContent + b.value);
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
    const buttons = [...document.querySelectorAll('button[formaction], input[formaction]')];
    const targets = [actionOf.call(form), ...buttons.filter((b) => b.form === form).map((b) => b.formAction)];
    return targets.every((url) => URL.parse(url)?.href.startsWith(`${location.origin}/`));
  };

  const OLD = /\b(current|old|existing)\b|現在の|今の|古い/i;
  // For a password that is still to be thought of. Where only the number of fields says so, not in the first of three.
  const wantsNew = (el) => {
    if (!(el instanceof HTMLInputElement) || el.type !== 'password' || el.maxLength >= 0 && el.maxLength < 12) return false;
    const hints = hintsOf(el);
    if (hints.includes('new-password')) return true;
    if (hints.some((h) => h.startsWith('cc-') || ['current-password', 'one-time-code'].includes(h)) || namesCode(el) || OLD.test(words(el)) || isCard(el)) return false;
    const secrets = groupOf(el).filter((f) => f === el || f.type === 'password' && editable(f) && rendered(f));
    return secrets.length === 2 || secrets.length === 3 && secrets[0] !== el;
  };

  const choose = (el, kind) => {
    const target = (key, field) => field && { key, el: field, form: field.form, type: field.type };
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
    el.isConnected && el.ownerDocument === document && el.form === form && el.type === type
    && fillable(el) && staysHere(form);

  // A connection of its own, because it closes when this document goes away.
  const ask = (op, more) => new Promise((resolve) => {
    try {
      const port = chrome.runtime.connect();
      port.onMessage.addListener((reply) => { resolve(reply); port.disconnect(); });
      port.onDisconnect.addListener(() => resolve(null));
      port.postMessage({ op, ...more });
    } catch {
      resolve(null); // the extension was reloaded
    }
  });
  // A page can move the focus in a loop: one question at a time. background.js sees to it that few start a host.
  const available = (kind, called) => (asked[kind + called] ??= ask('available', { kind, called }).finally(() => { delete asked[kind + called]; }));

  const close = () => { hint?.host.remove(); hint = null; };

  // Without a field it is about the whole page, and stands in its corner.
  const putAt = (host, el) => {
    if (!el) return place(host, document.documentElement.clientWidth - host.offsetWidth - 12, 12);
    const box = el.getBoundingClientRect();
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
  // the size depends only on the field, never on the text.
  const show = (el, text, onClick, keys = false, onRefuse = null) => {
    close();
    const host = document.createElement('div');
    hint = { host, el, notice: !onClick, corner: !el, refuse: () => { close(); onRefuse?.(); } };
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
    const width = Math.round(Math.max(216, Math.min(el?.getBoundingClientRect().width ?? 260, 320)));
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
      if (hint?.host !== host) return observer.disconnect();
      const { x, y, bottom } = el?.getBoundingClientRect() ?? { x: innerWidth, y: 0, bottom: 0 };
      if (at !== `${x},${y},${bottom}`) {
        at = `${x},${y},${bottom}`;
        putAt(host, el);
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
    ((el ? el.closest('dialog:modal') : [...document.querySelectorAll('dialog:modal')].at(-1)) ?? document.documentElement).append(host); // outside a modal dialog it could not be clicked
    host.showPopover();
    putAt(host, el); // needs the button's width
    watch();
    if (!onClick) setTimeout(() => { if (hint?.host === host) close(); }, 4000);
  };

  const put = (field, value) => {
    field.value = value;
    filled.add(field);
    typed.delete(field);
    made.delete(field);
    return () => { for (const name of ['input', 'change']) field.dispatchEvent(new Event(name, { bubbles: true })); };
  };
  const pause = (time) => new Promise((resolve) => { setTimeout(resolve, time); });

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
    // All values first: the events run page code, which could change the form before the next field.
    const told = targets.map((t) => [t.el, t.value ? t.value(reply) : reply[t.key]]).filter(([, text]) => text).map(([field, text]) => put(field, text));
    for (const tell of told) tell();
    return told.length ? null : TEXTS.failed;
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
    if (busy || !editable(el) || !usable(el) || !staysHere(el.form)) return;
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
  const inputs = (form) => [...document.querySelectorAll('input')].filter((f) => f.form === form);
  addEventListener('submit', (e) => { if (e.target instanceof HTMLFormElement) keep(inputs(e.target)); }, true);
  addEventListener('click', (e) => { // many pages send without a form
    const button = e.isTrusted && e.target instanceof Element && e.target.closest('button, input[type=submit], input[type=button], [role=button]');
    if (button) keep(inputs(button.form ?? button.closest('form')));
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
    const field = [document.activeElement, ...document.querySelectorAll('input')].find((el) => toFill(el) && !wantsNew(el) && usable(el) && staysHere(el.form));
    if (field) fill(field, toFill(field), 'search');
    return Boolean(field);
  };
  const setQuiet = async () => {
    const reply = await ask('quiet');
    if (reply?.quiet) show(null, reply.quiet === 'yes' ? TEXTS.quiet : TEXTS.notQuiet);
  };
  // Asked for every second while there is something to save. The page that it was typed in still shows the field if
  // the site did not take it.
  chrome.runtime.onMessage.addListener(({ op }, from, done) => {
    if (self !== top) return;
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

  const toFill = (el) => (SAFARI ? null : kindOf(el));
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
    const possible = () => !busy && document.hasFocus() && document.activeElement === el && editable(el) && rendered(el) && staysHere(el.form);
    if (!kind || !possible()) {
      // Some pages set the focus while the form is still being faded in or put together.
      if (tries && document.activeElement === el) later = setTimeout(() => offer(el, called, tries - 1), 200);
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

  document.addEventListener('focusin', (e) => {
    if (e.target.type === 'password') secret.add(e.target);
    offer(e.target);
  });
  document.addEventListener('focusout', () => { clearTimeout(later); if (!hint?.notice && !hint?.corner) close(); });
  for (const name of ['scroll', 'resize']) addEventListener(name, () => hint && putAt(hint.host, hint.el), true);
  // Who types does not need the button, and it may lie over the next field.
  addEventListener('input', (e) => {
    if (!e.isTrusted) return;
    // Typing and pasting say what they are. macOS does not, when it fills in what is saved already.
    if (SAFARI && !e.inputType) { typed.delete(e.target); filled.add(e.target); return; }
    filled.delete(e.target);
    typed.add(e.target);
    if (e.target.type === 'password') secret.add(e.target);
    if (hint?.el === e.target && !hint.notice) close();
  }, true);
  addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && e.isTrusted) hint?.refuse();
    if (e.key === 'Enter' && e.isTrusted && e.target instanceof HTMLInputElement) keep(groupOf(e.target));
    if (e.key !== 'ArrowDown' || !e.altKey || e.metaKey || e.ctrlKey || e.shiftKey || !e.isTrusted || hint?.notice) return;
    const field = document.activeElement;
    if (!hint || hint.corner && (wantsNew(field) || toFill(field))) { // brings the button back, for example to choose another item
      filled.delete(document.activeElement);
      if (!e.repeat) offer(document.activeElement, true);
      return;
    }
    if (!hint.corner && field !== hint.el) return;
    e.preventDefault();
    e.stopImmediatePropagation();
    if (!e.repeat) hint.press();
  }, true);
  if (document.activeElement) offer(document.activeElement);
})();
