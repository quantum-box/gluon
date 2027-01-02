// Keeps sealed letters between a Mac and the owner's phone for a few minutes, and wakes the phone. It holds
// no key: it sees the size and the time of a letter, the address it came from, and nothing else.
import { DurableObject } from "cloudflare:workers";
import { canWake, wake } from "./push.mjs";

const LETTER_MAX = 16 * 1024;
const LETTER_LIFE = 10 * 60 * 1000;
const PHONE_LIFE = 90 * 24 * 60 * 60 * 1000; // told again whenever the app is opened
const WAKE_GAP = 3000;
const SENDER_MAX = 300; // a minute. A phone and a Mac at one address ask about 90 times while a question is open

const empty = (status) => new Response(null, { status, headers: { "cache-control": "no-store" } });

export default {
  async fetch(request, env) {
    if (new URL(request.url).pathname === "/healthz") return new Response("ok", { headers: { "cache-control": "no-store" } });
    if (new URL(request.url).pathname === "/.well-known/apple-app-site-association") return apps(env);
    // The name of a place comes from the secret in the code on the Mac's screen, so only the two of them know it.
    const found = /^\/v1\/([0-9a-f]{32})(\/phone)?$/.exec(new URL(request.url).pathname);
    if (!found) return empty(404);
    // Cloudflare's own limit counts loosely: through txcloud.app it let 1200 requests in 17 seconds pass.
    if (!(await env.PLACES.get(env.PLACES.idFromName(`from ${sender(request, env)}`)).allow())) return empty(429);
    const place = env.PLACES.get(env.PLACES.idFromName(found[1]));
    if (request.method === "GET" && !found[2]) {
      const letter = await place.take();
      return letter ? new Response(letter, { headers: { "content-type": "application/octet-stream", "cache-control": "no-store" } }) : empty(204);
    }
    if (request.method === "DELETE") {
      await (found[2] ? place.forgetPhone() : place.remove());
      return empty(204);
    }
    if (request.method !== "PUT") return empty(405);
    const body = await read(request, LETTER_MAX);
    if (!body) return empty(413);
    if (!found[2]) {
      await place.put(body);
      return empty(204);
    }
    const phone = parsePhone(body);
    if (!phone) return empty(400);
    if (!canWake(env, phone.kind)) return empty(501); // so that the app tells its owner to open it themselves
    await place.setPhone(phone);
    return empty(204);
  },
};

/**
 * Tells Apple which Mac app may use the passkeys of this domain: the one that opens Gluon (docs/adr/0016-passkey.md).
 * The team comes from the secrets, as for waking an iPhone. Without it there is no such app.
 */
function apps(env) {
  if (!env.APNS_TEAM) return empty(404);
  const id = env.EDITION === "release" ? "com.quantum-box.gluon" : "com.quantum-box.gluon-dev";
  return Response.json({ webcredentials: { apps: [`${env.APNS_TEAM}.${id}`] } }, { headers: { "cache-control": "max-age=300" } });
}

/** Behind txcloud.app everybody seems to come from its proxy, which tells the real address, and proves itself with a token. */
function sender(request, env) {
  const token = env.TXCLOUD_ORIGIN_TOKEN;
  const told = token && request.headers.get("x-txcloud-origin-token") === token && request.headers.get("x-txcloud-client-ip");
  return told || (request.headers.get("cf-connecting-ip") ?? "unknown");
}

/** Null if there is nothing or too much. Stops reading at the limit, whatever the length was said to be. */
async function read(request, max) {
  const parts = [];
  let size = 0;
  for await (const part of request.body ?? []) {
    size += part.byteLength;
    if (size > max) return null;
    parts.push(part);
  }
  return size ? new Uint8Array(await new Blob(parts).arrayBuffer()) : null;
}

function parsePhone(body) {
  try {
    const { kind, token } = JSON.parse(new TextDecoder().decode(body));
    const good = kind === "apns" ? /^[0-9a-f]{64,200}$/ : kind === "fcm" ? /^[\w:-]{20,1024}$/ : null;
    return good && typeof token === "string" && good.test(token) ? { kind, token } : null;
  } catch {
    return null;
  }
}

/** One place: at most one letter, and the phone to wake when one comes. */
export class Place extends DurableObject {
  /** Used under the name of a sender instead. In memory only, so no address is written down. */
  allow() {
    if (!(Date.now() < this.counted)) {
      [this.counted, this.seen] = [Date.now() + 60_000, 0];
      setTimeout(() => {}, 60_000); // or it is put to sleep after 10 idle seconds, and forgets the count
    }
    return ++this.seen <= SENDER_MAX;
  }

  async put(letter) {
    await this.ctx.storage.put("letter", { letter, until: Date.now() + LETTER_LIFE });
    await this.plan();
    const phone = await this.ctx.storage.get("phone");
    if (phone && phone.until > Date.now()) this.ctx.waitUntil(this.wake(phone));
  }
  async take() {
    const kept = await this.ctx.storage.get("letter");
    return kept && kept.until > Date.now() ? kept.letter : null;
  }
  async remove() {
    await this.ctx.storage.delete("letter");
    await this.plan();
  }
  async setPhone(phone) {
    await this.ctx.storage.put("phone", { ...phone, until: Date.now() + PHONE_LIFE });
    await this.plan();
  }
  async forgetPhone() {
    await this.ctx.storage.delete("phone");
    await this.plan();
  }

  /** Nothing stays for ever, also if nobody comes back. */
  async plan() {
    const all = [...(await this.ctx.storage.list()).values()].map((v) => v.until);
    if (all.length) await this.ctx.storage.setAlarm(Math.min(...all));
    else await this.ctx.storage.deleteAll();
  }
  async alarm() {
    for (const [name, value] of await this.ctx.storage.list()) if (value.until <= Date.now()) await this.ctx.storage.delete(name);
    await this.plan();
  }

  async wake(phone) {
    if (Date.now() - (this.woken ?? 0) < WAKE_GAP) return;
    this.woken = Date.now();
    try {
      const answer = await wake(this.env, phone);
      if (answer.status === 404 || answer.status === 410) await this.forgetPhone();
      else if (!answer.ok) console.error("push", phone.kind, answer.status);
    } catch (e) {
      console.error("push", phone.kind, e.name);
    }
  }
}
