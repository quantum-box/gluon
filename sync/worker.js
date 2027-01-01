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
const KEEP_MAX = 100_000; // commits that stay when the others go

// What a device that knows nothing of gaps gets in place of a row with gaps: a message of a later format, so
// that it says it is too old, and not that something is missing.
const TOO_NEW = Uint8Array.of(0xa5, 0x00, 0x01);
// How every commit begins, as in crates/vault-sync/src/wire.rs: five fields, format 0, suite 1, kind 2.
const COMMIT = Uint8Array.of(0xa5, 0x00, 0x00, 0x01, 0x01, 0x02, 0x02);
// The first bytes of an answer with places. An answer without them begins with the length of a message, which
// is never so large.
const WITH_PLACES = 0x474c5332;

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
    const at = /^\?at=(0|[1-9][0-9]{0,8})(?:&(v=2)|&keep=(0|[1-9][0-9]{0,5}))?$/.exec(url.search);
    if (!at || (at[2] && request.method !== "GET") || (at[3] && request.method !== "POST")) return answer(400);
    if (request.method === "GET") {
      const { status, count, body } = await group.read(who, Number(at[1]), Boolean(at[2]));
      return answer(status, count, body);
    }
    if (request.method !== "POST") return answer(405);

    const list = request.headers.get("x-access");
    const access = list === null ? null : parseAccess(list);
    if (access === undefined) return answer(400);
    const body = await read(request, REQUEST_MAX);
    if (body === null) return answer(413);
    if (at[3]) {
      const size = Number(at[3]);
      const [keep, messages] = [places(body, size, Number(at[1])), split(body.subarray(4 * size))];
      if (access || size > KEEP_MAX || !keep || messages?.length !== 1) return answer(400);
      const { status, count } = await group.tidy(who, Number(at[1]), messages[0], keep);
      return answer(status, count);
    }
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

/** The places of messages before `end`, each in four bytes, the lowest first. */
function places(body, size, end) {
  if (4 * size > body.length) return null;
  const view = new DataView(body.buffer, body.byteOffset, body.byteLength);
  const all = Array.from({ length: size }, (_, i) => view.getUint32(4 * i));
  return all.every((at, i) => at < end && (i === 0 || at > all[i - 1])) ? all : null;
}

const numbers = (...all) => {
  const out = new DataView(new ArrayBuffer(4 * all.length));
  all.forEach((n, i) => out.setUint32(4 * i, n));
  return new Uint8Array(out.buffer);
};

function concat(parts) {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.byteLength, 0));
  let at = 0;
  for (const p of parts) {
    out.set(p, at);
    at += p.byteLength;
  }
  return out;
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

/**
 * The messages of one group, in the order they were taken. None is ever changed, and each keeps its place. Old
 * ones go only together, when a device that manages the others names those that stay.
 */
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
    return this.sql.exec("SELECT COALESCE(MAX(at) + 1, 0) AS n FROM message").one().n;
  }
  /** Before this place some are gone. The message there tells which stayed, sealed for the devices. */
  base() {
    // Groups from before this was possible have neither table.
    this.sql.exec("CREATE TABLE IF NOT EXISTS base (at INTEGER NOT NULL)");
    this.sql.exec("CREATE TABLE IF NOT EXISTS able (who TEXT PRIMARY KEY)");
    return this.sql.exec("SELECT at FROM base").toArray()[0]?.at ?? 0;
  }
  /** Whether these messages are here already: the answer to the same request may have been lost. */
  again(at, messages) {
    const kept = this.sql.exec("SELECT body FROM message WHERE at >= ? AND at < ? ORDER BY at", at, at + messages.length).toArray();
    return kept.length === messages.length && kept.every((k, i) => same(k.body, messages[i]));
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
      if (at < count) return { status: this.again(at, messages) ? 200 : 409, count };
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

  /**
   * Adds one message and takes out every commit before it that is not in `keep`, both or neither. The lists of
   * devices and their keys all stay. That nothing was taken out wrongly is for the devices to check.
   */
  tidy(who, at, message, keep) {
    const full = new Error("full");
    try {
      return this.ctx.storage.transactionSync(() => {
        if (!this.exists()) return { status: 404 };
        if (this.may(who) !== "m") return { status: 403 };
        const count = this.count();
        if (at !== count) return { status: at < count && this.again(at, [message]) ? 200 : 409, count };
        this.base();
        const stays = new Set(keep);
        const commits = this.sql.exec("SELECT at FROM message WHERE substr(body, 1, ?) = ?", COMMIT.length, COMMIT).toArray();
        for (const one of commits) if (!stays.has(one.at)) this.sql.exec("DELETE FROM message WHERE at = ?", one.at);
        if (this.sql.databaseSize + message.byteLength > GROUP_MAX) throw full;
        this.sql.exec("INSERT INTO message VALUES (?, ?)", at, message);
        this.sql.exec("DELETE FROM base");
        this.sql.exec("INSERT INTO base VALUES (?)", at);
        return { status: 200, count: count + 1 };
      });
    } catch (e) {
      if (e !== full) throw e;
      return { status: 507, count: this.count() };
    }
  }

  /** `gaps`: the device understands that some are gone. It is told of the others that do, and how much room is left. */
  read(who, at, gaps) {
    if (!this.exists()) return { status: 404 };
    if (!this.may(who)) return { status: 403 };
    // A device that has more than is here saw messages that were lost. Without this it would hear "nothing new" for ever.
    const count = this.count();
    if (at > count) return { status: 404 };
    const base = this.base();
    if (!gaps && at < base) return { status: 200, count, body: join([TOO_NEW]) };
    const head = [];
    if (gaps) {
      this.sql.exec("INSERT OR IGNORE INTO able VALUES (?)", who);
      const able = this.sql.exec("SELECT who FROM able WHERE who IN (SELECT who FROM access) ORDER BY who").toArray();
      head.push(numbers(WITH_PLACES, base, count, this.sql.databaseSize, GROUP_MAX, able.length));
      for (const one of able) head.push(Uint8Array.from(one.who.match(/../g), (b) => parseInt(b, 16)));
    }
    const messages = [];
    const each = gaps ? 8 : 4;
    let size = head.reduce((n, p) => n + p.byteLength, 0);
    for (const one of this.sql.exec("SELECT at, body FROM message WHERE at >= ? ORDER BY at", at)) {
      size += each + one.body.byteLength;
      if (messages.length && size > ANSWER_MAX) break;
      messages.push(one);
    }
    if (!gaps) return { status: 200, count, body: join(messages.map((m) => m.body)) };
    return { status: 200, count, body: concat([...head, ...messages.flatMap((m) => [numbers(m.at, m.body.byteLength), new Uint8Array(m.body)])]) };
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
