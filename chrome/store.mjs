// Makes the file for the Chrome Web Store:   node chrome/store.mjs [file.zip]
// It is the extension as it is here, except that it asks the Gluon for other people, and that the store gives it its
// ID, so our own key is left out. Sends nothing anywhere; see store.md.
import { execFileSync } from 'node:child_process';
import { cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = (name) => fileURLToPath(new URL(name, import.meta.url));
const chromeName = (edition) => execFileSync('sh', ['-c', '. "$0" && printf %s "$gluon_chrome"', here('../apple/edition.sh')], { env: { ...process.env, EDITION: edition } }).toString();
const { version } = JSON.parse(readFileSync(here('extension/manifest.json'), 'utf8'));
const out = resolve(process.argv[2] ?? here(`build/Gluon-Chrome-${version}.zip`));

const work = mkdtempSync(join(tmpdir(), 'gluon-store-'));
try {
  cpSync(here('extension'), work, { recursive: true, filter: (name) => !name.endsWith('.DS_Store') });
  const change = (name, from, to) => {
    const text = readFileSync(join(work, name), 'utf8');
    if (text.split(from).length !== 2) throw new Error(`${name} has not exactly one ${from}`);
    writeFileSync(join(work, name), text.replace(from, to));
  };
  change('background.js', `'${chromeName('dev')}'`, `'${chromeName('release')}'`);
  change('manifest.json', /^ {2}"key": .*\n/m, '');
  mkdirSync(dirname(out), { recursive: true });
  rmSync(out, { force: true });
  execFileSync('zip', ['-X', '-q', '-r', out, '.'], { cwd: work });
  console.log(out);
} finally {
  rmSync(work, { recursive: true, force: true });
}
