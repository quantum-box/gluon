// Keeps sealed letters between a Mac and the owner's phone for a few minutes, and wakes the phone. It holds
// no key: it sees the size and the time of a letter, the address it came from, and nothing else.
import { DurableObject } from "cloudflare:workers";

const LETTER_MAX = 16 * 1024;
const LETTER_LIFE = 10 * 60 * 1000;
const PHONE_LIFE = 90 * 24 * 60 * 60 * 1000; // told again whenever the app is opened
const WAKE_GAP = 3000;
const SENDER_MAX = 300; // a minute. A phone and a Mac at one address ask about 90 times while a question is open
// The locked screen shows it, so it says nothing about the question. Each phone has it in its own language:
// Apple's looks it up under these words, Google's under a name, and only if no text is sent along.
const TEXT = "Your Mac has a question for you";
const TOPIC = "com.quantum-box.gluon-dev.phone";

const empty = (status) => new Response(null, { status, headers: { "cache-control": "no-store" } });

export default {
  async fetch(request, env) {
    if (new URL(request.url).pathname === "/healthz") return new Response("ok", { headers: { "cache-control": "no-store" } });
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
    await place.setPhone(phone);
    return empty(204);
  },
};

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
      const answer = phone.kind === "fcm" ? await wakeAndroid(this.env, phone.token) : await wakeApple(this.env, phone.token);
      if (!answer) return; // not set up: the owner opens the app
      if (answer.status === 404 || answer.status === 410) await this.forgetPhone();
      else if (!answer.ok) console.error("push", phone.kind, answer.status);
    } catch (e) {
      console.error("push", phone.kind, e.name);
    }
  }
}

const encode = (data) => {
  const bytes = typeof data === "string" ? new TextEncoder().encode(data) : new Uint8Array(data);
  return btoa(String.fromCharCode(...bytes)).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "");
};
async function sign(pem, head, claims, importAs, signAs) {
  const der = Uint8Array.from(atob(pem.replace(/-----[^-]+-----|\s/g, "")), (c) => c.charCodeAt(0));
  const key = await crypto.subtle.importKey("pkcs8", der, importAs, false, ["sign"]);
  const text = `${encode(JSON.stringify(head))}.${encode(JSON.stringify(claims))}`;
  return `${text}.${encode(await crypto.subtle.sign(signAs, key, new TextEncoder().encode(text)))}`;
}

// Both services want a pass to be used again for a while, not made anew each time.
const passes = new Map();
async function pass(name, minutes, make) {
  const kept = passes.get(name);
  if (kept && kept.until > Date.now()) return kept.value;
  const value = await make();
  passes.set(name, { value, until: Date.now() + minutes * 60 * 1000 });
  return value;
}

async function wakeAndroid(env, token) {
  if (!env.FCM_ACCOUNT) return null;
  const account = JSON.parse(env.FCM_ACCOUNT);
  const access = await pass("fcm", 50, async () => {
    const now = Math.floor(Date.now() / 1000);
    const claims = { iss: account.client_email, scope: "https://www.googleapis.com/auth/firebase.messaging", aud: "https://oauth2.googleapis.com/token", iat: now, exp: now + 3600 };
    const rsa = { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" };
    const assertion = await sign(account.private_key, { alg: "RS256", typ: "JWT" }, claims, rsa, rsa.name);
    const r = await fetch(claims.aud, { method: "POST", body: new URLSearchParams({ grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer", assertion }) });
    if (!r.ok) throw new Error("no access");
    return (await r.json()).access_token;
  });
  return fetch(`https://fcm.googleapis.com/v1/projects/${account.project_id}/messages:send`, {
    method: "POST",
    headers: { authorization: `Bearer ${access}`, "content-type": "application/json" },
    body: JSON.stringify({ message: { token, notification: { title: "Gluon Dev" }, android: { priority: "high", ttl: "100s", notification: { body_loc_key: "push", channel_id: "questions", tag: "question" } } } }),
  });
}

async function wakeApple(env, token) {
  if (!env.APNS_KEY) return null;
  const ec = { name: "ECDSA", namedCurve: "P-256" };
  const bearer = await pass("apns", 40, () =>
    sign(env.APNS_KEY, { alg: "ES256", kid: env.APNS_KEY_ID }, { iss: env.APNS_TEAM, iat: Math.floor(Date.now() / 1000) }, ec, { name: "ECDSA", hash: "SHA-256" }));
  return fetch(`https://${env.APNS_HOST ?? "api.sandbox.push.apple.com"}/3/device/${token}`, {
    method: "POST",
    headers: {
      authorization: `bearer ${bearer}`, "apns-topic": TOPIC, "apns-push-type": "alert", "apns-priority": "10",
      "apns-expiration": String(Math.floor(Date.now() / 1000) + 100), "apns-collapse-id": "question",
    },
    body: JSON.stringify({ aps: { alert: { title: "Gluon Dev", body: TEXT, "loc-key": TEXT }, sound: "default" } }),
  });
}
