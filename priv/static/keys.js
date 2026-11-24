// Keyboard navigation (parity rows 120, 121, H25). One document-level listener; everything is looked up on each key
// press, so LiveView patches, live navigation and streamed entries need no re-wiring.
//   Sidebar tree (#side-tree, role=tree): ↑ ↓ / k j move between rows, Home / End, → / ← go to the first child /
//     parent row, Enter opens (the link itself). Roving tabindex: the current row has tabindex 0.
//   Chat timeline ([data-transcript-node]): ↑ ↓ / k j move a focus ring between entries, Home / End, Enter / → open
//     a folded card, ← close it; ↑ on the first entry loads older messages.
//   M  reply (focus the chat box)   R  open the report   ?  shortcut help   Esc in the chat box: back to the timeline
// Inactive while typing, with Ctrl/Meta/Alt, or with a dialog open.
// H25: every <details> summary carries aria-expanded that follows its open state (also after a re-render).
(function(){
  if (window.__plkKeys) return; window.__plkKeys = true;
  var ROWS = [['↑ ↓  or  k j', 'move between messages / sessions'], ['Home  End', 'first / last'],
    ['Enter  →', 'open the focused card'], ['←', 'close it'], ['M', 'reply'], ['R', 'open the report'],
    ['?', 'this help'], ['Esc', 'leave the chat box']];
  function typing(t){ return t && (t.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(t.tagName)); }
  function shown(e){ return e && e.offsetParent !== null && !e.hidden; }

  // ---- sidebar tree ------------------------------------------------------------------------------------------
  function treeItems(tree){ return Array.prototype.filter.call(tree.querySelectorAll('[role=treeitem]'), shown); }
  function rove(items, e){
    items.forEach(function(x){ x.setAttribute('tabindex', x === e ? '0' : '-1'); });
    e.focus(); e.scrollIntoView({block: 'nearest'});
  }
  function treeKey(ev, tree){
    var items = treeItems(tree); if (!items.length) return false;
    var i = items.indexOf(document.activeElement), k = ev.key, t = null;
    if (k === 'ArrowDown' || k === 'j') t = items[Math.min(items.length - 1, i + 1)];
    else if (k === 'ArrowUp' || k === 'k') t = items[Math.max(0, i - 1)];
    else if (k === 'Home') t = items[0];
    else if (k === 'End') t = items[items.length - 1];
    else if (k === 'ArrowRight' && i >= 0) {
      var row = items[i].closest('.sb-row'), g = row && row.nextElementSibling;
      t = g && g.matches('.sb-kids') ? g.querySelector('[role=treeitem]') : null;
    } else if (k === 'ArrowLeft' && i >= 0) {
      var grp = items[i].closest('.sb-kids'), prow = grp && grp.previousElementSibling;
      while (prow && !prow.matches('.sb-row')) prow = prow.previousElementSibling;
      t = prow && prow.querySelector('[role=treeitem]');
    } else return false;
    if (t && shown(t)) rove(items, t);
    return true;
  }
  document.addEventListener('focusin', function(ev){   // Tab into the tree lands on the current session's row
    var tree = document.getElementById('side-tree');
    if (!tree || ev.target !== tree) return;
    var items = treeItems(tree), cur = tree.querySelector('[aria-current=page][role=treeitem], .cur [role=treeitem]') || items[0];
    if (cur) rove(items, cur);
  });

  // ---- chat timeline -------------------------------------------------------------------------------------------
  var curKey = null;
  function list(){
    var r = document.querySelector('[data-transcript-node]');
    return r && document.getElementById('transcript-' + r.dataset.transcriptNode);
  }
  function entries(l){
    return Array.prototype.filter.call(l.children, function(c){ return c.classList.contains('entry') && !c.classList.contains('folded') && shown(c); });
  }
  function clear(){ document.querySelectorAll('.kb-focus').forEach(function(x){ x.classList.remove('kb-focus'); x.removeAttribute('aria-current'); }); }
  function focusEntry(e){
    clear(); curKey = e.id || null;
    if (!e.hasAttribute('tabindex')) e.setAttribute('tabindex', '-1');
    e.classList.add('kb-focus'); e.setAttribute('aria-current', 'true');
    try { e.focus({preventScroll: true}); } catch (x) { e.focus(); }
    e.scrollIntoView({block: 'nearest'});
  }
  function details(e){ return e.tagName === 'DETAILS' ? e : e.querySelector('details'); }
  function timelineKey(ev, l){
    var es = entries(l); if (!es.length) return false;
    var cur = curKey && document.getElementById(curKey), i = cur ? es.indexOf(cur) : -1, k = ev.key, t = null;
    if (k === 'ArrowDown' || k === 'j') t = i < 0 ? es[es.length - 1] : es[Math.min(es.length - 1, i + 1)];
    else if (k === 'ArrowUp' || k === 'k') {
      if (i === 0) { var more = document.querySelector('[data-load-older]'); if (more) more.click(); return true; }
      t = i < 0 ? es[es.length - 1] : es[i - 1];
    }
    else if (k === 'Home') t = es[0];
    else if (k === 'End') t = es[es.length - 1];
    else if ((k === 'Enter' || k === 'ArrowRight') && cur) { var d = details(cur); if (d) { d.open = true; return true; } return false; }
    else if (k === 'ArrowLeft' && cur) { var d2 = details(cur); if (d2) { d2.open = false; return true; } return false; }
    else return false;
    if (t) focusEntry(t);
    return true;
  }

  // ---- help --------------------------------------------------------------------------------------------------
  function help(){
    var d = document.getElementById('kb-help');
    if (!d) {
      d = document.createElement('dialog'); d.id = 'kb-help'; d.className = 'kbhelp';
      d.innerHTML = '<h2>Keyboard shortcuts</h2><dl>' + ROWS.map(function(r){ return '<dt><kbd>' + r[0] + '</kbd></dt><dd>' + r[1] + '</dd>'; }).join('') +
        '</dl><form method="dialog"><button class="btn">Close</button></form>';
      document.body.appendChild(d);
    }
    if (!d.open) d.showModal();
  }

  document.addEventListener('keydown', function(ev){
    if (ev.defaultPrevented || ev.ctrlKey || ev.metaKey || ev.altKey) return;
    if (document.querySelector('dialog[open]')) return;
    var t = ev.target;
    if (typing(t)) {
      if (ev.key === 'Escape' && t.tagName === 'TEXTAREA' && t.closest('.composer')) {
        t.blur(); var l0 = list(), es0 = l0 && entries(l0); if (es0 && es0.length) focusEntry(es0[es0.length - 1]); ev.preventDefault();
      }
      return;
    }
    var tree = document.getElementById('side-tree');
    if (tree && tree.contains(t) && t.matches('[role=treeitem]')) { if (treeKey(ev, tree)) ev.preventDefault(); return; }
    if (t && t.closest && t.closest('button, a, summary') && (ev.key === 'Enter' || ev.key === ' ')) return;
    var k = ev.key;
    if (k === '?') { help(); ev.preventDefault(); return; }
    if (k === 'm' || k === 'M') { var c = document.querySelector('.composer textarea'); if (c) { c.focus(); ev.preventDefault(); } return; }
    if (k === 'r' || k === 'R') { var a = document.querySelector('#sess-tab-report'); if (a) { a.click(); ev.preventDefault(); } return; }
    var l = list();
    if (l && timelineKey(ev, l)) ev.preventDefault();
  });

  // ---- H25: aria-expanded follows <details> open ---------------------------------------------------------------
  function sync(d){ var s = d.querySelector(':scope > summary'); if (s) s.setAttribute('aria-expanded', d.open ? 'true' : 'false'); }
  document.addEventListener('toggle', function(ev){ if (ev.target.tagName === 'DETAILS') sync(ev.target); }, true);
  function all(){ document.querySelectorAll('details').forEach(sync); }
  var pend = false;
  new MutationObserver(function(){ if (pend) return; pend = true; requestAnimationFrame(function(){ pend = false; all(); }); })
    .observe(document.documentElement, {childList: true, subtree: true, attributes: true, attributeFilter: ['open']});
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', all); else all();
})();
