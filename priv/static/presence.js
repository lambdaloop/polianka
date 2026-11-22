// Web-view presence heartbeat (port of transcript.js 01 §4.6): on a session page (/n/<nid>) POST
// /api/nodes/<nid>/visible {visible, view} on visibility changes and every 30 s while visible. The hub decides
// when a view counts (> 60 s visible) and pings the session so agents see Lili as present.
(function(){
  var view = (crypto.randomUUID ? crypto.randomUUID() : String(Math.random()).slice(2)), last = null;
  function node(){ var m = location.pathname.match(/^\/n\/([^\/]+)/); return m ? decodeURIComponent(m[1]) : null; }
  function post(n, vis){
    var m = document.querySelector('meta[name=csrf-token]');
    fetch('/api/nodes/' + encodeURIComponent(n) + '/visible', {method:'POST', keepalive: true,
      headers: Object.assign({'Content-Type':'application/json'}, m ? {'x-csrf-token': m.content} : {}),
      body: JSON.stringify({visible: vis, view: view})}).catch(function(){});
  }
  function beat(){
    var n = node();
    if (last && last !== n) post(last, false);   // live navigation away from a session
    last = n;
    if (n) post(n, document.visibilityState === 'visible');
  }
  document.addEventListener('visibilitychange', beat);
  window.addEventListener('phx:page-loading-stop', beat);
  window.addEventListener('pagehide', function(){ if (last) post(last, false); });
  beat(); setInterval(function(){ if (document.visibilityState === 'visible') beat(); }, 30000);
})();
