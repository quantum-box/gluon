// The relay on this computer alone, as the tests use it.   node relay/start.mjs [port]
import { Miniflare } from "miniflare";
import { fileURLToPath } from "node:url";

export const start = (more = {}) =>
  new Miniflare({
    modules: true,
    modulesRoot: fileURLToPath(new URL(".", import.meta.url)),
    scriptPath: fileURLToPath(new URL("worker.js", import.meta.url)),
    cf: false, // or it asks Cloudflare where this computer is
    compatibilityDate: "2026-07-30",
    durableObjects: { PLACES: { className: "Place", useSQLite: true } },
    host: "127.0.0.1",
    ...more,
  });

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const relay = start({ port: Number(process.argv[2] ?? 8787) });
  console.log(String(await relay.ready));
}
