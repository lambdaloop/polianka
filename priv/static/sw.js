// Polianka service worker (parity rows 124/125). No push handlers.
// App shell: versioned static files (`/static/x?vsn=<hash>`, immutable) are cache-first, unversioned static is
// network-first with the cache as fallback. Page cache: session/topic pages (/n/<id>, /t/<id>) and home are
// stale-while-revalidate: a cached copy (LRU 20 pages / 40 MB / 7 days) paints at once and LiveView patches it
// live, the network refreshes the copy; offline the last good copy is served. Anything else offline -> /offline.
// /blob, /live, /api and /sse bypass the worker; login/logout and /api/account* drop the page cache.
// VERSION is filled in by PoliankaWeb.PwaController; a deploy changes it and drops the old caches.
const VERSION = '__VERSION__';
const CACHE = 'plk-shell-' + VERSION;
const PAGES = 'plk-pages-' + VERSION;
const SHELL = __SHELL__.concat(['/offline']);
const PAGE_RE = /^\/((n|t)\/[^/]+\/?)?$/;
const MAX_PAGES = 20, MAX_BYTES = 40e6, MAX_AGE = 7 * 864e5;   // like the TS hub's pagecache: LRU 20 pages / 40 MB / 7 days
self.addEventListener('install', e => {
  self.skipWaiting();
  e.waitUntil(caches.open(CACHE).then(c => c.addAll(SHELL)).catch(() => {}));
});
self.addEventListener('activate', e => {
  e.waitUntil(caches.keys().then(ks => Promise.all(ks.filter(k => k !== CACHE && k !== PAGES).map(k => caches.delete(k))))
    .then(() => self.clients.claim()));
});
// Cached pages carry x-plk-at (stored ms) and x-plk-size; re-put on every hit so key order is LRU order.
async function trim(c) {
  const ks = await c.keys(); let bytes = 0; const live = [];
  for (const k of ks) {
    const r = await c.match(k); const at = +(r && r.headers.get('x-plk-at')) || 0;
    if (!r || Date.now() - at > MAX_AGE) { await c.delete(k); continue; }
    live.push([k, +r.headers.get('x-plk-size') || 0]);
  }
  for (const [, n] of live) bytes += n;
  for (let i = 0, n = live.length; i < live.length && (n > MAX_PAGES || bytes > MAX_BYTES); i++, n--) {
    bytes -= live[i][1]; await c.delete(live[i][0]);   // least recently used first
  }
}
async function store(c, url, r) {
  const body = await r.arrayBuffer(); const h = new Headers(r.headers);
  h.set('x-plk-at', String(Date.now())); h.set('x-plk-size', String(body.byteLength));
  await c.delete(url); await c.put(url, new Response(body, {status: r.status, statusText: r.statusText, headers: h}));
  trim(c).catch(() => {});
}
async function refresh(c, req) {
  const r = await fetch(req);
  if (r.ok && !r.redirected && /text\/html/.test(r.headers.get('content-type') || '')) await store(c, req.url, r.clone());
  else if (r.status === 404 || r.status === 403 || r.redirected) await c.delete(req.url);
  return r;
}
// Stale-while-revalidate: a fresh cached page paints instantly (LiveView then mounts and patches it to the
// current state, the role pagecache.js's X-Plk-Patch reconcile had in the TS hub) while the network copy
// refreshes the cache; no or expired cache -> network, offline -> the last good copy, else /offline.
async function page(req, ev) {
  const c = await caches.open(PAGES);
  const hit = await c.match(req.url);
  const fresh = hit && Date.now() - (+hit.headers.get('x-plk-at') || 0) <= MAX_AGE;
  const net = refresh(c, req);
  if (fresh) { ev.waitUntil(net.catch(() => {})); return hit; }
  try { return await net; } catch (err) {
    if (hit) return hit;
    const off = await caches.match('/offline');
    if (off) return off;
    throw err;
  }
}
// Warm: a page can ask the worker to prefetch likely next pages ({warm: [urls]}), like the TS hub.
self.addEventListener('message', e => {
  const urls = (e.data && e.data.warm) || [];
  e.waitUntil(caches.open(PAGES).then(c => Promise.all(urls.slice(0, MAX_PAGES).map(u => {
    const url = new URL(u, location.origin);
    if (url.origin !== location.origin || !PAGE_RE.test(url.pathname)) return null;
    return refresh(c, new Request(url.href, {credentials: 'same-origin'})).catch(() => {});
  }))));
});
self.addEventListener('fetch', e => {
  const req = e.request;
  if (req.method !== 'GET') return;
  const u = new URL(req.url);
  if (u.pathname.startsWith('/api/account') || u.pathname === '/login' || u.pathname === '/logout') { caches.delete(PAGES); return; }
  if (u.origin !== location.origin || /^\/(live|api|blob|sse)(\/|$)/.test(u.pathname)) return;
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
  if (req.mode === 'navigate' && PAGE_RE.test(u.pathname) && req.cache !== 'reload') e.respondWith(page(req, e));
  else if (req.mode === 'navigate') e.respondWith(fetch(req).catch(() => caches.match('/offline').then(r => r || Response.error())));
});
