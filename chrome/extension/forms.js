// Which fields of a page are for a card or an address, and what goes into each. Runs before content.js and only reads the
// page. The names are those of HTML's autocomplete, which the app uses too.
globalThis.gluonForms = (() => {
  const plain = (text) => text.normalize('NFKC').replace(/\s+/g, ' ').trim();
  const FIELDS = 'input, select, textarea';

  // ---- The page together with what its components keep inside them (shadow DOM)

  // That of a component can be closed to the page. Only an extension can open it, and not in every browser.
  const shadowOf = (el) => el.shadowRoot
    ?? (el instanceof HTMLElement && el.localName.includes('-') ? globalThis.chrome?.dom?.openOrClosedShadowRoot?.(el) : null) ?? null;
  const CONTROLS = new Set(['input', 'select', 'textarea', 'button']);
  let seen = null; // for as long as one piece of our code runs, because looking through a long page takes a while
  const look = () => {
    if (seen) return seen;
    const now = seen = { controls: [], roots: [] };
    const walk = (root) => {
      now.roots.push(root);
      for (const el of root.querySelectorAll('*')) {
        if (CONTROLS.has(el.localName)) now.controls.push(el);
        const inside = shadowOf(el);
        if (inside) walk(inside);
      }
    };
    walk(document);
    queueMicrotask(() => { seen = null; });
    return now;
  };
  const roots = () => look().roots;
  const all = (selector) => look().controls.filter((el) => el.matches(selector));
  const hostOf = (el) => el.getRootNode().host ?? null;
  const closest = (el, selector) => el.closest(selector) ?? (hostOf(el) && closest(hostOf(el), selector));
  // The form that a component stands in is that of the fields inside it.
  const formOf = (el) => el.form ?? (hostOf(el) && closest(hostOf(el), 'form'));
  // What an element is drawn in.
  const up = (el) => el.assignedSlot ?? el.parentElement ?? hostOf(el);
  const holds = (outer, el) => { for (let e = el; e; e = up(e)) if (e === outer) return true; return false; };
  const active = () => {
    let el = document.activeElement;
    for (let next; el && (next = shadowOf(el)?.activeElement);) el = next;
    return el;
  };
  // A component that is only a field: what it says of itself counts for the field.
  const shell = (el) => { const root = el.getRootNode(); return root.host && root.querySelectorAll(FIELDS).length === 1 ? root.host : null; };
  const names = (el) => [el.name, el.id, el.placeholder, el.ariaLabel, ...shell(el) ? ['name', 'id', 'label', 'placeholder', 'aria-label'].map((a) => shell(el).getAttribute(a)) : []].join(' ');
  const autocomplete = (el) => el.autocomplete || shell(el)?.getAttribute('autocomplete') || '';

  // ---- What each field is for

  // "cardExpMonth_1" becomes "card Exp Month 1".
  const words = (el) => plain(names(el)
    .replace(/([a-z0-9])(?=[A-Z])|([A-Z])(?=[A-Z][a-z])/g, '$& ').replaceAll(/[_-]/g, ' '));
  const said = (node) => (node.nodeType === 3 ? node.data
    : node.nodeType !== 1 || node.matches('select, textarea, script, style') ? '' : [...node.childNodes].map(said).join(' '));
  // A label of its own, or the heading of its row, which may stand for several fields.
  const label = (el) => {
    const own = [...el.labels ?? []].map(said).join(' ');
    const row = plain(own) ? null : el.closest('td') ? el.closest('tr').querySelector('th') : el.closest('dd')?.previousElementSibling;
    return plain(row && !row.querySelector(FIELDS) ? said(row) : own).slice(0, 80);
  };

  const HINTS = {
    'cc-given-name': 'cc-given-name', 'cc-family-name': 'cc-family-name', 'country-name': 'country', 'tel-national': 'tel',
    'tel-area-code': 'tel', 'tel-local': 'tel', 'tel-local-prefix': 'tel', 'tel-local-suffix': 'tel', 'street-address': 'address-line1',
  };
  for (const name of ['cc-number', 'cc-name', 'cc-exp', 'cc-exp-month', 'cc-exp-year', 'cc-csc', 'name', 'given-name', 'family-name', 'organization',
    'postal-code', 'address-level1', 'address-level2', 'address-line1', 'address-line2', 'country', 'tel', 'email']) HINTS[name] = name;
  // What HTML has a name for, but we have nothing to put in.
  const OTHER = /^(username|nickname|one-time-code|(new|current)-password|cc-.*|transaction-.*|language|bday.*|sex|url|photo|impp|tel-.*|address-l.*|additional-name|honorific-.*|organization-title)$/;

  const EXPIRY = /\bexp|\bvalid (thru|until|to)\b|有効期限/i;
  const cardByName = (text) => {
    if (/\b(cvc|cvv|csc|cvn)\d?\b|security ?code|セキュリティ ?(コード|番号)/i.test(text)) return 'cc-csc';
    if (EXPIRY.test(text)) {
      const [month, year] = [/month|\bmm?\b|月/i.test(text), /year|\by{1,4}\b|年/i.test(text)];
      return month === year ? 'cc-exp' : month ? 'cc-exp-month' : 'cc-exp-year';
    }
    if (/\b(card|cc|credit card) ?(no|num|number)\b|カード ?番号/i.test(text)) return 'cc-number';
    return /card ?holder|name on (the )?card|\b(card|cc) ?name\b|カード.*名|名義/i.test(text) ? 'cc-name' : null;
  };
  // In this order: "address email" is an email, and "city name" is no name.
  const ADDRESS = [
    ['email', /e.?mail|メール/i],
    ['tel', /\btel\d?\b|telephone|\b(mobile|cell)\b|phone|電話|携帯/i],
    ['postal-code', /\b(zip|postal|post ?code)|郵便/i],
    ['address-level1', /\bpref|\b(state|province)\b|都道府県/i],
    ['address-level2', /\b(city|town|municipality)\b|市区|市町村/i],
    ['country', /\bcountry\b|(^|\s)国(名|籍|・|$|\s)/i],
    ['organization', /\b(company|organi[sz]ation)\b|会社|法人|勤務先/i],
    ['address-line2', /\b(address|addr|street)( ?line)? ?2\b|building|apartment|\bapt\b|\bsuite\b|建物|マンション|部屋|住所 ?2/i],
    ['address-line1', /\b(address|addr|street)|番地|丁目|町名|住所/i],
  ];
  const KANA = /kana|\bruby\b|かな|カナ|フリ|ふり/i;
  const FAMILY = /\b(last|family|sur) ?name|\bsei\b|姓|苗字|名字|セイ|せい/i;
  const GIVEN = /\b(first|given|fore) ?name|\bmei\b|(^|[\s(])名([\s)]|$)|メイ|めい/i;
  const nameByName = (text) => {
    const kana = KANA.test(text) ? '-kana' : '';
    if (FAMILY.test(text) !== GIVEN.test(text)) return (FAMILY.test(text) ? 'family-name' : 'given-name') + kana;
    if (kana) return 'name-kana';
    return /氏名|名前|\b(full|your|contact|recipient) ?name\b|^name\b/i.test(text) ? 'name' : null;
  };
  const addressByName = (text) => ADDRESS.find(([, pattern]) => pattern.test(text))?.[0] ?? nameByName(text);

  const hints = (el) => autocomplete(el).toLowerCase().split(/\s+/).filter((h) => h && h !== 'webauthn');
  const isField = (el) => el instanceof HTMLSelectElement || el instanceof HTMLTextAreaElement
    || el instanceof HTMLInputElement && ['text', 'email', 'tel', 'number', 'search', 'password', 'month'].includes(el.type);
  const options = (el) => [...el.options].filter((o) => !o.disabled && plain(o.text));

  // `null` for a field that is for something else.
  const partOf = (el, kind) => {
    if (!isField(el)) return null;
    const hint = hints(el).find((h) => Object.hasOwn(HINTS, h) || OTHER.test(h));
    if (hint) {
      const part = HINTS[hint];
      if (!part || part.startsWith('cc-') !== (kind === 'card')) return null;
      return part.endsWith('name') && !part.startsWith('cc-') && KANA.test(`${words(el)} ${label(el)}`) ? `${part}-kana` : part;
    }
    if (kind === 'card') {
      const part = cardByName(words(el)) ?? cardByName(`${label(el)} ${words(el)}`);
      // "Expires" over two lists: the one for the months has twelve.
      return part === 'cc-exp' && el instanceof HTMLSelectElement
        ? options(el).length <= 13 && options(el).some((o) => /^0?1(\D|$)/.test(plain(o.text)) || /^jan/i.test(plain(o.text))) ? 'cc-exp-month' : 'cc-exp-year' : part;
    }
    if (el.type === 'password' || cardByName(`${label(el)} ${words(el)}`)) return null;
    const [seen, own] = [addressByName(label(el)), addressByName(words(el))];
    // A heading can stand for all of a name or an address, whose fields then say more.
    const part = ['name', 'name-kana', 'address-line1'].includes(seen) && own && !(seen === 'name-kana' && !own.endsWith('-kana')) || own && own === `${seen}-kana` ? own : seen ?? own;
    return part ?? (el.type === 'email' ? 'email' : null);
  };

  // Of a form that asks for the same twice, such as where to send it and where to send the bill, only the part around `el`.
  // `split`: this page is a frame of a payment service, which may hold one field of the card, and others the rest.
  const sectionOf = (el, kind, split = false) => {
    const form = formOf(el);
    const there = all(FIELDS).filter((f) => formOf(f) === form && f.checkVisibility({ visibilityProperty: true }));
    const meant = there
      .map((f) => ({ el: f, part: partOf(f, kind), scope: hints(f).filter((h) => !Object.hasOwn(HINTS, h) && !['on', 'off'].includes(h)).join(' ') })).filter((f) => f.part);
    const sections = [];
    let last = null;
    for (const f of meant) {
      const current = sections.at(-1);
      if (!current || f.scope !== last.scope || f.part !== last.part && current.some((g) => g.part === f.part)) sections.push([f]);
      else current.push(f);
      last = f;
    }
    const section = sections.find((s) => s.some((f) => f.el === el));
    if (!section) return null;
    const parts = new Set(section.map((f) => f.part));
    const hinted = section.some((f) => hints(f.el).includes('cc-number'));
    // A "card number" may be that of a library or a bank, whose card is no credit card. A store's list of prefectures or a
    // newsletter is no address.
    const fits = kind === 'card'
      ? hinted || split && (section.some((f) => hints(f.el).some((h) => h.startsWith('cc-')))
        || ['cc-exp', 'cc-csc'].includes(section[0].part) && there.filter((f) => f.getBoundingClientRect().width >= 20).length === 1)
        || parts.has('cc-number') && ['cc-exp', 'cc-exp-month', 'cc-exp-year'].some((p) => parts.has(p))
      : ['postal-code', 'address-level1', 'address-level2', 'address-line1', 'address-line2'].filter((p) => parts.has(p)).length >= 2;
    if (!fits) return null;
    // Fields of the same part that stand beside each other share it.
    return section.map((f, i) => {
      let from = i;
      while (section[from - 1]?.part === f.part) from--;
      let to = i;
      while (section[to]?.part === f.part) to++;
      return { ...f, at: i - from, of: section.slice(from, to).map((g) => g.el) };
    });
  };

  // ---- What goes in

  const digits = (text) => plain(text).replace(/\D/g, '');
  const about = (el) => plain([el.placeholder, label(el), el.title].join(' '));
  const room = (el) => (el.maxLength > 0 ? el.maxLength : Infinity);
  const hiragana = (text) => text.replace(/[ァ-ヶ]/g, (c) => String.fromCharCode(c.charCodeAt(0) - 0x60));

  const month = (el, n) => {
    if (!(el instanceof HTMLSelectElement)) return String(n).padStart(2, '0');
    const names = ['en', document.documentElement.lang || 'en'].flatMap((l) => { try { return [new Intl.DateTimeFormat(l, { month: 'short', timeZone: 'UTC' }).format(Date.UTC(2000, n - 1))]; } catch { return []; } })
      .map((m) => m.toLowerCase().replace(/\.$/, ''));
    const number = (text) => Number(/\d+/.exec(plain(text))?.[0] ?? NaN);
    return (options(el).find((o) => number(o.text) === n) ?? options(el).find((o) => names.some((m) => plain(o.text).toLowerCase().startsWith(m)))
      ?? options(el).find((o) => number(o.value) === n))?.value;
  };
  const year = (el, y) => {
    if (el instanceof HTMLSelectElement) {
      const same = (text) => { const n = /\d+/.exec(plain(text))?.[0]; return n === y || n === y.slice(2); };
      return (options(el).find((o) => same(o.text)) ?? options(el).find((o) => same(o.value)))?.value;
    }
    return room(el) < 4 || /(^|[^y])yy([^y]|$)|下2桁/i.test(about(el)) ? y.slice(2) : y;
  };
  const expiry = (el, m, y) => {
    if (el.type === 'month') return `${y}-${m}`;
    const shape = /(m{1,2}|月)(\s*[/\-.]?\s*)(y{4}|y{2}|年)|(y{4}|y{2}|年)(\s*[/\-.]?\s*)(m{1,2}|月)/i.exec(about(el));
    if (shape) {
      const long = (shape[3] ?? shape[4]).length === 4;
      const text = shape[1] ? m + shape[2] + (long ? y : y.slice(2)) : (long ? y : y.slice(2)) + shape[5] + m;
      if (text.length <= room(el)) return text;
    }
    return room(el) === 4 ? m + y.slice(2) : room(el) === 6 ? m + y : room(el) === 7 && !shape ? `${m}/${y}` : `${m}/${y.slice(2)}`;
  };

  // A phone number in the three parts it is written in. Without any, those of Japan.
  const phoneParts = (tel) => {
    const own = plain(tel).replace(/^\+81[-\s]*(\(0\))?/, '0').split(/\D+/).filter(Boolean);
    if (own.length === 3) return own;
    const all = own.join('');
    const cut = (a, b) => [all.slice(0, a), all.slice(a, a + b), all.slice(a + b)];
    return all.length === 11 ? cut(3, 4) : /^0[36]/.test(all) ? cut(2, 4) : cut(3, 3);
  };
  const share = (text, { of, at }) => {
    const sizes = of.map((f) => (Number.isFinite(room(f)) ? room(f) : Math.ceil(text.length / of.length)));
    const start = sizes.slice(0, at).reduce((a, b) => a + b, 0);
    return text.slice(start, start + sizes[at]);
  };

  // A region of the world by any of its names, in the languages that our users write them in.
  const countryNames = (text) => {
    const names = ['en', 'ja'].map((l) => new Intl.DisplayNames([l], { type: 'region', fallback: 'none' }));
    const same = (a) => a?.toLowerCase() === text.toLowerCase();
    const letters = [...'ABCDEFGHIJKLMNOPQRSTUVWXYZ'];
    for (const code of letters.flatMap((a) => letters.map((b) => a + b))) {
      const all = [code, ...names.map((n) => n.of(code))];
      if (all[1] && all.some(same)) return all;
    }
    return [text];
  };
  const REGION = /(?<=^(東京|大阪|京都|.{2,3}))[都府県]$/;
  const option = (el, wanted) => {
    const same = (text) => wanted.some((w) => plain(text).toLowerCase().replace(REGION, '') === plain(w).toLowerCase().replace(REGION, ''));
    return (options(el).find((o) => same(o.text)) ?? options(el).find((o) => same(o.value)))?.value;
  };

  // Where a form has no field for some part of the address, that part goes into the next field that takes one.
  const LINES = ['address-level1', 'address-level2', 'address-line1', 'address-line2'];
  const lines = (section, part, all) => {
    const there = LINES.filter((p) => section.some((f) => f.part === p));
    const own = there.indexOf(part);
    const from = own ? LINES.indexOf(there[own - 1]) + 1 : 0;
    const to = own === there.length - 1 ? LINES.length : LINES.indexOf(part) + 1;
    const field = section.find((f) => f.part === part);
    // Some pages find the beginning by the postal code, and show it as plain text.
    const only = part === 'address-line1' && /番地|丁目/.test(about(field.el)) && !/住所/.test(about(field.el)) ? LINES.indexOf(part) : from;
    const mine = LINES.slice(only, to).filter((p) => all[p]);
    if (mine.some((p) => /[\u3040-\u30ff\u4e00-\u9fff]/.test(all[p]))) return mine.map((p, i) => (p === 'address-line2' && i ? ' ' : '') + all[p]).join('');
    return mine.sort((a, b) => (a.includes('level') - b.includes('level')) || (a.includes('level') ? b.localeCompare(a) : a.localeCompare(b))).map((p) => all[p]).join(', ');
  };

  const valueFor = (section, field, all) => {
    const { el, part, at, of } = field;
    const text = all[part] ?? '';
    const choice = el instanceof HTMLSelectElement;
    const [m, y] = [all['cc-exp-month'], all['cc-exp-year']];
    switch (part) {
      case 'cc-number': return of.length > 2 ? share(text, field) : text;
      case 'cc-given-name': return (all['cc-name'] ?? '').split(' ').slice(0, -1).join(' ');
      case 'cc-family-name': return (all['cc-name'] ?? '').split(' ').at(-1);
      case 'cc-exp-month': return m && month(el, Number(m));
      case 'cc-exp-year': return y && year(el, y);
      case 'cc-exp': return !m || !y ? null : of.length === 2 ? (at ? year(el, y) : month(el, Number(m))) : expiry(el, m, y);
      case 'name': case 'name-kana': {
        const kana = part === 'name' ? '' : '-kana';
        const full = of.length === 2 ? all[(at ? 'given-name' : 'family-name') + kana] ?? '' : text;
        return kana && !/カナ/.test(about(el)) && /[ぁ-ん]{2}/.test(about(el)) ? hiragana(full) : full;
      }
      case 'family-name-kana': case 'given-name-kana':
        return !/セイ|メイ|カナ/.test(about(el)) && /[ぁ-ん]{2}/.test(about(el)) ? hiragana(text) : text;
      case 'postal-code': {
        const code = digits(text);
        if (of.length === 2) return code.length === 7 ? (at ? code.slice(3) : code.slice(0, 3)) : at ? '' : text;
        if (/^\d{3}-?\d{4}$/.test(plain(text))) {
          if (room(el) === 7 || el.type === 'number' || /ハイフン(なし|無し|不要|を?(入れず|除))/.test(about(el)) || /(^|\D)\d{7}(\D|$)/.test(about(el))) return code;
          return /\d{3}-\d{4}/.test(about(el)) ? `${code.slice(0, 3)}-${code.slice(3)}` : plain(text);
        }
        return text;
      }
      case 'tel': {
        if (!text) return '';
        if (of.length === 3) return phoneParts(text)[at];
        const short = phoneParts(text).join('');
        return el.type === 'number' || text.length > room(el) || /ハイフン(なし|無し|不要|を?(入れず|除))/.test(about(el)) || /(^|\D)\d{10,11}(\D|$)/.test(about(el)) ? short : text;
      }
      case 'country': return text && (choice ? option(el, countryNames(plain(text))) : text);
      case 'address-level1': case 'address-level2': case 'address-line2':
        return choice ? text && option(el, [text]) : lines(section, part, all);
      case 'address-line1':
        if (of.length > 1) return at === 0 ? lines([...section, { part: 'address-line2' }], part, all) : at === 1 ? all['address-line2'] ?? '' : '';
        return lines(section, part, all);
      default: return text;
    }
  };
  // Null for what does not go into this field: cut off, it would be something else.
  const value = (section, field, all) => {
    const v = valueFor(section, field, all);
    return v && (field.el instanceof HTMLSelectElement || v.length <= room(field.el)) ? v : null;
  };

  return { sectionOf, value, all, roots, shadowOf, formOf, closest, up, holds, active, names, autocomplete };
})();
