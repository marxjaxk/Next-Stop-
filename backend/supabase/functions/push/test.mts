// Checks the push sender's encryption against the official Web Push test vector (RFC 8291, appendix A)
// and that its VAPID signature verifies. node --experimental-strip-types backend/supabase/functions/push/test.mts
import { encryptPayload, vapidAuth, b64u } from "./index.ts";
const AS = {"kty": "EC", "crv": "P-256", "d": "yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw", "x": "_jP0qw3qcZFNtVgj9ztUlI9BMG2SBzLbuaWaUyhkgiA", "y": "Dll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A8"};   // RFC 8291 test keys (public test data, not real secrets)
const UA_PUBLIC = "BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4";
const { d, ...asPub } = AS;
const keys = {
  privateKey: await crypto.subtle.importKey("jwk", AS, { name: "ECDH", namedCurve: "P-256" }, true, ["deriveBits"]),
  publicKey: await crypto.subtle.importKey("jwk", asPub, { name: "ECDH", namedCurve: "P-256" }, true, []),
};
const out = await encryptPayload(new TextEncoder().encode("When I grow up, I want to be a watermelon"), UA_PUBLIC,
  "BTBZMqHH6r4Tts7J_aSIgg", { asKeys: keys, salt: b64u.dec("DGv6ra1nlYgDCS1FRnbzlw") });
const want = "DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPTpK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN";
let fails = 0;
if (b64u.enc(out) === want) console.log("pass: encryption matches the RFC 8291 test vector");
else { console.log("::error::encryption does not match the RFC 8291 test vector"); fails++; }
const kp = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
const pub = b64u.enc(new Uint8Array(await crypto.subtle.exportKey("raw", kp.publicKey)));
const h = await vapidAuth("https://fcm.googleapis.com/fcm/send/x", "mailto:a@b.c", pub, await crypto.subtle.exportKey("jwk", kp.privateKey));
const [a, b, s] = h.match(/t=([^,]+)/)![1].split(".");
const good = await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, kp.publicKey, b64u.dec(s), new TextEncoder().encode(a + "." + b));
if (good && h.endsWith("k=" + pub)) console.log("pass: VAPID signature verifies"); else { console.log("::error::VAPID signature check failed"); fails++; }
if (fails) process.exit(1);
console.log("ALL PUSH CHECKS PASSED");
