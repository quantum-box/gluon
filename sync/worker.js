// Keeps the sealed messages of devices that share a vault, in one order. It holds no key and checks no
// signature: the devices do that, and notice if it changes, mixes or leaves out a message. It sees how many
// devices there are, when they write and how much, and the addresses they come from.
import { DurableObject } from "cloudflare:workers";

const MESSAGE_MAX = 1_318_912; // as in crates/vault-sync
const REQUEST_MAX = 8 * 1024 * 1024;
const ANSWER_MAX = 4 * 1024 * 1024; // the rest is asked for again
const GROUP_MAX = 256 * 1024 * 1024;
const DEVICES_MAX = 32;
const SENDER_MAX = 300; // requests a minute
const BOX_MAX = 4096;
const MISS_MAX = 10; // wrong passwords an hour for one box
const NEW_MAX = 20; // new groups a day from one address

const answer = (status, count, body = null) =>
  new Response(body, { status, headers: { "cache-control": "no-store", "content-type": "application/octet-stream", ...(count === undefined ? {} : { "x-count": String(count) }) } });

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === "/healthz") return new Response("ok", { headers: { "cache-control": "no-store" } });
    const found = /^\/v1\/(box\/)?([0-9a-f]{64})$/.exec(url.pathname);
    if (!found) return answer(404);
    const from = env.GROUPS.get(env.GROUPS.idFromName(`from ${sender(request, env)}`));
    if (!(await from.allow())) return answer(429);
    const pass = /^Bearer ([0-9a-f]{64})$/.exec(request.headers.get("authorization") ?? "");
    if (!pass) return answer(401);
    const who = hex(await crypto.subtle.digest("SHA-256", Uint8Array.from(pass[1].match(/../g), (b) => parseInt(b, 16))));
    if (found[1]) return box(request, url, env.GROUPS.get(env.GROUPS.idFromName(`box ${found[2]}`)), from, who);
    const group = env.GROUPS.get(env.GROUPS.idFromName(`group ${found[2]}`));

    if (request.method === "DELETE") return answer(await group.remove(who));
    const at = /^\?at=(0|[1-9][0-9]{0,8})$/.exec(url.search);
    if (!at) return answer(400);
    if (request.method === "GET") {
      const { status, count, body } = await group.read(who, Number(at[1]));
      return answer(status, count, body);
    }
    if (request.method !== "POST") return answer(405);

    const list = request.headers.get("x-access");
    const access = list === null ? null : parseAccess(list);
    if (access === undefined) return answer(400);
    const body = await read(request, REQUEST_MAX);
    if (body === null) return answer(413);
    const messages = split(body);
    if (!messages) return answer(400);
    let { status, count } = await group.append(who, Number(at[1]), messages, access, false);
    // Only a group that does not exist yet costs its founder something.
    if (status === 404 && at[1] === "0" && access) {
      if (!(await from.allowNew())) return answer(429);
      ({ status, count } = await group.append(who, 0, messages, access, true));
    }
    return answer(status, count);
  },
};

/** One sealed box, named after a key that only its owner has. Who may get it and who may replace it are different passwords. */
async function box(request, url, kept, from, who) {
  if (url.search) return answer(400);
  if (request.method === "GET") {
    const { status, body } = await kept.getBox(who);
    return answer(status, undefined, body);
  }
  if (request.method === "DELETE") return answer(await kept.removeBox(who));
  if (request.method !== "PUT") return answer(405);
  const fetch = /^[0-9a-f]{64}$/.exec(request.headers.get("x-fetch") ?? "");
  if (!fetch || fetch[0] === who) return answer(400);
  const body = await read(request, BOX_MAX);
  if (body === null) return answer(413);
  if (!body.length) return answer(400);
  let status = await kept.putBox(who, fetch[0], body, false);
  if (status === 404) status = (await from.allowNew()) ? await kept.putBox(who, fetch[0], body, true) : 429;
  return answer(status);
}

const hex = (buffer) => [...new Uint8Array(buffer)].map((b) => b.toString(16).padStart(2, "0")).join("");

/** Behind txcloud.app everybody seems to come from its proxy, which tells the real address, and proves itself with a token. */
function sender(request, env) {
  const token = env.TXCLOUD_ORIGIN_TOKEN;
  const told = token && request.headers.get("x-txcloud-origin-token") === token && request.headers.get("x-txcloud-client-ip");
  return told || (request.headers.get("cf-connecting-ip") ?? "unknown");
}

/** Who is let in from now on: digests of their passwords, each with r, w or m for reading, writing and managing. */
function parseAccess(list) {
  const all = list.split(",").map((one) => /^([rwm]):([0-9a-f]{64})$/.exec(one));
  if (all.length > DEVICES_MAX || all.includes(null) || !all.some((one) => one[1] === "m")) return undefined;
  const access = new Map(all.map((one) => [one[2], one[1]]));
  return access.size === all.length ? Object.fromEntries(access) : undefined;
}

/** Null if it is too much. Stops reading at the limit, whatever the length was said to be. */
async function read(request, max) {
  const parts = [];
  let size = 0;
  for await (const part of request.body ?? []) {
    size += part.byteLength;
    if (size > max) return null;
    parts.push(part);
  }
  return new Uint8Array(await new Blob(parts).arrayBuffer());
}

/** Each message has its length in front, in four bytes. */
function split(body) {
  const view = new DataView(body.buffer, body.byteOffset, body.byteLength);
  const messages = [];
  for (let at = 0; at < body.length; ) {
    if (at + 4 > body.length) return null;
    const size = view.getUint32(at);
    if (!size || size > MESSAGE_MAX || at + 4 + size > body.length) return null;
    messages.push(body.slice(at + 4, at + 4 + size));
    at += 4 + size;
  }
  return messages.length ? messages : null;
}

