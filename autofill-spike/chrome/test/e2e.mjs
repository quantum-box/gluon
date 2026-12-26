// Runs the real extension in a throwaway Chromium profile with a stub host that skips Touch ID.
import { createRequire } from 'node:module';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import assert from 'node:assert/strict';

const { chromium } = createRequire(process.env.PLAYWRIGHT_FROM)('playwright-core');
const root = decodeURIComponent(new URL('../../', import.meta.url).pathname);
const id = readFileSync(join(root, 'chrome/host/extension-id.txt'), 'utf8').trim();
const dir = mkdtempSync(join(tmpdir(), 'spike-'));
const calls = join(dir, 'calls.log');
const stub = join(dir, 'stub.py');
writeFileSync(stub, `#!/usr/bin/python3
import sys,struct,json
n=struct.unpack('<I',sys.stdin.buffer.read(4))[0]
r=json.loads(sys.stdin.buffer.read(n))
open(${JSON.stringify(calls)},'a').write(json.dumps(r)+'\\n')
o=json.dumps({'code':'123456'} if r['kind']=='otp' else {'user':'spike-user','password':'dummy-password-not-secret'}).encode()
sys.stdout.buffer.write(struct.pack('<I',len(o))+o)
`, { mode: 0o755 });
const profile = join(dir, 'profile');
mkdirSync(join(profile, 'NativeMessagingHosts'), { recursive: true });
writeFileSync(join(profile, 'NativeMessagingHosts/com.quantum_box.autofill_spike.json'), JSON.stringify({
  name: 'com.quantum_box.autofill_spike', description: 'stub', path: stub, type: 'stdio',
  allowed_origins: [`chrome-extension://${id}/`],
}));
const ext = join(root, 'chrome/extension');
const browser = await chromium.launchPersistentContext(profile, {
  executablePath: process.env.CHROMIUM, headless: false,
  args: ['--headless=new', `--disable-extensions-except=${ext}`, `--load-extension=${ext}`],
});
const hostCalls = () => (existsSync(calls) ? readFileSync(calls, 'utf8').trim().split('\n').map(JSON.parse) : []);
const pause = (ms) => new Promise((r) => setTimeout(r, ms));
try {
  const worker = browser.serviceWorkers()[0] ?? await browser.waitForEvent('serviceworker', { timeout: 10000 });
  assert.equal(new URL(worker.url()).host, id);
  const page = await browser.newPage();
  await page.goto('http://localhost:8765/');
  const menu = page.locator('autofill-spike-menu');

  await page.focus('#pass');
  await menu.waitFor({ timeout: 5000 });
  assert.equal(hostCalls().length, 0);
  assert.equal(await page.inputValue('#pass'), '');
  console.log('ok focus shows a candidate and releases nothing');

  assert.equal(await page.evaluate(() => document.querySelector('autofill-spike-menu').shadowRoot), null);
  await page.evaluate(() => document.querySelector('autofill-spike-menu').click());
  await pause(500);
  assert.equal(hostCalls().length, 0);
  console.log('ok page script cannot trigger a fill');

  const click = async () => { const b = await menu.boundingBox(); await page.mouse.click(b.x + 20, b.y + 15); };
  await click();
  await page.waitForFunction(() => document.getElementById('r1').textContent === '成功', null, { timeout: 5000 });
  console.log('ok password fills');
  await page.focus('#otp');
  await menu.waitFor({ timeout: 5000 });
  await click();
  await page.waitForFunction(() => document.getElementById('r2').textContent === '成功', null, { timeout: 5000 });
  console.log('ok one-time code fills');
  assert.deepEqual(hostCalls().map((c) => c.origin), ['http://localhost:8765', 'http://localhost:8765']);

  await page.goto('http://127.0.0.1:8765/embed.html');
  await page.focus('#pass');
  await pause(800);
  assert.equal(await menu.count(), 0);
  console.log('ok other site gets no candidate');
  const frame = page.frames().find((f) => f.url().startsWith('http://localhost:8765'));
  await frame.click('#pass');
  await pause(800);
  assert.equal(await frame.locator('autofill-spike-menu').count(), 0);
  assert.equal(hostCalls().length, 2);
  console.log('ok embedded frame gets no candidate');
} finally {
  await browser.close();
  rmSync(dir, { recursive: true, force: true });
}
