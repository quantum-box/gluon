import assert from "node:assert/strict";
import { generateKeyPairSync, createPublicKey, verify } from "node:crypto";
import { after, before, beforeEach, test } from "node:test";
import { trouble } from "./check-keys.mjs";
import { start } from "./start.mjs";

const rsa = generateKeyPairSync("rsa", { modulusLength: 2048 });
const ec = generateKeyPairSync("ec", { namedCurve: "P-256" });
const pem = (k) => k.privateKey.export({ type: "pkcs8", format: "pem" });
let relay, url, pushed = [], status = 200;

before(async () => {
  relay = start({
    bindings: {
      FCM_ACCOUNT: JSON.stringify({ project_id: "p", client_email: "a@example.test", private_key: pem(rsa) }),
      APNS_KEY: pem(ec), APNS_KEY_ID: "KID", APNS_TEAM: "TEAM",
    },
    // Nothing here reaches Google or Apple.
    outboundService: async (r) => {
      const to = new URL(r.url);
      if (to.host === "oauth2.googleapis.com") {
        pushed.push({ to, form: new URLSearchParams(await r.text()) });
        return Response.json({ access_token: "access" });
      }
      pushed.push({ to, auth: r.headers.get("authorization"), topic: r.headers.get("apns-topic"), body: await r.json() });
      return new Response(null, { status });
    },
  });
  url = await relay.ready;
});
after(() => relay.dispose());
beforeEach(() => { pushed = []; status = 200; });

let n = 0;
const place = () => (++n).toString(16).padStart(32, "0");
const call = (path, method = "GET", body) => fetch(new URL(`/v1/${path}`, url), { method, body, headers: { connection: "close" } }); // see `call` in sync.test.mjs
const until = async (yes) => { for (let i = 0; i < 200 && !yes(); i++) await new Promise((r) => setTimeout(r, 10)); assert.ok(yes()); };

test("a letter is kept, replaced and removed", async () => {
  const [a, b] = [place(), place()];
  assert.equal((await call(a)).status, 204);
  for (const text of ["one", "two"]) assert.equal((await call(a, "PUT", text)).status, 204);
  assert.equal(await (await call(a)).text(), "two");
  assert.equal(await (await call(a)).text(), "two");
  assert.equal((await call(b)).status, 204);
  await call(a, "DELETE");
  assert.equal((await call(a)).status, 204);
});

test("anything else is refused", async () => {
  const a = place();
  for (const bad of ["", "short", a.toUpperCase().replace(/0/, "G"), `${a}/other`]) assert.equal((await call(bad)).status, 404);
  assert.equal((await call(a, "PUT", new Uint8Array(16 * 1024 + 1))).status, 413);
  assert.equal((await call(a, "POST", "x")).status, 405);
  assert.equal((await call(`${a}/phone`)).status, 405);
  for (const bad of ["x", "{}", '{"kind":"apns","token":"../../x"}', '{"kind":"other","token":"aaaaaaaaaaaaaaaaaaaaaaaaaa"}']) assert.equal((await call(`${a}/phone`, "PUT", bad)).status, 400);
});

test("Apple learns which app may use the passkeys of this domain", async () => {
  const ask = (at) => fetch(new URL("/.well-known/apple-app-site-association", at));
  const told = await ask(url);
  assert.equal(told.status, 200);
  assert.equal(told.headers.get("content-type"), "application/json");
  assert.deepEqual(await told.json(), { webcredentials: { apps: ["TEAM.com.quantum-box.gluon-dev"] } });
  for (const [main, bindings, status, apps] of [["worker.js", {}, 404], ["release.js", { APNS_TEAM: "TEAM" }, 200, ["TEAM.com.quantum-box.gluon"]]]) {
    const one = start({ bindings }, main);
    try {
      const answer = await ask(await one.ready);
      assert.equal(answer.status, status);
      if (apps) assert.deepEqual((await answer.json()).webcredentials.apps, apps);
    } finally {
      await one.dispose();
    }
  }
});

test("Android is woken, and told nothing", async () => {
  const a = place(), token = "abc:" + "x".repeat(40);
  await call(`${a}/phone`, "PUT", JSON.stringify({ kind: "fcm", token }));
  assert.equal(pushed.length, 0);
  await call(a, "PUT", "sealed");
  await until(() => pushed.length === 2);
  const [head, claims, mark] = pushed[0].form.get("assertion").split(".");
  assert.ok(verify("sha256", Buffer.from(`${head}.${claims}`), createPublicKey(rsa.privateKey), Buffer.from(mark, "base64url")));
  assert.equal(pushed[1].to.pathname, "/v1/projects/p/messages:send");
  assert.equal(pushed[1].auth, "Bearer access");
  assert.equal(pushed[1].body.message.token, token);
  // Text sent along would win over the one in the language of the phone.
  assert.equal(pushed[1].body.message.notification.body, undefined);
  assert.equal(pushed[1].body.message.android.notification.body_loc_key, "push");
  assert.ok(!JSON.stringify(pushed[1].body).includes("sealed"));
  await call(a, "PUT", "again"); // at once
  await call(`${a}/phone`, "DELETE");
  await new Promise((r) => setTimeout(r, 100));
  assert.equal(pushed.length, 2);
});

