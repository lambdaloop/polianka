// Session chat page behaviour (chat redesign): the Claims / Decisions filters. Nothing here reacts to scrolling:
// the header and the assumed-answers bar always stay where they are (a hiding header blinked at the chat end).
(function () {
  if (window.__plkChatUi) return;
  window.__plkChatUi = true;
  // Hiding the title row shortens the page, so the browser pulls the scroll back by that much; at the end of
  // the chat that pull (and the phone's bounce past the end) used to read as a scroll up and show it again,
  // Claims / Decisions filters in the Chat tabs row (#lvl): two independent toggles, html.co / html.dc, remembered
  // per browser (plk.co / plk.dc); CSS hides the rest. Day labels with nothing shown under them hide too (.day-empty).
  var H = document.documentElement, KEYS = { co: 'plk.co', dc: 'plk.dc' };
  function dkey(s) { var d = new Date(s); return isNaN(d) ? null : d.getFullYear() + '-' + (d.getMonth() + 1) + '-' + d.getDate(); }
  // a day label stays only when something of its own day still shows under it (today has no label, so a
  // later shown entry of another day does not count)
  function days() {
    var f = H.classList.contains('co') || H.classList.contains('dc');
    document.querySelectorAll('.tx .entry.day').forEach(function (d) {
      if (!f) { d.classList.remove('day-empty'); return; }
      var k = d.id.split('-').slice(-3).join('-'), n = d.nextElementSibling, v = false;
      while (n && !(n.classList && n.classList.contains('day'))) {
        var ts = n.getAttribute('data-ts'), nk = ts && dkey(ts);
        if (n.getClientRects().length && (!nk || nk === k)) { v = true; break; }
        n = n.nextElementSibling;
      }
      d.classList.toggle('day-empty', !v);
    });
  }
  function sync() {
    document.querySelectorAll('#lvl [data-l]').forEach(function (b) {
      var on = H.classList.contains(b.dataset.l);
      b.classList.toggle('on', on); b.setAttribute('aria-pressed', on ? 'true' : 'false');
    });
    days();
  }
  document.addEventListener('click', function (e) {
    var b = e.target.closest && e.target.closest('#lvl [data-l]');
    if (!b || !KEYS[b.dataset.l]) return;
    var on = H.classList.toggle(b.dataset.l);
    try { localStorage.setItem(KEYS[b.dataset.l], on ? '1' : ''); } catch (_) {}
    sync();
  });
  var pend = false;
  new MutationObserver(function () {
    if (pend || !(H.classList.contains('co') || H.classList.contains('dc'))) return;
    pend = true; requestAnimationFrame(function () { pend = false; days(); });
  }).observe(document.documentElement, { childList: true, subtree: true });
  window.addEventListener('phx:page-loading-stop', sync);
  if (document.readyState !== 'loading') sync(); else document.addEventListener('DOMContentLoaded', sync);
})();

// Firefox phone header (core.css): the header is fixed there, so the page's top padding follows its height.
(function () {
  if (window.__plkPhdH) return;
  window.__plkPhdH = true;
  var ro = window.ResizeObserver && new ResizeObserver(set), seen = null;
  function set() {
    var h = document.querySelector('.main .shead-wrap.phd');
    if (!h || getComputedStyle(h).position !== 'fixed') return;
    document.documentElement.style.setProperty('--phd-h', Math.ceil(h.getBoundingClientRect().height) + 'px');
  }
  function watch() {
    var h = document.querySelector('.main .shead-wrap.phd');
    if (h && h !== seen && ro) { if (seen) ro.unobserve(seen); ro.observe(h); seen = h; }
    set();
  }
  window.addEventListener('phx:page-loading-stop', watch);
  window.addEventListener('resize', set);
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', watch); else watch();
})();
