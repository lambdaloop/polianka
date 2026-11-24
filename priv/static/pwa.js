// PWA glue (parity rows 124-126): registers the service worker, and badges the tab title and favicon with the
// "needs you" count (the sidebar's #side-chips [data-chip=ask] .cn), so a background tab shows "(3) …" and a dotted icon.
(function(){
  if (window.__plkPwa) return; window.__plkPwa = true;
  if ('serviceWorker' in navigator && location.protocol !== 'file:')
    navigator.serviceWorker.register('/sw.js', {scope: '/'}).catch(function(){});
  var base = null, icon = null, last = -1;
  function link(){ return document.querySelector('link[rel~=icon]'); }
  function count(){
    var b = document.querySelector('#side-chips [data-chip=ask] .cn'); if (!b) return 0;
    var n = parseInt(b.textContent, 10); return isNaN(n) ? 0 : n;
  }
  function stripped(t){ return t.replace(/^\(\d+\+?\)\s+/, ''); }
  function dot(n, cb){
    var l = link(); if (!l) return;
    if (!icon) icon = l.getAttribute('href');
    if (!n) { l.setAttribute('href', icon); return; }
    var img = new Image();
    img.onload = function(){
      var c = document.createElement('canvas'); c.width = c.height = 32;
      var x = c.getContext('2d'); x.drawImage(img, 0, 0, 32, 32);
      x.fillStyle = '#d33'; x.beginPath(); x.arc(24, 8, 8, 0, 2 * Math.PI); x.fill();
      try { l.setAttribute('href', c.toDataURL('image/png')); } catch (e) {}
    };
    img.src = icon;
  }
  function update(){
    var n = count(), t = stripped(document.title);
    var want = n ? '(' + (n > 99 ? '99+' : n) + ') ' + t : t;
    if (document.title !== want) document.title = want;
    if (n !== last) { last = n; dot(n); }
  }
  var pend = false;
  function soon(){ if (pend) return; pend = true; setTimeout(function(){ pend = false; update(); }, 200); }
  new MutationObserver(soon).observe(document.documentElement, {childList: true, subtree: true, characterData: true});
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', update); else update();
  window.PoliankaPwa = {update: update, count: count};
})();
