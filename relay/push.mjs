// Wakes a phone through Google or Apple. Used by the relay, and by check-keys.mjs before a key is given to it.

// The locked screen shows it, so it says nothing about the question. Each phone has it in its own language:
// Apple's looks it up under these words, Google's under a name, and only if no text is sent along.
const TEXT = "Your Mac has a question for you";
// The app that it wakes, and what the phone calls it. Each of the two Gluons has its own relay (release.js).
const APPS = {
  dev: { topic: "com.quantum-box.gluon-dev.phone", title: "Gluon Dev" },
  release: { topic: "com.quantum-box.gluon.phone", title: "Gluon" },
};
const app = (env) => APPS[env.EDITION ?? "dev"];

/** Whether the relay was given what this kind of phone takes. */
export const canWake = (env, kind) => Boolean(kind === "fcm" ? env.FCM_ACCOUNT : env.APNS_KEY && env.APNS_KEY_ID && env.APNS_TEAM);

/** `send` is `fetch`, or something like it. */
export const wake = (env, { kind, token }, send = (...a) => fetch(...a)) => (kind === "fcm" ? wakeAndroid : wakeApple)(env, token, send);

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

async function wakeAndroid(env, token, send) {
  const account = JSON.parse(env.FCM_ACCOUNT);
  const access = await pass("fcm", 50, async () => {
    const now = Math.floor(Date.now() / 1000);
    const claims = { iss: account.client_email, scope: "https://www.googleapis.com/auth/firebase.messaging", aud: "https://oauth2.googleapis.com/token", iat: now, exp: now + 3600 };
    const rsa = { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" };
    const assertion = await sign(account.private_key, { alg: "RS256", typ: "JWT" }, claims, rsa, rsa.name);
    const r = await send(claims.aud, { method: "POST", body: new URLSearchParams({ grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer", assertion }) });
    if (!r.ok) throw new Error(`no access: ${r.status}`);
    return (await r.json()).access_token;
  });
  return send(`https://fcm.googleapis.com/v1/projects/${account.project_id}/messages:send`, {
    method: "POST",
    headers: { authorization: `Bearer ${access}`, "content-type": "application/json" },
    body: JSON.stringify({ message: { token, notification: { title: app(env).title }, android: { priority: "high", ttl: "100s", notification: { body_loc_key: "push", channel_id: "questions", tag: "question" } } } }),
  });
}

async function wakeApple(env, token, send) {
  const ec = { name: "ECDSA", namedCurve: "P-256" };
  const bearer = await pass("apns", 40, () =>
    sign(env.APNS_KEY, { alg: "ES256", kid: env.APNS_KEY_ID }, { iss: env.APNS_TEAM, iat: Math.floor(Date.now() / 1000) }, ec, { name: "ECDSA", hash: "SHA-256" }));
  return send(`https://${env.APNS_HOST ?? "api.sandbox.push.apple.com"}/3/device/${token}`, {
    method: "POST",
    headers: {
      authorization: `bearer ${bearer}`, "apns-topic": app(env).topic, "apns-push-type": "alert", "apns-priority": "10",
      "apns-expiration": String(Math.floor(Date.now() / 1000) + 100), "apns-collapse-id": "question",
    },
    body: JSON.stringify({ aps: { alert: { title: app(env).title, body: TEXT, "loc-key": TEXT }, sound: "default" } }),
  });
}
