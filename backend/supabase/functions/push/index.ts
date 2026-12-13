// Next Stop push sender (Supabase Edge Function "push").
// Called by the database (pg_net) when a notification is added, and every 10 minutes as a sweep.
// Body: {"id": 123} sends that notification; {} or {"id": null} sends anything still waiting.
// Web Push encryption (RFC 8291, aes128gcm) and VAPID (RFC 8292) with plain WebCrypto, no libraries.
// Secrets (Edge Functions > Secrets): VAPID_PUBLIC, VAPID_PRIVATE_JWK, VAPID_SUBJECT
// Provided by Supabase: SUPABASE_DB_URL (direct database connection)

const te = new TextEncoder();
const cat = (...parts: (Uint8Array | number[])[]) => {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let o = 0; for (const p of parts) { out.set(p, o); o += p.length; }
  return out;
};
export const b64u = {
  enc: (b: Uint8Array) => btoa(String.fromCharCode(...b)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, ""),
  dec: (s: string) => Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/") + "===".slice((s.length + 3) % 4)), (c) => c.charCodeAt(0)),
};
async function hmac(key: Uint8Array, data: Uint8Array) {
  const k = await crypto.subtle.importKey("raw", key, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return new Uint8Array(await crypto.subtle.sign("HMAC", k, data));
}

// RFC 8291 section 3.4: encrypt one message for one browser
export async function encryptPayload(payload: Uint8Array, uaPublicB64: string, authB64: string,
  opts: { asKeys?: CryptoKeyPair; salt?: Uint8Array } = {}) {
  const uaPub = b64u.dec(uaPublicB64), auth = b64u.dec(authB64);
  const as = opts.asKeys ?? await crypto.subtle.generateKey({ name: "ECDH", namedCurve: "P-256" }, true, ["deriveBits"]) as CryptoKeyPair;
  const asPub = new Uint8Array(await crypto.subtle.exportKey("raw", as.publicKey));
  const uaKey = await crypto.subtle.importKey("raw", uaPub, { name: "ECDH", namedCurve: "P-256" }, false, []);
  const ecdh = new Uint8Array(await crypto.subtle.deriveBits({ name: "ECDH", public: uaKey }, as.privateKey, 256));
  const prkKey = await hmac(auth, ecdh);
  const ikm = await hmac(prkKey, cat(te.encode("WebPush: info"), [0], uaPub, asPub, [1]));
  const salt = opts.salt ?? crypto.getRandomValues(new Uint8Array(16));
  const prk = await hmac(salt, ikm);
  const cek = (await hmac(prk, cat(te.encode("Content-Encoding: aes128gcm"), [0], [1]))).slice(0, 16);
  const nonce = (await hmac(prk, cat(te.encode("Content-Encoding: nonce"), [0], [1]))).slice(0, 12);
  const key = await crypto.subtle.importKey("raw", cek, "AES-GCM", false, ["encrypt"]);
  const ct = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv: nonce }, key, cat(payload, [2])));
  return cat(salt, [0, 0, 16, 0], [asPub.length], asPub, ct); // rs = 4096
}

