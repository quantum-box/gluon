// The file for the Chrome Web Store.
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readdirSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import test, { after } from 'node:test';
import assert from 'node:assert/strict';

const path = (name) => fileURLToPath(new URL(name, import.meta.url));
const dir = mkdtempSync(join(tmpdir(), 'gluon-store-test-'));
after(() => rmSync(dir, { recursive: true, force: true }));
const files = (folder) => readdirSync(folder, { recursive: true, withFileTypes: true }).filter((f) => f.isFile() && f.name !== '.DS_Store')
  .map((f) => join(f.parentPath, f.name).slice(folder.length + 1)).sort();

test('the file for the store differs only in whom it asks and in the key', () => {
  execFileSync(process.execPath, [path('../store.mjs'), join(dir, 'store.zip')]);
  const [made, source] = [join(dir, 'made'), path('../extension')];
  execFileSync('unzip', ['-q', join(dir, 'store.zip'), '-d', made]);
  assert.deepEqual(files(made), files(source));
  for (const name of files(source).filter((n) => !['background.js', 'manifest.json'].includes(n))) {
    assert.ok(readFileSync(join(made, name)).equals(readFileSync(join(source, name))), name);
  }
  const read = (folder, name) => readFileSync(join(folder, name), 'utf8');
  assert.equal(read(made, 'background.js'), read(source, 'background.js').replace('com.quantum_box.gluon_dev', 'com.quantum_box.gluon'));
  const { key, ...rest } = JSON.parse(read(source, 'manifest.json'));
  assert.ok(key);
  assert.deepEqual(JSON.parse(read(made, 'manifest.json')), rest);
});

test('every icon has the size that it is given for', () => {
  const { icons } = JSON.parse(readFileSync(path('../extension/manifest.json'), 'utf8'));
  for (const [size, name] of Object.entries(icons)) {
    const png = readFileSync(path(`../extension/${name}`));
    assert.deepEqual([png.readUInt32BE(16), png.readUInt32BE(20)], [Number(size), Number(size)], name);
  }
});
