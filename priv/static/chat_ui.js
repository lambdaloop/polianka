// Session chat page behaviour (chat redesign): on a phone the header's title row hides while scrolling down
// and comes back on scroll up (body.hdhide), so the tabs stay and the chat gets the room; body.atbot marks
// the reader far above the end of the chat (body.offbot).
(function () {
  if (window.__plkChatUi) return;
  window.__plkChatUi = true;
  // Hiding the title row shortens the page, so the browser pulls the scroll back by that much; at the end of
  // the chat that pull (and the phone's bounce past the end) used to read as a scroll up and show it again,
  // blinking. So the scroll right after a change is ignored, and nothing counts at the very end.
  var last = null, acc = 0, quiet = 0;
  function pos(t) { return t === document || t === document.documentElement || t === document.body ? window.scrollY : t.scrollTop; }
  function maxOf(t) {
    var e = t === document || t === document.documentElement || t === document.body ? (document.scrollingElement || document.documentElement) : t;
    return e.scrollHeight - e.clientHeight;
  }
  function hide(on) {
    if (document.body.classList.contains('hdhide') === on) return;
    document.body.classList.toggle('hdhide', on); quiet = Date.now() + 400; acc = 0; last = null;
  }
  document.addEventListener('scroll', function (e) {
    var t = e.target;
    if (window.innerWidth > 700 || !document.querySelector('.main .shead-wrap.phd')) { document.body.classList.remove('hdhide'); return; }
    if (t !== document && !(t.classList && t.classList.contains('main'))) return;
    var y = pos(t), mx = maxOf(t);
    if (last === null || last.t !== t || Date.now() < quiet) { last = { t: t, y: y }; return; }
    var py = last.y; last.y = y;
    if (y < 40) { hide(false); return; }
    if (y >= mx - 2 || py >= mx - 2) return;
    var d = y - py;
    acc = (d > 0) === (acc > 0) ? acc + d : d;
    if (acc < -40) hide(false);
    else if (acc > 40) hide(true);
  }, { passive: true, capture: true });
  window.addEventListener('phx:page-loading-stop', function () { document.body.classList.remove('hdhide'); last = null; acc = 0; quiet = 0; });

  // near the end of the chat the assumed-answers bar shows (body.offbot hides it; it fades away only well above
  // the end (show within 60 px, hide past 320 px), so it never blinks while reading the last messages)
  // Distance is measured from the end of the transcript, not of the page: the bar itself (and the composer it
  // sits in) changes the page length, which made it hide and show in a loop at the end on phones.
  var on = null, still = 0;
  function chk() {
    if (Date.now() < still) return;
    var m = document.querySelector('.main');
    var t = m && m.scrollHeight > m.clientHeight + 1 ? m : document.scrollingElement || document.documentElement;
    var tx = document.querySelector('.session-grid .tx'), d;
    if (tx) d = tx.getBoundingClientRect().bottom - (t === m ? m.getBoundingClientRect().bottom : window.innerHeight);
    else d = t.scrollHeight - t.scrollTop - t.clientHeight;
    var was = on;
    if (on !== true && d < 60) { on = true; document.body.classList.remove('offbot'); }
    else if (on !== false && d > 320) { on = false; document.body.classList.add('offbot'); }
    if (was !== null && was !== on) still = Date.now() + 400;
  }
  document.addEventListener('scroll', chk, { passive: true, capture: true });
  window.addEventListener('resize', chk);
  window.addEventListener('phx:page-loading-stop', function () { on = null; still = 0; chk(); });
  if (document.readyState !== 'loading') chk(); else document.addEventListener('DOMContentLoaded', chk);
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