// RFC 8292: "Authorization: vapid t=<jwt>, k=<public key>"
export async function vapidAuth(endpoint: string, subject: string, publicB64: string, privateJwk: JsonWebKey, now = Date.now()) {
  const jwk = { ...privateJwk }; delete (jwk as Record<string, unknown>).key_ops; delete (jwk as Record<string, unknown>).alg;
  const head = b64u.enc(te.encode(JSON.stringify({ typ: "JWT", alg: "ES256" })));
  const body = b64u.enc(te.encode(JSON.stringify({ aud: new URL(endpoint).origin, exp: Math.floor(now / 1000) + 12 * 3600, sub: subject })));
  const key = await crypto.subtle.importKey("jwk", jwk, { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const sig = new Uint8Array(await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, te.encode(head + "." + body)));
  return `vapid t=${head}.${body}.${b64u.enc(sig)}, k=${publicB64}`;
}

type Sub = { endpoint: string; p256dh: string; auth: string };
// only real browser push services (the database checks this too)
export const PUSH_HOST = /^https:\/\/(fcm\.googleapis\.com|updates\.push\.services\.mozilla\.com|push\.services\.mozilla\.com|([a-z0-9-]+\.)*push\.apple\.com|([a-z0-9-]+\.)*notify\.windows\.com)\//;
export async function sendOne(sub: Sub, message: unknown, v: { pub: string; jwk: JsonWebKey; subject: string }) {
  if (!PUSH_HOST.test(sub.endpoint)) return 404;
  const body = await encryptPayload(te.encode(JSON.stringify(message)), sub.p256dh, sub.auth);
  const r = await fetch(sub.endpoint, {
    method: "POST", signal: AbortSignal.timeout(8000),
    headers: {
      "Content-Encoding": "aes128gcm", "Content-Type": "application/octet-stream", TTL: "86400", Urgency: "normal",
      Authorization: await vapidAuth(sub.endpoint, v.subject, v.pub, v.jwk),
    },
    body,
  });
  return r.status;
}

// ---------- the function ----------
type Row = { id: number; user_id: string; title: string; body: string | null; url: string | null; kind: string };
// deno-lint-ignore no-explicit-any
let sqlClient: any = (globalThis as any).__nsSql || null;   // tests can inject a fake
async function db() {
  if (!sqlClient) {
    const { default: postgres } = await import("npm:postgres@3.4.5");
    sqlClient = postgres(Deno.env.get("SUPABASE_DB_URL")!, { prepare: false, max: 2, idle_timeout: 20 });
  }
  return sqlClient;
}
export async function handle(req: Request, env: (k: string) => string | undefined) {
  const v = { pub: env("VAPID_PUBLIC")!, jwk: JSON.parse(env("VAPID_PRIVATE_JWK") || "{}"), subject: env("VAPID_SUBJECT") || "mailto:nextstopdestinations1@gmail.com" };
  if (!v.pub || !v.jwk.d) return new Response(JSON.stringify({ error: "VAPID secrets missing" }), { status: 500 });
  let id: number | null = null;
  try { const j = await req.json(); id = j && j.id ? Number(j.id) : null; } catch (_) { /* sweep */ }
  const sql = await db();
  // claim rows first so two calls never send the same message twice
  const rows: Row[] = id
    ? await sql`update public.notifications set sent_at = now() where id = ${id} and push and sent_at is null
                returning id, user_id, title, body, url, kind`
    : await sql`update public.notifications set sent_at = now() where id in (
                  select id from public.notifications where push and sent_at is null and created_at > now() - interval '36 hours'
                  order by id limit 100 for update skip locked)
                returning id, user_id, title, body, url, kind`;
  let sent = 0, gone = 0, failed = 0;
  // ten notifications at a time, so a slow push service can't run the function out of time
  const one = async (n: Row) => {
    const subs: Sub[] = await sql`select endpoint, p256dh, auth from public.push_subs where user_id = ${n.user_id}`;
    let ok = 0, retry = 0;
    for (const s of subs) {
      try {
        const st = await sendOne(s, { title: n.title, body: n.body || "", url: n.url || "./", tag: n.kind + ":" + n.id }, v);
        if (st === 404 || st === 410) { await sql`delete from public.push_subs where endpoint = ${s.endpoint}`; gone++; }
        else if (st >= 200 && st < 300) { sent++; ok++; }
        else { failed++; if (st === 429 || st >= 500) retry++; console.warn("push status", st, new URL(s.endpoint).host); }
      } catch (e) { failed++; retry++; console.warn("push error", String(e)); }
    }
    // a push service was down or slow and nothing got through: try again on the next sweep (for up to 6 hours)
    if (!ok && retry) await sql`update public.notifications set sent_at = null where id = ${n.id} and created_at > now() - interval '6 hours'`;
  };
  for (let i = 0; i < rows.length; i += 10) for (const r of await Promise.allSettled(rows.slice(i, i + 10).map(one))) if (r.status === "rejected") { failed++; console.warn("push row", String(r.reason)); }
  return new Response(JSON.stringify({ claimed: rows.length, sent, gone, failed }), { headers: { "Content-Type": "application/json" } });
}
// deno-lint-ignore no-explicit-any
const D: any = (globalThis as any).Deno;
if (D && D.serve && !(globalThis as any).__nsTest) {
  D.serve((req: Request) => handle(req, (k) => D.env.get(k)).catch((e) => {
    console.error(e); return new Response(JSON.stringify({ error: String(e) }), { status: 500 });
  }));
}
