// Jobs marker: a click on a [data-jobs-pop] (the sidebar/home ⧗, the session chip) opens that session's job list,
// a <dialog> fetched from /frag/jobs/<id>. Modified / non-primary clicks are left to the browser.
(function(){
  // copy a fresh fragment into the open dialog, keeping <details> open state and scroll
  function swap(d, fresh){
    var was = Array.prototype.map.call(d.querySelectorAll('details'), function(x){ return x.open; });
    var top = d.scrollTop;
    d.innerHTML = fresh.innerHTML;
    Array.prototype.forEach.call(d.querySelectorAll('details'), function(x, i){ if (was[i]) x.open = true; });
    d.scrollTop = top;
  }
  function liveOpen(){
    var d = document.getElementById('jobs-dlg');
    if (d && d.dataset.live && !d.open) { d.showModal(); return true; }
    return false;
  }
  // the session page's LiveView renders the dialog: show it once it arrives, tell the server when it closes
  new MutationObserver(function(){
    var d = document.getElementById('jobs-dlg');
    if (d && d.dataset.live && !d.dataset.bound) {
      d.dataset.bound = '1';
      d.addEventListener('close', function(){ var h = window.plkJobsHost; if (h) h.pushEvent('jobs_close', {}); });
      d.addEventListener('click', function(e){ if (e.target === d) d.close(); });
      liveOpen();
    }
  }).observe(document.documentElement, {childList: true, subtree: true});
  var timer = null;
  function open(id){
    var h = window.plkJobsHost;
    if (h && h.el && h.el.isConnected && h.el.dataset.nid === id) {
      var o = document.getElementById('jobs-dlg'); if (o && !o.dataset.live) o.remove();
      if (!liveOpen()) h.pushEvent('jobs_open', {});
      return;
    }
    fetch('/frag/jobs/' + encodeURIComponent(id), {credentials: 'same-origin'}).then(function(r){ return r.ok ? r.text() : Promise.reject(r.status); })
      .then(function(html){
        var old = document.getElementById('jobs-dlg'); if (old) old.remove();
        var host = document.createElement('div'); host.innerHTML = html;
        var d = host.querySelector('dialog'); if (!d) return;
        document.body.appendChild(d);
        d.addEventListener('close', function(){ d.remove(); if (timer) { clearInterval(timer); timer = null; } });
        // pages without a LiveView-owned list re-read it every 30 s while it is open
        if (timer) clearInterval(timer);
        timer = setInterval(function(){
          if (!d.isConnected || !d.open) { clearInterval(timer); timer = null; return; }
          fetch('/frag/jobs/' + encodeURIComponent(id), {credentials: 'same-origin'}).then(function(r){ return r.ok ? r.text() : Promise.reject(r.status); })
            .then(function(html){ var h2 = document.createElement('div'); h2.innerHTML = html; var f = h2.querySelector('dialog'); if (f && d.isConnected) swap(d, f); })
            .catch(function(){});
        }, 30000);
        d.addEventListener('click', function(e){ if (e.target === d) d.close(); });
        d.showModal();
      }).catch(function(){});
  }
  document.addEventListener('click', function(e){
    if (e.ctrlKey || e.metaKey || e.altKey || e.shiftKey || e.button) return;
    var b = e.target.closest && e.target.closest('[data-jobs-pop]'); if (!b) return;
    e.preventDefault(); e.stopPropagation();
    // a job from the sidebar's running-jobs panel: close that panel first
    var p = document.getElementById('side-jobs-pop');
    if (p && p.matches(':popover-open') && p.contains(b)) p.hidePopover();
    open(b.dataset.jobsPop);
  }, true);
  // a session link in the sidebar's running-jobs panel closes the panel as it navigates
  document.addEventListener('click', function(e){
    var a = e.target.closest && e.target.closest('#side-jobs-pop a'); if (!a) return;
    var p = document.getElementById('side-jobs-pop');
    if (p && p.matches(':popover-open')) p.hidePopover();
  });
  // A job row opens the job sheet (?job=). On that session's own page it is a LiveView patch (no reload).
  document.addEventListener('click', function(e){
    if (e.ctrlKey || e.metaKey || e.altKey || e.shiftKey || e.button) return;
    var a = e.target.closest && e.target.closest('[data-job-link]'); if (!a) return;
    var d = document.getElementById('jobs-dlg');
    if (location.pathname === '/n/' + a.dataset.jobLink && window.liveSocket && window.liveSocket.js) {
      e.preventDefault();
      if (d) d.close();
      window.liveSocket.js().patch(a.getAttribute('href'));
    }
  });
  // "‹ Jobs" in the sheet closes it (its own patch) and reopens the list.
  document.addEventListener('click', function(e){
    if (e.ctrlKey || e.metaKey || e.altKey || e.shiftKey || e.button) return;
    var a = e.target.closest && e.target.closest('[data-jobs-reopen]'); if (!a) return;
    open(a.dataset.jobsReopen);
  });
})();
