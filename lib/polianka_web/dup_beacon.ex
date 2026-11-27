defmodule PoliankaWeb.DupBeacon do
  @moduledoc """
  Client-side detector for duplicated user bubbles on a session or topic page.

  The root layout runs `js/0` once per page load. A MutationObserver watches the
  body; after each batch of DOM patches it groups `.entry.user` rows by text and
  data-ts. When one text+ts pair appears on two or more rows, it POSTs once per
  page to `/api/dup_beacon` with the row DOM ids, stream keys, status text and the
  last 8 DOM patch kinds. The controller logs it, so the next occurrence is
  captured without any input from the user.
  """

  @js ~S"""
  (function(){
    if (window.__dupBeacon) return; window.__dupBeacon = 1;
    var sent = {}, ring = [], timer = null;
    function norm(e){ return (e.innerText || '').replace(/\s+/g, ' ').trim().slice(0, 200); }
    // the message text alone: no who line (name, time, read or sending state)
    function body(e){ var c = e.cloneNode(true); c.querySelectorAll('.who').forEach(function(n){ n.remove(); }); return norm(c); }
    function label(n){ return ((n.id || n.className || n.nodeName) + '').slice(0, 60); }
    function scan(){
      timer = null;
      var groups = {}, rows = [], pends = [];
      document.querySelectorAll('.entry.user').forEach(function(e){
        if (e.classList.contains('pend')) { pends.push(e); return; }
        rows.push(e);
        var k = norm(e) + '|' + (e.dataset.ts || '');
        (groups[k] = groups[k] || []).push(e);
      });
      // a sent bubble still shown beside a stored row with its text: the pend has no ts, so the row key above misses it
      pends.forEach(function(p){
        var t = body(p);
        var same = rows.filter(function(r){ return t !== '' && body(r) === t; });
        if (same.length) groups['pend|' + t] = [p].concat(same);
      });
      Object.keys(groups).forEach(function(k){
        var els = groups[k];
        if (els.length < 2 || sent[k]) return;
        sent[k] = 1;
        var payload = {
          path: location.pathname,
          text: k.slice(0, 160),
          rows: els.map(function(e){
            return {id: e.id, ts: e.dataset.ts || null, stream: e.dataset.phxStream || null,
                    status: (e.innerText || '').slice(-40), parent: label(e.parentElement || document.body)};
          }),
          patches: ring.slice(-8),
          at: new Date().toISOString(),
          ua: navigator.userAgent.slice(0, 120)
        };
        var tok = document.querySelector('meta[name=csrf-token]');
        fetch('/api/dup_beacon', {method: 'POST', credentials: 'same-origin', keepalive: true,
          headers: {'content-type': 'application/json', 'x-csrf-token': tok ? tok.content : ''},
          body: JSON.stringify(payload)}).catch(function(){});
      });
    }
    new MutationObserver(function(muts){
      muts.forEach(function(m){
        var added = [];
        m.addedNodes.forEach(function(n){ if (n.nodeType === 1) added.push(label(n)); });
        if (added.length) ring.push({t: Date.now(), kind: 'add', ids: added.slice(0, 4)});
        if (m.removedNodes.length) ring.push({t: Date.now(), kind: 'remove', n: m.removedNodes.length, target: label(m.target)});
      });
      if (ring.length > 20) ring.splice(0, ring.length - 20);
      if (!timer) timer = setTimeout(scan, 300);
    }).observe(document.body, {childList: true, subtree: true});
  })();
  """

  @doc "The inline detector script for the root layout."
  def js, do: @js
end

defmodule PoliankaWeb.DupBeaconController do
  @moduledoc "POST /api/dup_beacon: a page saw two user bubbles with the same text and ts. Logged with the row ids and recent DOM patches; replies 204."
  use Phoenix.Controller, formats: []
  require Logger

  def create(conn, params) do
    Logger.warning("dup_beacon #{inspect(Map.drop(params, ["_csrf_token"]), limit: 120, printable_limit: 600)}")
    Plug.Conn.send_resp(conn, 204, "")
  end
end
