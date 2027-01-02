import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { after, before, test } from "node:test";
import { start } from "./start.mjs";

let server, url, address = 0;
before(async () => { server = start({ bindings: { TXCLOUD_ORIGIN_TOKEN: "door" } }); url = await server.ready; });
after(() => server.dispose());

const device = () => { const pass = randomBytes(32); return { pass: pass.toString("hex"), who: createHash("sha256").update(pass).digest("hex") }; };
const frames = (...all) => Buffer.concat(all.flatMap((m) => { const b = Buffer.from(m), n = Buffer.alloc(4); n.writeUInt32BE(b.length); return [n, b]; }));
const unframe = (b) => { const out = []; for (let at = 0; at < b.length; ) { const n = b.readUInt32BE(at); out.push(b.subarray(at + 4, at + 4 + n).toString()); at += 4 + n; } return out; };
const access = (roles) => Object.entries(roles).map(([may, d]) => [d].flat().map((x) => `${may}:${x.who}`)).flat().join(",");

// A new connection each time: on a slow computer, one is used again just as the server closes it after 5 idle seconds.
async function call(group, d, method, at, body, roles, from = `10.0.0.${++address % 250}`) {
  const headers = { connection: "close", "x-txcloud-origin-token": "door", "x-txcloud-client-ip": from };
  if (d) headers.authorization = `Bearer ${d.pass}`;
  if (roles) headers["x-access"] = typeof roles === "string" ? roles : access(roles);
  const r = await fetch(new URL(`/v1/${group}${at === undefined ? "" : `?at=${at}`}`, url), { method, headers, body });
  return { status: r.status, count: r.headers.get("x-count"), body: Buffer.from(await r.arrayBuffer()) };
}
const add = async (g, d, at, messages, roles) => { const r = await call(g, d, "POST", at, frames(...messages), roles); return [r.status, r.count]; };
const get = async (g, d, at = 0) => { const r = await call(g, d, "GET", at); return r.status === 200 ? unframe(r.body) : r.status; };
const name = () => randomBytes(32).toString("hex");

test("messages keep the order in which they were taken", async () => {
  const [g, mac, phone] = [name(), device(), device()];
  assert.deepEqual(await add(g, mac, 0, ["list", "keys"], { m: mac, w: phone }), [200, "2"]);
  assert.deepEqual(await add(g, phone, 2, ["one"]), [200, "3"]);
  assert.deepEqual(await get(g, mac), ["list", "keys", "one"]);
  assert.deepEqual(await get(g, mac, 2), ["one"]);
  assert.deepEqual(await get(g, mac, 3), []);
  assert.equal(await get(g, mac, 4), 404); // whoever has more than that saw something that is lost
});

test("only someone who has seen everything can add, and a repeated request adds nothing", async () => {
  const [g, mac] = [name(), device()];
  await add(g, mac, 0, ["a"], { m: mac });
  assert.deepEqual(await add(g, mac, 1, ["b", "c"]), [200, "3"]);
  assert.deepEqual(await add(g, mac, 1, ["b", "c"]), [200, "3"]);
  for (const [at, messages] of [[1, ["x"]], [1, ["b", "x"]], [2, ["c", "d"]], [4, ["d"]], [0, ["b"]]]) assert.deepEqual(await add(g, mac, at, messages), [409, "3"]);
  assert.deepEqual(await get(g, mac), ["a", "b", "c"]);
});

test("of many at once exactly one is taken", async () => {
  const [g, mac] = [name(), device()];
  await add(g, mac, 0, ["a"], { m: mac });
  const all = await Promise.all(Array.from({ length: 12 }, (_, i) => add(g, mac, 1, [`x${i}`, `y${i}`])));
  assert.equal(all.filter(([status]) => status === 200).length, 1);
  const kept = await get(g, mac);
  assert.equal(kept.length, 3);
  assert.equal(kept[1].slice(1), kept[2].slice(1));
});

test("each may do what the list says, until the list says something else", async () => {
  const [g, mac, writer, reader, stranger] = [name(), device(), device(), device(), device()];
  await add(g, mac, 0, ["a"], { m: mac, w: writer, r: reader });
  for (const d of [reader, stranger]) assert.equal((await add(g, d, 1, ["x"]))[0], 403);
  assert.deepEqual(await get(g, reader), ["a"]);
  assert.equal(await get(g, stranger), 403);
  assert.equal((await call(g, null, "GET", 0)).status, 401);
  for (const d of [reader, writer, stranger]) {
    assert.equal((await add(g, d, 1, ["x"], { m: d }))[0], 403);
    assert.equal((await call(g, d, "DELETE")).status, 403);
  }
  // A request that is too late does not change who is let in either.
  assert.equal((await add(g, mac, 0, ["x"], { m: mac }))[0], 409);
  assert.deepEqual(await get(g, writer), ["a"]);
  assert.deepEqual(await add(g, mac, 1, ["b"], { m: mac, r: reader }), [200, "2"]);
  assert.equal(await get(g, writer), 403);
  assert.equal((await add(g, writer, 2, ["x"]))[0], 403);
});

