// Jobs marker: a click on a [data-jobs-pop] (the sidebar/home ⧗, the session chip) opens that session's job list,
// a <dialog> fetched from /frag/jobs/<id>. Modified / non-primary clicks are left to the browser.
(function(){
  function open(id){
    fetch('/frag/jobs/' + encodeURIComponent(id), {credentials: 'same-origin'}).then(function(r){ return r.ok ? r.text() : Promise.reject(r.status); })
      .then(function(html){
        var old = document.getElementById('jobs-dlg'); if (old) old.remove();
        var host = document.createElement('div'); host.innerHTML = html;
        var d = host.querySelector('dialog'); if (!d) return;
        document.body.appendChild(d);
        d.addEventListener('close', function(){ d.remove(); });
        d.addEventListener('click', function(e){ if (e.target === d) d.close(); });
        d.showModal();
      }).catch(function(){});
  }
  document.addEventListener('click', function(e){
    if (e.ctrlKey || e.metaKey || e.altKey || e.shiftKey || e.button) return;
    var b = e.target.closest && e.target.closest('[data-jobs-pop]'); if (!b) return;
    e.preventDefault(); e.stopPropagation();
    open(b.dataset.jobsPop);
  }, true);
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
