// Session chat page behaviour (chat redesign): on a phone the header's title row hides while scrolling down
// and comes back on scroll up (body.hdhide), so the tabs stay and the chat gets the room.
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
})();
