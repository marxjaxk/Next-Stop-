/* Next Stop service worker
   - Push notifications, and opening the right screen when one is tapped.
   - Faster opens on slow connections:
       * the app page: network first, so updates show up right away; if the network takes more than
         2.5 seconds (or is down), the last saved copy opens instead and the fresh one is saved for next time
       * icons, manifest: served from the phone, refreshed in the background
       * fonts: saved once
       * photos: saved once (at most 250; the oldest are dropped)
   - Never touches account data, sign-in or the database (supabase), or anything that isn't a GET. */
const V = "ns-v2";
const PAGE = V + "-page", STATIC = V + "-static", FONTS = V + "-fonts", PHOTOS = V + "-photos";
const MAX_PHOTOS = 250;

self.addEventListener("install", (e) => {
  self.skipWaiting();
  e.waitUntil(caches.open(STATIC).then((c) => c.addAll(["icons/icon-192.png", "icons/favicon.svg", "manifest.webmanifest"])).catch(() => {}));
});
self.addEventListener("activate", (e) => e.waitUntil((async () => {
  const keep = new Set([PAGE, STATIC, FONTS, PHOTOS]);
  for (const k of await caches.keys()) if (k.startsWith("ns-") && !keep.has(k)) await caches.delete(k);
  await self.clients.claim();
})()));

function timeout(ms) { return new Promise((_, no) => setTimeout(() => no(new Error("slow")), ms)); }

// Safari won't show a page a service worker hands back if that response followed a redirect,
// so every page we serve or save is a clean copy.
async function clean(res) {
  if (!res || !res.redirected) return res;
  const body = await res.blob();
  return new Response(body, { status: res.status, statusText: res.statusText, headers: res.headers });
}

async function pageFirst(req, ev) {
  try {
    const cache = await caches.open(PAGE);
    const net = fetch(req).then(clean).then((res) => {
      if (res && res.ok && (res.type === "basic" || res.type === "default")) cache.put("app", res.clone()).catch(() => {});
      return res;
    });
    try { return await Promise.race([net, timeout(2500)]); }
    catch (_) {
      const saved = await cache.match("app");
      if (saved) { if (ev) ev.waitUntil(net.catch(() => {})); else net.catch(() => {}); return await clean(saved); }
      return await net;   // nothing saved yet: keep waiting for the network
    }
  } catch (_) {
    return fetch(req);   // anything unexpected: plain network, exactly like before the service worker
  }
}

async function staleWhileRevalidate(req, name) {
  const cache = await caches.open(name);
  const hit = await cache.match(req);
  const net = fetch(req).then((res) => { if (res && res.ok) cache.put(req, res.clone()).catch(() => {}); return res; }).catch(() => hit);
  return hit || net;
}

async function cacheFirst(req, name) {
  const cache = await caches.open(name);
  const hit = await cache.match(req.url);
  if (hit) return hit;
  try {   // readable (CORS) copy only, so the phone doesn't count it as a huge opaque file
    const res = await fetch(new Request(req.url, { mode: "cors", credentials: "omit" }));
    if (res && res.ok) { cache.put(req.url, res.clone()).catch(() => {}); return res; }
  } catch (_) {}
  return fetch(req);
}

let trimming = false;
async function trimPhotos() {
  if (trimming) return; trimming = true;
  try { const c = await caches.open(PHOTOS); const keys = await c.keys(); for (let i = 0; i < keys.length - MAX_PHOTOS; i++) await c.delete(keys[i]); }
  catch (_) {} finally { trimming = false; }
}

async function photo(req) {
  const cache = await caches.open(PHOTOS);
  const hit = await cache.match(req.url);
  if (hit) return hit;
  try {
    // ask for a readable (CORS) copy so the phone doesn't count it as a huge opaque file
    const res = await fetch(new Request(req.url, { mode: "cors", credentials: "omit", referrerPolicy: "no-referrer" }));
    if (res && res.ok) { cache.put(req.url, res.clone()).then(trimPhotos).catch(() => {}); return res; }
  } catch (_) {}
  return fetch(req);
}

self.addEventListener("fetch", (e) => {
  const req = e.request;
  if (req.method !== "GET") return;
  let url; try { url = new URL(req.url); } catch (_) { return; }
  if (/supabase\.co$/.test(url.hostname)) return;   // never cache account or database traffic
  if (url.origin === self.location.origin) {
    if (req.mode === "navigate" && /\/(index\.html)?$/.test(url.pathname)) {
      if (url.search && !/^\?(open|demo|invite|i|g|u|e)=/.test(url.search)) return;
      e.respondWith(pageFirst(req, e)); return;
    }
    if (/\/(icons\/|manifest\.webmanifest$)/.test(url.pathname)) { e.respondWith(staleWhileRevalidate(req, STATIC)); return; }
    return;
  }
  if (url.hostname === "fonts.googleapis.com" || url.hostname === "fonts.gstatic.com") { e.respondWith(cacheFirst(req, FONTS)); return; }
  if (url.hostname === "images.pexels.com") { e.respondWith(photo(req)); return; }
});

self.addEventListener("push", (e) => {
  let d = {};
  try { d = e.data ? e.data.json() : {}; } catch (_) { d = { title: "Next Stop", body: e.data ? e.data.text() : "" }; }
  e.waitUntil(self.registration.showNotification(d.title || "Next Stop", {
    body: d.body || "",
    icon: "icons/icon-192.png",
    badge: "icons/badge-72.png",
    tag: d.tag || undefined,
    data: { url: d.url || "./" },
  }));
});

self.addEventListener("notificationclick", (e) => {
  e.notification.close();
  const url = new URL((e.notification.data && e.notification.data.url) || "./", self.registration.scope).href;
  e.waitUntil((async () => {
    const wins = await self.clients.matchAll({ type: "window", includeUncontrolled: true });
    for (const w of wins) {
      if (w.url.startsWith(self.registration.scope)) {
        await w.focus();
        w.postMessage({ nsOpen: url });
        return;
      }
    }
    await self.clients.openWindow(url);
  })());
});
