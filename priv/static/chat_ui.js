// Session chat page behaviour (chat redesign): on a phone the header's title row hides while scrolling down
// and comes back on scroll up (body.hdhide), so the tabs stay and the chat gets the room; body.atbot marks
// the reader far above the end of the chat (body.offbot).
(function () {
  if (window.__plkChatUi) return;
  window.__plkChatUi = true;
  var last = null, acc = 0;
  function pos(t) { return t === document || t === document.documentElement || t === document.body ? window.scrollY : t.scrollTop; }
  document.addEventListener('scroll', function (e) {
    var t = e.target;
    if (window.innerWidth > 700 || !document.querySelector('.main .shead-wrap.phd')) { document.body.classList.remove('hdhide'); return; }
    if (t !== document && !(t.classList && t.classList.contains('main'))) return;
    var y = pos(t);
    if (last === null || last.t !== t) { last = { t: t, y: y }; return; }
    var d = y - last.y; last.y = y;
    acc = (d > 0) === (acc > 0) ? acc + d : d;
    if (y < 40 || acc < -40) document.body.classList.remove('hdhide');
    else if (acc > 40) document.body.classList.add('hdhide');
  }, { passive: true, capture: true });
  window.addEventListener('phx:page-loading-stop', function () { document.body.classList.remove('hdhide'); last = null; acc = 0; });

  // near the end of the chat the assumed-answers bar shows (body.offbot hides it; it fades away only well above
  // the end (show within 60 px, hide past 320 px), so it never blinks while reading the last messages)
  var on = null;
  function chk() {
    var m = document.querySelector('.main');
    var t = m && m.scrollHeight > m.clientHeight + 1 ? m : document.scrollingElement || document.documentElement;
    var d = t.scrollHeight - t.scrollTop - t.clientHeight;
    if (on !== true && d < 60) { on = true; document.body.classList.remove('offbot'); }
    else if (on !== false && d > 320) { on = false; document.body.classList.add('offbot'); }
  }
  document.addEventListener('scroll', chk, { passive: true, capture: true });
  window.addEventListener('resize', chk);
  window.addEventListener('phx:page-loading-stop', function () { on = null; chk(); });
  if (document.readyState !== 'loading') chk(); else document.addEventListener('DOMContentLoaded', chk);
})();
