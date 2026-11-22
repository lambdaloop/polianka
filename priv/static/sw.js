// Polianka service worker (parity rows 124/125). No push handlers.
// App shell: versioned static files (`/static/x?vsn=<hash>`, immutable) are cache-first, unversioned static is
// network-first with the cache as fallback. Page cache: session/topic pages (/n/<id>, /t/<id>) and home are
// network-first; the last good HTML is kept (bounded, LRU) and served when the network is down, so a page opened
// before still loads offline (LiveView reconnects when the network is back). Anything else offline -> /offline.
// VERSION is filled in by PoliankaWeb.PwaController; a deploy changes it and drops the old caches.
const VERSION = '__VERSION__';
const CACHE = 'plk-shell-' + VERSION;
const PAGES = 'plk-pages-' + VERSION;
const SHELL = __SHELL__.concat(['/offline']);
const PAGE_RE = /^\/((n|t)\/[^/]+\/?)?$/;
const MAX_PAGES = 20;
self.addEventListener('install', e => {
  self.skipWaiting();
  e.waitUntil(caches.open(CACHE).then(c => c.addAll(SHELL)).catch(() => {}));
});
self.addEventListener('activate', e => {
  e.waitUntil(caches.keys().then(ks => Promise.all(ks.filter(k => k !== CACHE && k !== PAGES).map(k => caches.delete(k))))
    .then(() => self.clients.claim()));
});
async function trim(c) {
  const ks = await c.keys();
  for (let i = 0; i < ks.length - MAX_PAGES; i++) await c.delete(ks[i]);   // oldest insert first
}
async function page(req) {
  const c = await caches.open(PAGES);
  try {
    const r = await fetch(req);
    if (r.ok && !r.redirected && /text\/html/.test(r.headers.get('content-type') || '')) {
      await c.delete(req.url); await c.put(req.url, r.clone()); trim(c).catch(() => {});
    } else if (r.status === 404 || r.status === 403 || r.redirected) {
      c.delete(req.url);
    }
    return r;
  } catch (err) {
    const hit = await c.match(req.url);
    if (hit) return hit;
    const off = await caches.match('/offline');
    if (off) return off;
    throw err;
  }
}
self.addEventListener('fetch', e => {
  const req = e.request;
  if (req.method !== 'GET') return;
  const u = new URL(req.url);
  if (u.origin !== location.origin || u.pathname.startsWith('/live') || u.pathname.startsWith('/api/')) return;
  if (u.pathname === '/login' || u.pathname === '/logout') { caches.delete(PAGES); return; }
  if (u.pathname.startsWith('/static/') || u.pathname.startsWith('/assets/')) {
    if (u.searchParams.has('vsn')) {
      e.respondWith(caches.match(req).then(hit => hit || fetch(req).then(r => {
        if (r.ok) { const cl = r.clone(); caches.open(CACHE).then(c => c.put(req, cl)); }
        return r;
      })));
    } else {
      e.respondWith(fetch(req).then(r => {
        if (r.ok) { const cl = r.clone(); caches.open(CACHE).then(c => c.put(req, cl)); }
        return r;
      }).catch(() => caches.match(req)));
    }
    return;
  }
  if (req.mode === 'navigate' && PAGE_RE.test(u.pathname) && req.cache !== 'reload') e.respondWith(page(req));
  else if (req.mode === 'navigate') e.respondWith(fetch(req).catch(() => caches.match('/offline').then(r => r || Response.error())));
});
