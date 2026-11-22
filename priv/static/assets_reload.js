// Asset fast path (lib/polianka_web/assets.ex): the hub pushes "assets_changed" after a static file changed.
// A changed stylesheet is swapped in place (the old one is removed once the new one loaded); a changed script
// cannot be swapped safely, so the page offers a reload instead of reloading on its own (typed text would be lost).
(function(){
  function path(u){ try { return new URL(u, location.href).pathname; } catch(e){ return u; } }
  function offer(){
    if (document.getElementById('plk-asset-reload')) return;
    var b = document.createElement('button');
    b.id = 'plk-asset-reload'; b.type = 'button'; b.textContent = 'Updated \u00b7 reload';
    b.setAttribute('style', 'position:fixed;right:12px;bottom:12px;z-index:9999;padding:6px 12px;border-radius:6px;border:1px solid #888;background:#222;color:#eee;cursor:pointer;font:13px system-ui');
    b.onclick = function(){ location.reload(); };
    document.body.appendChild(b);
  }
  window.addEventListener('phx:assets_changed', function(e){
    var files = (e.detail && e.detail.files) || [], stale = false;
    files.forEach(function(f){
      var p = '/static/' + f.name;
      if (/\.css$/.test(f.name)) {
        document.querySelectorAll('link[rel=stylesheet]').forEach(function(l){
          if (path(l.href) !== p || l.getAttribute('href') === f.url) return;
          var n = l.cloneNode(); n.setAttribute('href', f.url);
          n.onload = function(){ l.remove(); };
          l.after(n);
        });
      } else if (/\.js$/.test(f.name)) {
        document.querySelectorAll('script[src]').forEach(function(s){
          if (path(s.src) === p && s.getAttribute('src') !== f.url) stale = true;
        });
      }
    });
    if (stale) offer();
  });
})();