test("a group begins with a list that its founder manages", async () => {
  const [g, mac, other] = [name(), device(), device()];
  assert.equal((await add(g, mac, 0, ["a"]))[0], 404);
  assert.equal((await add(g, mac, 1, ["a"], { m: mac }))[0], 404);
  assert.equal((await add(g, mac, 0, ["a"], { m: other }))[0], 403);
  assert.equal(await get(g, mac), 404);
  for (const bad of ["", "m:short", `w:${mac.who}`, `m:${mac.who},m:${mac.who}`, `x:${mac.who}`, Array.from({ length: 33 }, () => `m:${device().who}`).join()]) assert.equal((await add(g, mac, 0, ["a"], bad || " "))[0], 400);
  assert.equal((await add(g, mac, 0, ["a"], { m: mac }))[0], 200);
  assert.equal((await add(g, other, 0, ["b"], { m: other }))[0], 403);
});

test("anything else is refused", async () => {
  const [g, mac] = [name(), device()];
  await add(g, mac, 0, ["a"], { m: mac });
  for (const bad of ["", "short", g.toUpperCase().replace(/^./, "G"), `${g}/x`]) assert.equal((await call(bad, mac, "GET", 0)).status, 404);
  for (const at of [undefined, "", "-1", "01", "1.5", "1&at=2", "9999999999"]) assert.equal((await call(g, mac, "GET", at)).status, 400);
  assert.equal((await call(g, mac, "PUT", 1, "x")).status, 405);
  for (const body of ["", "abc", Buffer.from([0, 0, 0, 0]), Buffer.from([0, 0, 0, 2, 1]), Buffer.from([255, 255, 255, 255, 1])]) assert.equal((await call(g, mac, "POST", 1, body)).status, 400);
  assert.equal((await call(g, mac, "POST", 1, frames(Buffer.alloc(1_318_913)))).status, 400);
  assert.equal((await call(g, mac, "POST", 1, Buffer.alloc(8 * 1024 * 1024 + 1, 1))).status, 413);
  assert.deepEqual(await get(g, mac), ["a"]);
});

const commit = (text) => Buffer.concat([Buffer.from([0xa5, 0, 0, 1, 1, 2, 2]), Buffer.from(text)]);
const list = (text) => Buffer.concat([Buffer.from([0xa5, 0, 0, 1, 1, 2, 1]), Buffer.from(text)]);
/** The answer that also tells places. */
async function row(g, d, at = 0) {
  const r = await call(g, d, "GET", `${at}&v=2`);
  if (r.status !== 200) return r.status;
  const n = (i) => r.body.readUInt32BE(i);
  assert.equal(n(0), 0x474c5332);
  let i = 24 + 32 * n(20);
  const able = r.body.subarray(24, i).toString("hex").match(/.{64}/g) ?? [], all = {};
  for (; i < r.body.length; i += 8 + n(i + 4)) all[n(i)] = r.body.subarray(i + 15, i + 8 + n(i + 4)).toString();
  return { base: n(4), count: n(8), used: n(12), max: n(16), able, all };
}
const tidy = async (g, d, at, keep, message, roles) => {
  const places = Buffer.alloc(4 * keep.length);
  keep.forEach((k, i) => places.writeUInt32BE(k, 4 * i));
  const r = await call(g, d, "POST", `${at}&keep=${keep.length}`, Buffer.concat([places, frames(message)]), roles);
  return [r.status, r.count];
};