test("an iPhone is woken, and one that is gone is forgotten", async () => {
  const a = place(), token = "ab".repeat(32);
  await call(`${a}/phone`, "PUT", JSON.stringify({ kind: "apns", token }));
  status = 410;
  await call(a, "PUT", "sealed");
  await until(() => pushed.length === 1);
  assert.equal(pushed[0].to.href, `https://api.sandbox.push.apple.com/3/device/${token}`);
  assert.equal(pushed[0].topic, "com.quantum-box.gluon-dev.phone");
  const [head, claims, mark] = pushed[0].auth.slice("bearer ".length).split(".");
  assert.ok(verify("sha256", Buffer.from(`${head}.${claims}`), { key: ec.publicKey, dsaEncoding: "ieee-p1363" }, Buffer.from(mark, "base64url")));
  await new Promise((r) => setTimeout(r, 3100));
  await call(a, "PUT", "sealed");
  await new Promise((r) => setTimeout(r, 200));
  assert.equal(pushed.length, 1);
});

test("the relay of the Gluon in daily use wakes that one", async () => {
  const sent = [];
  const one = start({
    bindings: { APNS_KEY: pem(ec), APNS_KEY_ID: "KID", APNS_TEAM: "TEAM" },
    outboundService: async (r) => { sent.push({ topic: r.headers.get("apns-topic"), body: await r.json() }); return new Response(null, { status: 200 }); },
  }, "release.js");
  try {
    const at = new URL(`/v1/${place()}`, await one.ready);
    assert.equal((await fetch(`${at}/phone`, { method: "PUT", body: JSON.stringify({ kind: "apns", token: "ab".repeat(32) }) })).status, 204);
    assert.equal((await fetch(at, { method: "PUT", body: "sealed" })).status, 204);
    assert.equal(await (await fetch(at)).text(), "sealed");
    await until(() => sent.length === 1);
    assert.equal(sent[0].topic, "com.quantum-box.gluon.phone");
    assert.equal(sent[0].body.aps.alert.title, "Gluon");
  } finally {
    await one.dispose();
  }
});

test("a phone that the relay has no key for is told so", async () => {
  const one = start({ bindings: { APNS_KEY: pem(ec), APNS_KEY_ID: "KID", APNS_TEAM: "TEAM" } });
  try {
    const tell = async (kind, token) => (await fetch(new URL(`/v1/${place()}/phone`, await one.ready), { method: "PUT", body: JSON.stringify({ kind, token }) })).status;
    assert.equal(await tell("fcm", "x".repeat(40)), 501);
    assert.equal(await tell("apns", "ab".repeat(32)), 204);
  } finally {
    await one.dispose();
  }
});

test("a key is good if only the phone is unknown", async () => {
  const env = { APNS_KEY: pem(ec), APNS_KEY_ID: "KID", APNS_TEAM: "TEAM" };
  const says = (status, reason) => async () => Response.json({ reason }, { status });
  assert.equal(await trouble("apns", env, says(400, "BadDeviceToken")), null);
  assert.match(await trouble("apns", env, says(403, "InvalidProviderToken")), /^403 .*InvalidProviderToken/);
  assert.match(await trouble("apns", env, says(400, "TopicDisallowed")), /TopicDisallowed/);
  const google = (send) => trouble("fcm", { FCM_ACCOUNT: JSON.stringify({ project_id: "p", client_email: "a@example.test", private_key: pem(rsa) }) }, send);
  assert.match(await google(async () => new Response(null, { status: 401 })), /no access: 401/);
  const then = (answer) => async (to) => (String(to).startsWith("https://oauth2.") ? Response.json({ access_token: "access" }) : answer);
  assert.equal(await google(then(Response.json({ error: { message: "The registration token is not a valid FCM registration token" } }, { status: 400 }))), null);
  assert.match(await google(then(Response.json({ error: { message: "Firebase Cloud Messaging API has not been used" } }, { status: 403 }))), /^403/);
  assert.match(await trouble("fcm", { FCM_ACCOUNT: "{}" }), /./);
});

test("behind the proxy each sender has a limit of its own, and nobody else can claim an address", async () => {
  const one = start({ bindings: { TXCLOUD_ORIGIN_TOKEN: "proxy" } });
  try {
    const at = await one.ready;
    const from = async (ip, token) => (await fetch(new URL(`/v1/${place()}`, at), { headers: { connection: "close", "x-txcloud-client-ip": ip, "x-txcloud-origin-token": token } })).status;
    const refused = async (count, ip, token) => {
      const all = [];
      while (all.length < count) all.push(...await Promise.all(Array.from({ length: Math.min(31, count - all.length) }, (_, i) => from(ip(all.length + i), token)))); // more at once, and the computer drops some
      return all.filter((s) => s === 429).length;
    };
    assert.equal(await refused(310, () => "a", "proxy"), 10);
    assert.equal(await from("b", "proxy"), 204);
    await new Promise((r) => setTimeout(r, 12_000)); // an object left alone for 10 seconds may be put to sleep, and forgets
    assert.equal(await from("a", "proxy"), 429);
    assert.equal(await refused(310, (i) => `made up ${i}`, "guess"), 10);
    assert.equal(await (await fetch(new URL("/healthz", at))).text(), "ok");
  } finally {
    await one.dispose();
  }
});
