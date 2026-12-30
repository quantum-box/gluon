// The sync server on this computer alone, as the tests use it.   node sync/start.mjs [port]
import { Miniflare } from "miniflare";
import { fileURLToPath } from "node:url";

export const start = (more = {}) =>
  new Miniflare({
    modules: true,
    modulesRoot: fileURLToPath(new URL(".", import.meta.url)),
    scriptPath: fileURLToPath(new URL("worker.js", import.meta.url)),
    cf: false, // or it asks Cloudflare where this computer is
    compatibilityDate: "2026-07-30",
    durableObjects: { GROUPS: { className: "Group", useSQLite: true } },
    host: "127.0.0.1",
    ...more,
  });

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const server = start({ port: Number(process.argv[2] ?? 8788) });
  console.log(String(await server.ready));
}
