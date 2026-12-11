// Composer attachments (port of the hub's app.js 01 §4.11.4): pick (input[data-attach]), paste and drop on a composer form.
// Each file is hashed, uploaded resumably (POST /api/uploads + PATCH chunks), and only once the hub has all of it a hidden
// images[] / files[] input (+ names[sha]) goes into the form's .attached span (phx-update="ignore", so LiveView patches keep
// it) with a removable chip. The LiveView "sent" event clears them.
(function(){
  function csrf(){ var m = document.querySelector('meta[name=csrf-token]'); return m ? {'x-csrf-token': m.content} : {}; }
  async function sha256hex(buf){ var h = await crypto.subtle.digest('SHA-256', buf); return Array.from(new Uint8Array(h)).map(function(b){return b.toString(16).padStart(2,'0');}).join(''); }
  function composer(el){ var f = el && el.closest && el.closest('form'); return f && f.querySelector('.attached') ? f : null; }
  function hidden(name, value){ var h = document.createElement('input'); h.type = 'hidden'; h.name = name; h.value = value; return h; }

  async function upload(f){
    var buf = await f.arrayBuffer(), sha = await sha256hex(buf), hdr = csrf();
    var r = await fetch('/api/uploads', {method:'POST', headers:Object.assign({'Content-Type':'application/json'}, hdr), body: JSON.stringify({sha256: sha, bytes: buf.byteLength, mime: f.type || 'application/octet-stream', name: f.name})});
    var st = await r.json().catch(function(){ return {}; });
    if (!r.ok) throw (st.detail || st.error || r.status);
    var off = st.offset, tries = 0;
    while (off < buf.byteLength) { var end = Math.min(off + 4*1024*1024 - 1024, buf.byteLength);
      var pr = await fetch('/api/uploads/' + sha, {method:'PATCH', headers:Object.assign({'Upload-Offset': String(off), 'Content-Type':'application/octet-stream'}, hdr), body: buf.slice(off, end)});
      var pj = await pr.json().catch(function(){ return {}; });
      if (pr.status === 409 && typeof pj.offset === 'number' && ++tries < 20) { off = pj.offset; continue; }
      if (!pr.ok || typeof pj.offset !== 'number') throw (pj.error || pr.status);
      off = pj.offset; tries = 0;
      if (pj.complete) break; }
    return sha;
  }

  async function attach(form, files){
    var list = form.querySelector('.attached');
    for (var f of Array.from(files || [])) {
      var chip = document.createElement('span'); chip.className = 'chip att pending'; chip.textContent = '… ' + (f.name || 'pasted');
      list.appendChild(chip);
      try {
        var sha = await upload(f), img = (f.type || '').startsWith('image/');
        chip.className = 'chip att'; chip.textContent = '✓ ' + (f.name || 'pasted') + ' ';
        chip.appendChild(hidden(img ? 'images[]' : 'files[]', sha));
        if (f.name) chip.appendChild(hidden('names[' + sha + ']', f.name));
        var x = document.createElement('button'); x.type = 'button'; x.className = 'x'; x.title = 'remove'; x.textContent = '✕';
        x.addEventListener('click', function(c){ return function(){ c.remove(); }; }(chip)); chip.appendChild(x);
      } catch (why) { chip.className = 'chip att danger'; chip.textContent = '✕ ' + (f.name || 'pasted') + ' (' + (typeof why === 'string' || typeof why === 'number' ? why : 'network') + ')'; }
    }
  }

  document.addEventListener('change', function(e){
    var inp = e.target; if (!inp.hasAttribute || !inp.hasAttribute('data-attach')) return;
    var form = composer(inp); if (!form) return;
    var files = Array.from(inp.files); inp.value = ''; attach(form, files);
  });
  document.addEventListener('paste', function(e){
    var form = composer(e.target); if (!form || !e.clipboardData) return;
    var files = Array.from(e.clipboardData.files || []); if (!files.length) return;   // plain text pastes normally
    e.preventDefault(); attach(form, files);
  });
  document.addEventListener('dragover', function(e){ if (composer(e.target) && e.dataTransfer && Array.from(e.dataTransfer.types || []).indexOf('Files') >= 0) e.preventDefault(); });
  document.addEventListener('drop', function(e){
    var form = composer(e.target); if (!form || !e.dataTransfer || !e.dataTransfer.files.length) return;
    e.preventDefault(); attach(form, e.dataTransfer.files);
  });
  // the LiveView pushes "sent" {nid} once the message is accepted: drop that composer's chips
  window.addEventListener('phx:sent', function(e){
    var f = document.getElementById('composer-' + (e.detail && e.detail.nid)); var l = f && f.querySelector('.attached');
    if (l) l.textContent = '';
  });
})();
