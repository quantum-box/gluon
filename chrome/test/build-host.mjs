// Compiles the Swift host for the tests, without a signature. Needs only the Swift compiler.
import { execFileSync } from 'node:child_process';
import { readdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const apple = fileURLToPath(new URL('../../apple/', import.meta.url));
const sources = (folder) => readdirSync(folder).filter((name) => name.endsWith('.swift')).map((name) => join(folder, name));

// host: exactly what is shipped, except the signature. standIn: the same code with an agent that only plays one.
export function buildHost(dir) {
  const swiftc = (...rest) => execFileSync('xcrun', ['swiftc', '-swift-version', '6', '-warnings-as-errors', '-package-name', 'gluon',
    '-target', 'arm64-apple-macosx15.0', '-module-cache-path', join(dir, 'cache'), ...rest], { cwd: dir, stdio: ['ignore', 'inherit', 'inherit'] });
  swiftc('-parse-as-library', '-emit-library', '-static', '-emit-module', '-module-name', 'GluonCore', '-o', 'libGluonCore.a', ...sources(join(apple, 'Core')));
  const plist = join(dir, 'Info.plist');
  writeFileSync(plist, '<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.quantum-box.gluon-dev.chrome-host</string><key>CFBundleVersion</key><string>1</string></dict></plist>');
  const link = ['-I', dir, '-L', dir, '-lGluonCore'];
  const host = join(dir, 'gluon-chrome-host');
  const standIn = join(dir, 'stand-in');
  swiftc(...link, '-module-name', 'gluon_chrome_host', '-o', host, ...sources(join(apple, 'ChromeHost')),
    '-Xlinker', '-sectcreate', '-Xlinker', '__TEXT', '-Xlinker', '__info_plist', '-Xlinker', plist);
  swiftc(...link, '-module-name', 'stand_in', '-o', standIn, join(apple, 'ChromeHost/Host.swift'), join(apple, 'ChromeHost/App/ChromeSetup.swift'),
    fileURLToPath(new URL('host/main.swift', import.meta.url)));
  return { host, standIn };
}
