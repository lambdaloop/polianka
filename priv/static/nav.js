// snappy-navigation: instant click feedback for sidebar page links, before any server round trip:
// the clicked row is selected, a progress bar runs and a skeleton (title, lines, composer) covers <main>.
// The live navigation (patch/navigate) or page load that follows replaces it: cleared on
// phx:page-loading-stop, pageshow (back/forward) and after 8 s if nothing happened.
// Also: hovering/pressing a session link asks the server to read its first page ahead (event "prefetch").
(function(){
  var timer = null;
  var PAGE = /^\/(n|t)\/[^/?#]+/;
  // visited-page cache: the last rendered <main> of each session/topic page left through the sidebar is kept
  // (cloned, inert, no ids) and shown instead of the skeleton when that page is opened again, until the live
  // patch brings the fresh content. Newest 12 only.
  var pages = new Map(), MAXP = 12;
  function remember(){
    var main = document.getElementById('main'); if (!main || !PAGE.test(location.pathname)) return;
    if (main.querySelector('.partial, .pending, .composing')) { /* still streaming: skip */ }
    var c = main.cloneNode(true);
    c.removeAttribute('id'); c.removeAttribute('data-phx-main');
    c.querySelectorAll('[id]').forEach(function(n){ n.removeAttribute('id'); });
    c.querySelectorAll('script, form, textarea, input, .composer, .tx-more, [data-phx-session]').forEach(function(n){ n.remove(); });
    var key = location.pathname;
    pages.delete(key); pages.set(key, { html: c.outerHTML, cls: main.className, at: Date.now() });
    while (pages.size > MAXP) pages.delete(pages.keys().next().value);
  }
  function clear(){
    if (timer) { clearTimeout(timer); timer = null; }
    document.documentElement.classList.remove('navigating');
    var sk = document.getElementById('nav-skel'); if (sk) sk.remove();
    var bar = document.getElementById('nav-bar'); if (bar) bar.remove();
  }
  function start(a){
    var u;
    try { u = new URL(a.href, location.href); } catch (_) { return; }
    if (u.origin !== location.origin) return;
    if (u.pathname === location.pathname && u.search === location.search) { window.plkNavTarget = null; return; }
    window.plkNavTarget = { href: u.href, at: Date.now() };   // last clicked page (any sidebar link): app.js goes there if the live patch is lost
    if (!PAGE.test(u.pathname)) return;   // no skeleton for pages other than sessions/topics
    clear();
    try { remember(); } catch (_) {}
    var side = document.getElementById('side-tree');
    if (side && a.closest('#side-tree')) {   // select the clicked row now (applySide re-applies it afterwards)
      side.querySelectorAll('.sb-row.sel').forEach(function(r){ r.classList.remove('sel'); });
      var row = a.closest('.sb-row'); if (row) row.classList.add('sel');
    }
    var main = document.getElementById('main');
    if (main) {
      var sk = document.createElement('div'); sk.id = 'nav-skel'; sk.setAttribute('aria-hidden', 'true');
      var t = (a.textContent || '').replace(/\s+/g, ' ').trim().slice(0, 90);
      var hit = pages.get(u.pathname);
      if (hit) { sk.className = 'cached'; sk.innerHTML = hit.html; }
      else sk.innerHTML = '<div class="nav-skel-title"></div><div class="skeleton w40"></div><div class="skeleton block"></div><div class="skeleton w80"></div><div class="skeleton w60"></div><div class="skeleton block"></div><div class="skeleton w80"></div>';
      if (!hit) sk.firstChild.textContent = t;
      var r = main.getBoundingClientRect();
      // the tab bar and header stay uncovered (the page is usually scrolled, so main's own top is above them) and the
      // composer stays where it is: the overlay only stands in for the transcript between them
      var ts = document.querySelector('.topstack'), cp = document.querySelector('.composer');
      var top = Math.max(r.top, ts ? ts.getBoundingClientRect().bottom : 0, 0);
      var bot = cp ? Math.max(0, innerHeight - cp.getBoundingClientRect().top) : 0;
      sk.style.left = r.left + 'px'; sk.style.width = r.width + 'px'; sk.style.top = top + 'px';
      // the overlay already starts below the tab bar, so a cloned sticky header (top: var(--top-h)) would sit one bar
      // height lower than the real one and jump up when the page arrives: sticky offsets restart at the overlay's top
      sk.style.setProperty('--top-h', '0px');
      if (bot) sk.style.bottom = bot + 'px';
      document.body.appendChild(sk);
    }
    var bar = document.createElement('div'); bar.id = 'nav-bar'; document.body.appendChild(bar);
    document.documentElement.classList.add('navigating');
    timer = setTimeout(clear, 8000);
    if (window.performance && performance.mark) performance.mark('plk-nav-click');
  }
  // capture phase: runs before LiveView's own click handler turns the link into a patch
  document.addEventListener('click', function(e){
    if (e.button !== 0 || e.ctrlKey || e.metaKey || e.shiftKey || e.altKey) return;
    var a = e.target.closest && e.target.closest('a[href]');
    if (!a || (a.target && a.target !== '_self') || a.hasAttribute('download')) return;
    if (!a.closest('#side')) { window.plkNavTarget = null; return; }   // a later click elsewhere supersedes the sidebar target
    start(a);
  }, true);
  window.addEventListener('popstate', function(){ window.plkNavTarget = null; });
  window.addEventListener('pageshow', clear);
  window.addEventListener('phx:page-loading-stop', clear);

  // prefetch: pressing a session link, or resting on it for 80 ms, reads its first page on the server
  var seen = {}, hov = null;
  function warm(a){
    var h = a && a.getAttribute('href');
    if (!h || !/^\/n\/[^/?#]+$/.test(h)) return;
    var now = Date.now(); if (seen[h] && now - seen[h] < 8000) return;
    seen[h] = now;
    window.dispatchEvent(new CustomEvent('plk:prefetch', { detail: { href: h } }));
  }
  function link(e){ return e.target.closest && e.target.closest('#side-tree a.lbl'); }
  document.addEventListener('pointerdown', function(e){ warm(link(e)); }, true);
  document.addEventListener('mouseover', function(e){
    var a = link(e); clearTimeout(hov);
    if (a) hov = setTimeout(function(){ warm(a); }, 80);
  });
  document.addEventListener('mouseout', function(){ clearTimeout(hov); });
})();