test("old changes go when the manager says which stay, and each keeps its place", async () => {
  const [g, mac, phone] = [name(), device(), device()];
  await add(g, mac, 0, [list("list"), commit("one"), commit("two"), list("more"), commit("three")], { m: mac, w: phone });
  assert.equal((await tidy(g, phone, 5, [2], commit("note")))[0], 403);
  assert.deepEqual(await tidy(g, mac, 4, [2], commit("note")), [409, "5"]);
  assert.deepEqual(await tidy(g, mac, 5, [2], commit("note")), [200, "6"]);
  // The answer was lost, and the same comes again.
  assert.deepEqual(await tidy(g, mac, 5, [2], commit("note")), [200, "6"]);
  const { base, count, used, max, all } = await row(g, mac);
  assert.deepEqual([base, count, all], [5, 6, { 0: "list", 2: "two", 3: "more", 5: "note" }]);
  assert.ok(used > 0 && used < 100_000 && max === 256 * 1024 * 1024);
  assert.deepEqual((await row(g, mac, 3)).all, { 3: "more", 5: "note" });
  // Places go on as if nothing had gone, and what is gone cannot be added again.
  assert.deepEqual(await add(g, phone, 6, [commit("four")]), [200, "7"]);
  assert.deepEqual(await add(g, phone, 1, [commit("one")]), [409, "7"]);
  assert.equal(await get(g, mac, 8), 404);
  assert.deepEqual(await tidy(g, mac, 7, [], commit("note 2")), [200, "8"]);
  assert.deepEqual((await row(g, mac)).all, { 0: "list", 3: "more", 7: "note 2" });
});

test("a device that knows nothing of gaps goes on, unless it would meet one", async () => {
  const [g, mac] = [name(), device()];
  await add(g, mac, 0, [list("list"), commit("one"), commit("two")], { m: mac });
  await tidy(g, mac, 3, [], commit("note"));
  await add(g, mac, 4, [commit("three")]);
  for (const at of [3, 4]) assert.equal((await get(g, mac, at)).length, 5 - at);
  // The beginning of a message of a later format. So it says that it is too old.
  for (const at of [0, 1, 2]) assert.deepEqual((await call(g, mac, "GET", at)).body, Buffer.from([0, 0, 0, 3, 0xa5, 0, 1]));
});

test("it is told which devices understand gaps, of those that are let in", async () => {
  const [g, mac, phone] = [name(), device(), device()];
  await add(g, mac, 0, [list("a")], { m: mac, w: phone });
  assert.deepEqual((await row(g, mac)).able, [mac.who]);
  await get(g, phone);
  assert.deepEqual((await row(g, mac)).able, [mac.who]);
  assert.deepEqual((await row(g, phone)).able, [mac.who, phone.who].sort());
  await add(g, mac, 1, [list("b")], { m: mac });
  assert.deepEqual((await row(g, mac)).able, [mac.who]);
});

test("what would be wrong to tidy with is refused", async () => {
  const [g, mac] = [name(), device()];
  await add(g, mac, 0, [list("list"), commit("one"), commit("two")], { m: mac });
  for (const keep of [[2, 1], [1, 1], [3]]) assert.equal((await tidy(g, mac, 3, keep, commit("note")))[0], 400);
  assert.equal((await tidy(g, mac, 3, [1], commit("note"), { m: mac }))[0], 400);
  for (const at of ["3&keep=", "3&keep=01", "3&keep=1", "3&keep=0&v=2", "3&v=2"]) assert.equal((await call(g, mac, "POST", at, Buffer.alloc(2))).status, 400);
  assert.equal((await call(g, mac, "POST", "3&keep=0", frames(commit("x"), commit("y")))).status, 400);
  for (const at of ["0&v=1", "0&keep=0", "0&v=2&v=2"]) assert.equal((await call(g, mac, "GET", at)).status, 400);
  assert.equal(Object.keys((await row(g, mac)).all).length, 3);
});

test("changing the same large thing again and again does not fill the group", async () => {
  const [g, mac] = [name(), device()];
  await add(g, mac, 0, [list("list")], { m: mac });
  const large = commit(Buffer.alloc(1_300_000, 1));
  let at = 1, most = 0;
  // In all more than four times of what a group may have would take long. That the room comes back is enough.
  for (let round = 0; round < 4; round++) {
    for (let i = 0; i < 6; i++) assert.equal((await add(g, mac, at++, [large]))[0], 200);
    assert.equal((await tidy(g, mac, at, [at - 1], commit("note")))[0], 200);
    at++;
    most = Math.max(most, (await row(g, mac, at)).used);
  }
  assert.ok(most < 1_500_000, String(most));
});

test("large ones come in several answers", async () => {
  const [g, mac] = [name(), device()];
  await add(g, mac, 0, ["a"], { m: mac });
  const large = (c) => Buffer.alloc(1_318_912, c);
  for (let i = 0; i < 5; i++) assert.equal((await add(g, mac, 1 + i, [large("bcdef"[i])]))[0], 200);
  let at = 0, answers = 0;
  for (; at < 6; answers++) {
    const r = await call(g, mac, "GET", at);
    assert.equal(r.count, "6");
    at += unframe(r.body).length;
  }
  assert.equal(at, 6);
  assert.equal(answers, 2);
});