function join(messages) {
  const out = new Uint8Array(messages.reduce((n, m) => n + 4 + m.byteLength, 0));
  let at = 0;
  for (const m of messages) {
    new DataView(out.buffer).setUint32(at, m.byteLength);
    out.set(new Uint8Array(m), at + 4);
    at += 4 + m.byteLength;
  }
  return out;
}

const same = (a, b) => a.byteLength === b.byteLength && new Uint8Array(a).every((x, i) => x === b[i]);

/** The messages of one group, in the order they were taken. Nothing is ever changed or taken out alone. */
export class Group extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.sql = ctx.storage.sql;
  }

  exists() {
    return this.sql.exec("SELECT 1 FROM sqlite_master WHERE name = 'message'").toArray().length > 0;
  }
  create() {
    this.sql.exec("CREATE TABLE message (at INTEGER PRIMARY KEY, body BLOB NOT NULL)");
    this.sql.exec("CREATE TABLE access (who TEXT PRIMARY KEY, may TEXT NOT NULL)");
  }
  may(who) {
    return this.sql.exec("SELECT may FROM access WHERE who = ?", who).toArray()[0]?.may;
  }
  count() {
    return this.sql.exec("SELECT COUNT(*) AS n FROM message").one().n;
  }

  /** Adds them all or none, and only for someone who knows everything before. */
  append(who, at, messages, access, create) {
    return this.ctx.storage.transactionSync(() => {
      if (!this.exists()) {
        if (!create) return { status: 404 };
        if (access[who] !== "m") return { status: 403 };
        this.create();
      } else {
        const may = this.may(who);
        if (!may || may === "r" || (access && may !== "m")) return { status: 403 };
      }
      const count = this.count();
      if (at < count) {
        // The answer to the same request may have been lost.
        const kept = this.sql.exec("SELECT body FROM message WHERE at >= ? AND at < ? ORDER BY at", at, at + messages.length).toArray();
        const again = kept.length === messages.length && kept.every((k, i) => same(k.body, messages[i]));
        return { status: again ? 200 : 409, count };
      }
      if (at > count) return { status: 409, count };
      const size = messages.reduce((n, m) => n + m.byteLength, 0);
      if (this.sql.databaseSize + size > GROUP_MAX) return { status: 507, count };
      messages.forEach((m, i) => this.sql.exec("INSERT INTO message VALUES (?, ?)", at + i, m));
      if (access) {
        this.sql.exec("DELETE FROM access");
        for (const [one, may] of Object.entries(access)) this.sql.exec("INSERT INTO access VALUES (?, ?)", one, may);
      }
      return { status: 200, count: count + messages.length };
    });
  }

  read(who, at) {
    if (!this.exists()) return { status: 404 };
    if (!this.may(who)) return { status: 403 };
    // A device that has more than is here saw messages that were lost. Without this it would hear "nothing new" for ever.
    if (at > this.count()) return { status: 404 };
    const messages = [];
    let size = 0;
    for (const { body } of this.sql.exec("SELECT body FROM message WHERE at >= ? ORDER BY at", at)) {
      size += 4 + body.byteLength;
      if (messages.length && size > ANSWER_MAX) break;
      messages.push(body);
    }
    return { status: 200, count: this.count(), body: join(messages) };
  }

  async remove(who) {
    if (!this.exists()) return 404;
    if (this.may(who) !== "m") return 403;
    await this.ctx.storage.deleteAll();
    return 204;
  }

  // These are used under the name of a box instead.
  async getBox(who) {
    const kept = await this.ctx.storage.get("box");
    if (!kept) return { status: 404 };
    const now = Date.now();
    const misses = kept.misses?.until > now ? kept.misses : { count: 0, until: now + 60 * 60 * 1000 };
    // Also for the right one, or it would tell them apart.
    if (misses.count >= MISS_MAX) return { status: 429 };
    if (kept.fetch === who) return { status: 200, body: kept.body };
    await this.ctx.storage.put("box", { ...kept, misses: { ...misses, count: misses.count + 1 } });
    return { status: 404 };
  }
  async putBox(who, fetch, body, create) {
    const kept = await this.ctx.storage.get("box");
    if (!kept && !create) return 404;
    if (kept && kept.write !== who) return 403;
    await this.ctx.storage.put("box", { write: who, fetch, body, misses: kept?.misses });
    return 200;
  }
  async removeBox(who) {
    const kept = await this.ctx.storage.get("box");
    if (!kept) return 404;
    if (kept.write !== who) return 403;
    await this.ctx.storage.deleteAll();
    return 204;
  }

  // The rest is used under the name of a sender instead. The name is a digest, and what is kept goes after a day.
  allow() {
    if (!(Date.now() < this.counted)) {
      [this.counted, this.seen] = [Date.now() + 60_000, 0];
      setTimeout(() => {}, 60_000); // or it is put to sleep after 10 idle seconds, and forgets the count
    }
    return ++this.seen <= SENDER_MAX;
  }
  async allowNew() {
    const kept = await this.ctx.storage.get("new");
    const now = kept && kept.until > Date.now() ? kept : { count: 0, until: Date.now() + 24 * 60 * 60 * 1000 };
    if (now.count >= NEW_MAX) return false;
    await this.ctx.storage.put("new", { ...now, count: now.count + 1 });
    await this.ctx.storage.setAlarm(now.until);
    return true;
  }
  async alarm() {
    await this.ctx.storage.deleteAll();
  }
}
