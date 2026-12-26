// Rejection cases only: these must be refused before any Touch ID prompt appears.
import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import assert from 'node:assert/strict';

const root = new URL('../../', import.meta.url);
const id = readFileSync(new URL('chrome/host/extension-id.txt', root), 'utf8').trim();
const host = decodeURIComponent(new URL('build/autofill-spike-host', root).pathname);
const good = `chrome-extension://${id}/`;

const call = (caller, body, length) => {
  const json = Buffer.from(typeof body === 'string' ? body : JSON.stringify(body));
  const head = Buffer.alloc(4);
  head.writeUInt32LE(length ?? json.length);
  const out = spawnSync(host, caller ? [caller] : [], { input: Buffer.concat([head, json]), timeout: 5000 });
  assert.equal(out.error, undefined);
  return JSON.parse(out.stdout.subarray(4).toString());
};

const ok = { origin: 'http://localhost:8765', kind: 'password' };
const cases = {
  'another extension': ['chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/', ok],
  'no caller': [null, ok],
  'different host': [good, { ...ok, origin: 'http://127.0.0.1:8765' }],
  'lookalike host': [good, { ...ok, origin: 'http://localhost.example.com:8765' }],
  'different port': [good, { ...ok, origin: 'http://localhost:9999' }],
  'unknown kind': [good, { ...ok, kind: 'all' }],
  'broken JSON': [good, '{'],
  'oversized length': [good, ok, 5_000_000],
};
for (const [name, args] of Object.entries(cases)) {
  test(`host denies: ${name}`, () => assert.deepEqual(call(...args), { error: 'denied' }));
}