test("an answer of many small ones stays within what a device takes, with their lengths", async () => {
  const [g, mac] = [name(), device()];
  await add(g, mac, 0, ["a"], { m: mac });
  for (let i = 0; i < 5; i++) assert.equal((await add(g, mac, 1 + i * 1000, Array(1000).fill(Buffer.alloc(1000, 1))))[0], 200);
  const r = await call(g, mac, "GET", 0);
  assert.ok(r.body.length <= 4 * 1024 * 1024 && r.body.length > 4 * 1024 * 1024 - 2000, String(r.body.length));
});

test("a group can be removed by who manages it", async () => {
  const [g, mac] = [name(), device()];
  await add(g, mac, 0, ["a"], { m: mac });
  assert.equal((await call(g, mac, "DELETE")).status, 204);
  assert.equal(await get(g, mac), 404);
});

async function box(place, d, method, body, fetch) {
  const headers = { connection: "close", "x-txcloud-origin-token": "door", "x-txcloud-client-ip": `10.1.0.${++address % 250}` };
  if (d) headers.authorization = `Bearer ${d.pass}`;
  if (fetch) headers["x-fetch"] = fetch.who ?? fetch;
  const r = await fetch_(new URL(`/v1/box/${place}`, url), { method, headers, body });
  return r.status === 200 && method === "GET" ? Buffer.from(await r.arrayBuffer()).toString() : r.status;
}
const fetch_ = globalThis.fetch;

test("a box is given to who has its password, and replaced by who made it", async () => {
  const [p, reader, writer, other] = [name(), device(), device(), device()];
  assert.equal(await box(p, reader, "GET"), 404);
  assert.equal(await box(p, writer, "PUT", "one", reader), 200);
  assert.equal(await box(p, reader, "GET"), "one");
  assert.equal(await box(p, writer, "GET"), 404);
  assert.equal(await box(p, reader, "PUT", "two", other), 403);
  assert.equal(await box(p, reader, "DELETE"), 403);
  assert.equal(await box(p, writer, "PUT", "two", other), 200);
  assert.equal(await box(p, reader, "GET"), 404);
  assert.equal(await box(p, other, "GET"), "two");
  assert.equal(await box(p, writer, "DELETE"), 204);
  assert.equal(await box(p, other, "GET"), 404);
  assert.equal(await box(p, null, "GET"), 401);
  for (const [body, who] of [["", reader], ["x", null], ["x", "short"], ["x", writer]]) assert.equal(await box(p, writer, "PUT", body, who), 400);
  assert.equal(await box(p, writer, "PUT", Buffer.alloc(4097, 1), reader), 413);
  assert.equal(await box(p, writer, "POST", "x", reader), 405);
  // It is no group, and a group of the same name is something else.
  assert.equal(await box(p, writer, "PUT", "x", reader), 200);
  assert.equal(await get(p, writer), 404);
});

test("passwords for a box cannot be tried without end, from however many addresses", async () => {
  const [p, reader, writer] = [name(), device(), device()];
  await box(p, writer, "PUT", "one", reader);
  for (let i = 0; i < 10; i++) assert.equal(await box(p, device(), "GET"), 404);
  assert.equal(await box(p, device(), "GET"), 429);
  assert.equal(await box(p, reader, "GET"), 429);
  // Replacing it does not start a new count.
  assert.equal(await box(p, writer, "PUT", "two", reader), 200);
  assert.equal(await box(p, reader, "GET"), 429);
});

test("one address cannot ask, or begin groups, without end", async () => {
  const mac = device(), [a, b] = ["192.0.2.1", "192.0.2.2"];
  const begin = () => call(name(), mac, "POST", 0, frames("a"), { m: mac }, a);
  const all = [];
  for (let i = 0; i < 21; i++) all.push((await begin()).status);
  assert.deepEqual([all.filter((s) => s === 200).length, all.at(-1)], [20, 429]);
  const many = [];
  // Not all at once: a Mac refuses more than 128 new connections that wait.
  while (many.length < 301) many.push(...await Promise.all(Array.from({ length: Math.min(100, 301 - many.length) }, () => call(name(), mac, "GET", 0, undefined, undefined, b))));
  assert.equal(many.filter((r) => r.status === 429).length, 1);
});
