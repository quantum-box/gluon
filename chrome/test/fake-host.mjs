// Stands in for the real host with dummy values. Usage: fake-host.mjs <folder> <caller>
// The folder holds state.json (the answers), calls.log (what was asked) and, to delay a fill, a file named hold,
// or for the other question one named hold-available.
import { appendFileSync, existsSync, readFileSync, readSync, writeSync } from 'node:fs';
import { join } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';

const [folder, caller] = process.argv.slice(2);
const read = (length) => {
  const buffer = Buffer.alloc(length);
  for (let at = 0; at < length;) at += readSync(0, buffer, at, length - at) || process.exit(1);
  return buffer;
};
const request = JSON.parse(read(read(4).readUInt32LE()));
appendFileSync(join(folder, 'calls.log'), `${JSON.stringify({ caller, ...request })}\n`);
const { state, fill, save, search, talk } = JSON.parse(readFileSync(join(folder, 'state.json')));
while (existsSync(join(folder, request.op !== 'available' ? 'hold' : 'hold-available'))) await sleep(20);
const answer = request.op === 'available' ? { state } : request.op === 'save' ? save : request.op === 'search' ? search ?? fill[request.kind] ?? { nothing: 'yes' } : fill[request.kind];
const body = Buffer.from(JSON.stringify(talk && talk !== Number(request.talk) ? (([word]) => ({ state: word, error: word }))([talk > Number(request.talk) ? 'reload' : 'update']) : answer));
const head = Buffer.alloc(4);
head.writeUInt32LE(body.length);
writeSync(1, Buffer.concat([head, body]));
