// Asks Google or Apple whether they accept a key, before the relay gets it. Wakes nobody: the name of the phone is
// made up, and a good key is told just that.
//
//   node relay/check-keys.mjs android <service account>.json
//   node relay/check-keys.mjs iphone AuthKey_<key ID>.p8 <key ID> <team ID>
//
// EDITION=release asks for the Gluon in daily use. A key of Apple can be for one of the two apps only.
import { readFileSync } from "node:fs";
import http2 from "node:http2";
import { fileURLToPath } from "node:url";
import { wake } from "./push.mjs";

/** Apple speaks only HTTP/2, which Node's `fetch` does not. */
function overHttp2(address, { method, headers, body }) {
  return new Promise((done, fail) => {
    const to = new URL(address);
    const line = http2.connect(to.origin);
    line.setTimeout(10_000, () => line.destroy(new Error("no answer")));
    line.on("error", fail);
    const ask = line.request({ ":method": method, ":path": to.pathname, ...headers });
    let status, text = "";
    ask.on("response", (h) => (status = h[":status"]));
    ask.setEncoding("utf8").on("data", (d) => (text += d)).on("error", fail);
    ask.on("end", () => { line.close(); done(new Response(text, { status })); });
    ask.end(body);
  });
}

/** What is wrong with the key, or null. */
export async function trouble(kind, env, send) {
  let answer;
  try {
    answer = await wake(env, { kind, token: kind === "fcm" ? "made-up-name-of-a-phone" : "0".repeat(64) }, send);
  } catch (e) {
    return e.cause?.message ?? e.message;
  }
  const text = await answer.text();
  // Both look at the key first, so to complain about the phone is to accept the key.
  if (answer.status === 400 && (kind === "fcm" ? /registration token/i : /"BadDeviceToken"/).test(text)) return null;
  return `${answer.status} ${text}`;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const [phone, file, id, team] = process.argv.slice(2);
  const good = phone === "android" ? file : phone === "iphone" && file && id && team;
  if (!good) {
    console.error("usage: check-keys.mjs android <file.json> | iphone <file.p8> <key ID> <team ID>");
    process.exit(2);
  }
  const key = readFileSync(file, "utf8");
  const wrong = phone === "android" ? await trouble("fcm", { FCM_ACCOUNT: key, EDITION: process.env.EDITION }) : await trouble("apns", { APNS_KEY: key, APNS_KEY_ID: id, APNS_TEAM: team, EDITION: process.env.EDITION }, overHttp2);
  console.log(wrong ? `この鍵は使えません: ${wrong}` : "この鍵は使えます");
  process.exit(wrong ? 1 : 0);
}
