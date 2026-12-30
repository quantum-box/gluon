// The texts of the Mac app: whatever the code says is in Texts.xcstrings, in every language, and nothing else is.
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { test } from 'node:test';

const folders = ['Agent', 'AgentCore', 'App', 'AutoFill', 'ChromeHost', 'ChromeHost/App', 'CLI', 'Core', 'PhoneLink', 'Updates'];
const read = (name) => readFileSync(new URL(name, import.meta.url), 'utf8');
const { strings } = JSON.parse(read('Texts.xcstrings'));
const japanese = /[\u3000-\u30ff\u4e00-\u9fff\uff00-\uffef]/;

/** Every string literal of Swift code, as Texts.swift would look it up: `%@` for each thing put into it. */
function literals(code) {
  const found = [];
  const skip = (i, inside) => {
    for (let depth = 0; i < code.length; ) {
      if (code.startsWith('//', i)) i = (code.indexOf('\n', i) + 1 || code.length + 1) - 1;
      else if (code.startsWith('/*', i)) i = code.indexOf('*/', i) + 2;
      else if (code[i] === '"') i = string(i);
      else if (inside && code[i] === ')' && depth-- === 0) return i + 1;
      else if (code[i++] === '(') depth++;
    }
    return i;
  };
  const string = (start) => {
    const quote = code.startsWith('"""', start) ? '"""' : '"';
    let i = start + quote.length, key = '', shown = '';
    while (!code.startsWith(quote, i)) {
      assert(i < code.length, 'a string without an end');
      if (code.startsWith('\\(', i)) { i = skip(i + 2, true); key += '%@'; continue; }
      const c = code[i] === '\\' ? { n: '\n', t: '\t', 0: '\0' }[code[++i]] ?? code[i] : code[i];
      // A line that ends with a backslash goes on in the next one.
      if (code[i] === '\n' && code[i - 1] === '\\') { i++; while (code[i] === ' ') i++; continue; }
      key += c === '%' ? '%%' : c;
      shown += c;
      i++;
    }
    if (quote === '"""') {
      const indent = key.slice(key.lastIndexOf('\n') + 1).length;
      key = key.split('\n').slice(1, -1).map((l) => l.slice(indent)).join('\n');
    }
    found.push({ key, shown, looked: code.slice(start - 2, start) === 'L(' && !/\w/.test(code[start - 3] ?? ' '), line: code.slice(0, start).split('\n').length });
    return i + quote.length;
  };
  skip(0, false);
  return found;
}

const all = folders.flatMap((folder) => readdirSync(new URL(`${folder}/`, import.meta.url)).filter((n) => n.endsWith('.swift'))
  .flatMap((n) => literals(read(`${folder}/${n}`)).map((l) => ({ ...l, place: `${folder}/${n}:${l.line}` }))));
/** Which things a text puts in, by number. */
const places = (text) => {
  let next = 0;
  return [...text.replaceAll('%%', '').matchAll(/%(?:(\d+)\$)?@/g)].map((m) => (m[1] ? Number(m[1]) : ++next)).sort((a, b) => a - b);
};
const forms = (l) => (l.stringUnit ? [l.stringUnit] : Object.values(l.variations.plural).map((f) => f.stringUnit));

test('the literals are read as Swift reads them', () => {
  const of = (code) => literals(code).map((l) => (l.looked ? l.key : `-${l.key}`));
  assert.deepEqual(of('L("a \\(f(")", x: (1)))% b\\n") // "no"\n/* "no" */ URL("c")'), ['-)', 'a %@%% b\n', '-c']);
  assert.deepEqual(of('L("""\n    a\n      b \\(c)\n    """)'), ['a\n  b %@']);
});

test('every text of the code is in the file, and the file has no other', () => {
  const used = new Map(all.filter((l) => l.looked).map((l) => [l.key, l.place]));
  assert.deepEqual([...used].filter(([key]) => !Object.hasOwn(strings, key)), [], 'in the code only');
  assert.deepEqual(Object.keys(strings).filter((key) => !used.has(key)), [], 'in the file only');
});

test('every text is there in Japanese, with the same things in it', () => {
  for (const [key, { localizations = {} }] of Object.entries(strings)) {
    assert(localizations.ja, `no Japanese: ${key}`);
    for (const [language, text] of Object.entries(localizations)) {
      for (const { state, value } of forms(text)) {
        assert.equal(state, 'translated', `${language}: ${key}`);
        assert(value || key === ' ', `${language}: empty: ${key}`);
        assert.deepEqual(places(value), places(key), `${language}: ${key}`);
        assert.doesNotMatch(value.replaceAll('%%', '').replace(/%(\d+\$)?@/g, ''), /%/, `${language}: ${key}`);
        if (language === 'en') assert.doesNotMatch(value, japanese, key);
      }
    }
    const plural = localizations.en?.variations?.plural;
    if (plural) assert.equal(plural.other.stringUnit.value, key, 'the code shows what is said of many');
  }
});

test('no text is left in the code in Japanese', () => {
  // Except for the quotes that a name in a question is cleaned of, and the end of a sentence.
  assert.deepEqual(all.filter((l) => japanese.test(l.shown) && !/^[「」『』。]$/.test(l.shown)).map((l) => `${l.place} ${l.shown}`), []);
});
