// Polianka LiveView client: socket + hooks (plain file, no build step).
(function () {
  "use strict";
  var rid = function () {
    try { return "web-" + crypto.randomUUID(); } catch (e) { return "web-" + Date.now() + "-" + Math.random().toString(36).slice(2); }
  };
  var Hooks = {};
  // Composer: draft in localStorage keyed by node (data-draft="draft:<nid>"); the textarea is
  // phx-update="ignore", so a re-render (model switch) never clobbers it and a reconnect remounts
  // the hook, which restores it. The idem key is kept until the server confirms ("sent"), so a retry
  // after a failure or reconnect is the same command.
  Hooks.Draft = {
    mounted: function () {
      var self = this, key = this.el.dataset.draft;
      this.ta = this.el.querySelector("textarea");
      this.idem = this.el.querySelector("[data-idem]");
      if (!this.idem.value) this.idem.value = sessionStorage.getItem("idem:" + key) || rid();
      sessionStorage.setItem("idem:" + key, this.idem.value);
      try { var d = localStorage.getItem(key); if (d && !this.ta.value) this.ta.value = d; } catch (e) {}
      this.grow();
      this.ta.addEventListener("input", function () {
        try { self.ta.value ? localStorage.setItem(key, self.ta.value) : localStorage.removeItem(key); } catch (e) {}
        self.grow();
      });
      // Enter and Ctrl/Cmd+Enter send (85, H2); Shift/Alt+Enter insert a newline. Never during an IME
      // composition. Touch phones keep the on-screen return key as a newline (Send button or Ctrl+Enter send).
      // On the form, so it also covers the attach/mode controls.
      var touch = window.matchMedia && matchMedia("(hover: none) and (pointer: coarse)").matches;
      this.onkeydown = function (ev) {
        if (ev.key === "Enter" && ev.target === self.ta && !(ev.isComposing || ev.keyCode === 229)) {
          var mod = ev.ctrlKey || ev.metaKey, later = ev.altKey && !ev.shiftKey && self.el.querySelector("[data-later]");
          // while the agent works Alt/⌥+Enter queues the message for after the turn (the After turn button)
          if (later) { ev.preventDefault(); if (self.ta.value.trim()) later.click(); return; }
          if (mod || (!ev.shiftKey && !ev.altKey && !touch)) {
            ev.preventDefault();
            self.submit();
          }
        } else if (ev.key === "Escape") {
          var st = self.el.querySelector("[data-stop]"); if (st) st.click();
        }
      };
      this.el.addEventListener("keydown", this.onkeydown);
      // 87: what was submitted stays in localStorage ("pend:<nid>") until the transcript shows it; after a
      // reload or reconnect it comes back as an unconfirmed bubble with Resend
      this.pkey = "pend:" + key.slice(6);
      this.inflight = {};
      this.onsubmit = function (ev) {
        var t = self.ta.value;
        // the box keeps the text until the hub accepts it, so a second submit during an unanswered send would send
        // it twice: it waits. Another text under the same key is a new message, so the key rotates first.
        if (t.trim() && self.busy()) { ev.preventDefault(); ev.stopImmediatePropagation(); return; }
        var prev = self.inflight[self.idem.value];
        if (prev && prev.text !== t) { self.idem.value = rid(); sessionStorage.setItem("idem:" + self.el.dataset.draft, self.idem.value); }
        if (t.trim()) self.pend(function (a) { a.push({ idem: self.idem.value, text: t, mode: (self.el.querySelector("[name=as]:checked") || {}).value || "send", at: Date.now() }); return a; });
        // optimistic echo: LiveView serializes the form during this very event; the bubble is shown right after it
        // (next task) without waiting for the server round trip. The box keeps the text: "sent" (accepted, sent or
        // queued) clears it, "send_failed" leaves it there for another try.
        var idem = self.idem.value, att = self.el.querySelector(".attached");
        if (!t.trim() || (att && att.childElementCount) || !window.liveSocket || !liveSocket.isConnected()) return;
        setTimeout(function () { self.optimistic(idem, t); }, 0);
      };
      this.el.addEventListener("submit", this.onsubmit, true);
      this.handleEvent("sent", function (p) {
        if (key !== "draft:" + p.nid) return;
        // the hub took it (sent or queued): the text leaves the box only now, and only if the box still holds it;
        // the server bubble (same id) replaces the ghost in this patch
        var f = self.inflight[p.idem], same = !f || self.ta.value === f.text;
        self.settle(p.idem);
        if (same) { self.ta.value = ""; self.grow(); try { localStorage.removeItem(key); } catch (e) {} }
        self.idem.value = rid(); sessionStorage.setItem("idem:" + key, self.idem.value);
      });
      this.handleEvent("send_failed", function (p) {
        if (key !== "draft:" + p.nid) return;
        self.revert(p.idem);
      });
      // the queued chip's Edit: its text comes back into the box (before what is typed there)
      this.handleEvent("edit_draft", function (p) {
        if (key !== "draft:" + p.nid) return;
        var cur = self.ta.value;
        self.ta.value = cur ? p.text + "\n" + cur : p.text; self.grow(); self.ta.focus();
        try { localStorage.setItem(key, self.ta.value); } catch (e) {}
      });
      this.handleEvent("pend_done", function (p) {
        if (key !== "draft:" + p.nid) return;
        self.pend(function (a) { return a.filter(function (x) { return p.idems.indexOf(x.idem) < 0; }); });
      });
      // 15: the same session open in another tab: follow its draft; its send (draft removed) clears ours
      this.onstorage = function (ev) {
        if (ev.storageArea !== localStorage || ev.key !== key) return;
        var v = ev.newValue || "";
        if (self.ta.value !== v) { self.ta.value = v; self.grow(); }
      };
      window.addEventListener("storage", this.onstorage);
      this.restore();
    },
    reconnected: function () { this.restore(); },
    destroyed: function () {
      if (this.onstorage) window.removeEventListener("storage", this.onstorage);
      // the listeners sit on the form, which outlives a remount: take ours off so a remount never doubles a send
      if (this.onsubmit) this.el.removeEventListener("submit", this.onsubmit, true);
      if (this.onkeydown) this.el.removeEventListener("keydown", this.onkeydown);
    },
    // show the sent text at once: clear the composer, rotate the idem key (a second message typed while
    // this one is in flight must not reuse it), and add a ghost bubble to the pending container (below the
    // transcript, never inside its stream) that the server's own pending bubble (same id) patches over
    optimistic: function (idem, text) {
      var self = this, nid = this.el.dataset.draft.slice(6), box = document.getElementById("pending-" + nid), gid = "e-pend-" + String(idem).replace(/[^A-Za-z0-9_-]/g, "_");
      var ghost = null;
      if (box && !document.getElementById(gid)) {
        ghost = document.createElement("div");
        ghost.className = "entry user pend pend-sending"; ghost.id = gid; ghost.dataset.idem = idem; ghost.dataset.ghost = "1";
        var b = document.createElement("div"); b.className = "bubble";
        var w = document.createElement("div"); w.className = "who tiny"; w.textContent = "Lili";
        var st = document.createElement("time"); st.className = "muted pend-state"; st.textContent = " · sending…"; w.appendChild(st); b.appendChild(w);
        var pp = document.createElement("p"); pp.style.whiteSpace = "pre-wrap"; pp.textContent = text; b.appendChild(pp);
        ghost.appendChild(b); box.appendChild(ghost);
        var s = scroller(box); s.scrollTop = s.scrollHeight;
      }
      this.inflight[idem] = { text: text, ghost: ghost, timer: setTimeout(function () { self.unconfirmed(idem); }, 6000) };
    },
    settle: function (idem) {
      var f = this.inflight[idem]; if (!f) return false;
      clearTimeout(f.timer); delete this.inflight[idem];
      return true;
    },
    // a send still awaiting its answer (the 6 s mark clears its timer): a submit waits for it
    busy: function () {
      for (var k in this.inflight) if (this.inflight[k] && this.inflight[k].timer) return true;
      return false;
    },
    // no answer within 6 s: the send may still have reached the server (a slow or lost reply). The text stays in the
    // box; a resend reuses its key, so the hub dedupes it. The bubble says so; a late "sent" settles it, a late
    // "send_failed" still reverts, and a reload or reconnect restores it from the saved pending list
    unconfirmed: function (idem) {
      var f = this.inflight[idem]; if (!f) return;
      f.timer = null;
      var st = f.ghost && f.ghost.querySelector(".pend-state");
      if (st) st.textContent = " · not confirmed";
    },
    revert: function (idem) {
      var f = this.inflight[idem]; if (!f) return;
      clearTimeout(f.timer); delete this.inflight[idem];
      if (f.ghost && f.ghost.parentNode) f.ghost.parentNode.removeChild(f.ghost);
      // the text never left the box (same key, so a retry is not a second message): put it back only if the box was emptied
      if (!this.ta.value) { this.ta.value = f.text; this.grow(); try { localStorage.setItem(this.el.dataset.draft, f.text); } catch (e) {} }
    },
    submit: function () {
      var b = this.el.querySelector("[data-send]"); b ? b.click() : this.el.requestSubmit();
    },
    pend: function (f) {
      try {
        var a = JSON.parse(localStorage.getItem(this.pkey) || "[]");
        // a week is plenty; keeps the list from growing without bound
        a = f(a).filter(function (x) { return x && x.at > Date.now() - 7 * 864e5; }).slice(-20);
        a.length ? localStorage.setItem(this.pkey, JSON.stringify(a)) : localStorage.removeItem(this.pkey);
      } catch (e) {}
    },
    restore: function () {
      var a = [];
      try { a = JSON.parse(localStorage.getItem(this.pkey) || "[]"); } catch (e) {}
      // only what is older than a moment: a send in flight confirms on its own
      a = a.filter(function (x) { return x && x.at < Date.now() - 3000; });
      if (a.length) this.pushEvent("restore_pending", { items: a });
    },
    updated: function () {
      // the hidden idem input is server-rendered empty; keep ours
      var k = sessionStorage.getItem("idem:" + this.el.dataset.draft);
      if (k && !this.idem.value) this.idem.value = k;
    },
    grow: function () { var t = this.ta; t.style.height = "auto"; t.style.height = Math.min(t.scrollHeight, 320) + "px"; }
  };
  // Transcript: open at the newest entry, stay pinned to the bottom while new entries stream in
  // (unless the reader scrolled up), and keep the reading position when "Load earlier" prepends.
  function scroller(el) {
    for (var n = el.parentElement; n && n !== document.body; n = n.parentElement) {
      var o = getComputedStyle(n).overflowY;
      if ((o === "auto" || o === "scroll") && n.scrollHeight > n.clientHeight + 1) return n;
    }
    return document.scrollingElement || document.documentElement;
  }
  // Step folds live in stepfold.js (inlined in the layout so the dead render is folded before first paint).
  // Looked up at call time and never throwing: stepfold.js normally loads first (layout), but a hook that
  // throws while a navigated-to page mounts leaves the whole LiveView join pending (page frozen on stale
  // content while URL and sidebar move on), which is how the "stuck on previous session" bug showed up.
  function stepFold(el) { if (window.plkStepFold) window.plkStepFold(el); }
  var sfOpen = window.plkSfOpen || (window.plkSfOpen = {});
  // The composer status line's "· 3 min": counts from when this browser first saw the turn working
  // (sessionStorage per session, so a reload keeps the count); the key letter is ⌥ on a Mac.
  Hooks.Elapsed = {
    mounted: function () {
      var self = this, k = this.el.dataset.key, t0 = +sessionStorage.getItem(k) || 0;
      if (!t0) { t0 = Date.now(); try { sessionStorage.setItem(k, t0); } catch (e) {} }
      this.t0 = t0;
      this.tick(); this.iv = setInterval(function () { self.tick(); }, 15000);
    },
    updated: function () { this.tick(); },
    tick: function () {
      if (/Mac|iPhone|iPad/.test(navigator.platform || navigator.userAgent)) this.el.querySelectorAll("[data-alt]").forEach(function (n) { n.textContent = "⌥"; });
      var m = Math.floor((Date.now() - this.t0) / 60000), e = this.el.querySelector("[data-elapsed]");
      if (e) e.textContent = m < 1 ? " · just now" : " · " + m + " min";
    },
    destroyed: function () { clearInterval(this.iv); try { sessionStorage.removeItem(this.el.dataset.key); } catch (e) {} }
  };
  // A running tool call's " · 3 min 12 s" in its chat row: counts from the call's start (data-since, the entry's time)
  Hooks.ToolElapsed = {
    mounted: function () {
      var self = this;
      this.t0 = Date.parse(this.el.dataset.since) || Date.now();
      this.tick(); this.iv = setInterval(function () { self.tick(); }, 1000);
    },
    tick: function () {
      var s = Math.max(0, Math.floor((Date.now() - this.t0) / 1000)), m = Math.floor(s / 60);
      this.el.textContent = " · " + (m ? m + " min " + (s % 60) + " s" : s + " s");
    },
    destroyed: function () { clearInterval(this.iv); }
  };
  // "Starting up…" in a session's chat: the seconds it has taken, shown from 5 s on (data-since: when the start began)
  Hooks.StartElapsed = {
    mounted: function () {
      var self = this;
      this.t0 = Date.parse(this.el.dataset.since) || Date.now();
      this.tick(); this.iv = setInterval(function () { self.tick(); }, 1000);
    },
    tick: function () {
      var s = Math.max(0, Math.floor((Date.now() - this.t0) / 1000));
      this.el.textContent = s < 5 ? "" : " · " + s + " s";
    },
    destroyed: function () { clearInterval(this.iv); }
  };
  Hooks.TxStick = {
    mounted: function () {
      var self = this;
      stepFold(this.el);
      this.onsf = function (e) {
        var h = e.target.closest(".sf-line");
        if (!h || !self.el.contains(h)) return;
        var k = h.dataset.run;
        if (sfOpen[k]) delete sfOpen[k]; else sfOpen[k] = 1;
        stepFold(self.el);
      };
      this.el.addEventListener("click", this.onsf);
      this.bottom();
      requestAnimationFrame(function () { self.bottom(); });
      setTimeout(function () { self.bottom(); }, 120);
      this.onclick = function (e) { if (e.target.closest("[data-load-older]")) self.older = true; };
      document.addEventListener("click", this.onclick, true);
      // older pages load by themselves when the reader scrolls up to the top of the transcript
      if (window.IntersectionObserver) {
        this.io = new IntersectionObserver(function (es) {
          for (var i = 0; i < es.length; i++) {
            if (es[i].isIntersecting && !self.loading && self.ready && self.user) {
              self.loading = true; self.older = true;
              self.pushEvent("load_older", {}, function () { self.loading = false; });
            }
          }
        }, { rootMargin: "600px 0px 0px 0px" });
        this.watchOlder();
      }
      // no auto-load until the page has been shown at the bottom and the reader has scrolled or pressed a key:
      // a short page shows the older button just above the fold, and loading rows by itself shifts the view
      this.onuser = function () { if (self.user) return; self.user = true; self.watchOlder(true); };
      this.uev = ["wheel", "touchstart", "keydown", "mousedown"];
      for (var j = 0; j < this.uev.length; j++) document.addEventListener(this.uev[j], this.onuser, { capture: true, passive: true });
      setTimeout(function () { self.ready = true; self.watchOlder(true); }, 300);
    },
    watchOlder: function (again) {
      if (!this.io) return;
      var tx = this.el.closest(".tx") || document, b = tx.querySelector("[data-load-older]");
      if (b !== this.olderEl || again) { this.io.disconnect(); this.olderEl = b; if (b) this.io.observe(b); }
    },
    destroyed: function () {
      document.removeEventListener("click", this.onclick, true); this.el.removeEventListener("click", this.onsf);
      for (var j = 0; j < this.uev.length; j++) document.removeEventListener(this.uev[j], this.onuser, true);
      if (this.io) this.io.disconnect();
    },
    bottom: function () { var s = scroller(this.el); s.scrollTop = s.scrollHeight; },
    beforeUpdate: function () {
      var s = scroller(this.el);
      this.fromBottom = s.scrollHeight - s.scrollTop;
      this.pinned = this.fromBottom - s.clientHeight < 80;
    },
    updated: function () {
      stamp();
      stepFold(this.el);
      var s = scroller(this.el);
      if (this.older) { s.scrollTop = s.scrollHeight - this.fromBottom; this.older = false; }
      else if (this.pinned) s.scrollTop = s.scrollHeight;
      this.watchOlder(true);
    }
  };
  // Timestamps: entries carry data-ts (ISO); CSS shows data-hm (local HH:MM), like the hub's quiet.js.
  function stamp(root) {
    var els = (root || document).querySelectorAll(".tx [data-ts]:not([data-hm])");
    for (var i = 0; i < els.length; i++) {
      var d = new Date(els[i].dataset.ts);
      if (isNaN(d)) continue;
      var hm = ("0" + d.getHours()).slice(-2) + ":" + ("0" + d.getMinutes()).slice(-2);
      els[i].dataset.hm = hm;
      var sm = els[i].tagName === "DETAILS" && els[i].querySelector(":scope>summary");
      if (sm) sm.dataset.hm = hm;
    }
    // local times in the chat: data-f="hm" 22:31, "wd" Mon 22:31; the full date on hover
    var ts = (root || document).querySelectorAll(".tx time.lt[datetime]:not([data-lt])");
    for (var j = 0; j < ts.length; j++) {
      var t = new Date(ts[j].getAttribute("datetime"));
      if (isNaN(t)) continue;
      var h = ("0" + t.getHours()).slice(-2) + ":" + ("0" + t.getMinutes()).slice(-2);
      ts[j].dataset.lt = "1";
      ts[j].textContent = ts[j].dataset.f === "wd" ? t.toLocaleDateString(undefined, { weekday: "short" }) + " " + h : h;
      ts[j].title = t.toLocaleString(undefined, { weekday: "short", day: "numeric", month: "short", year: "numeric", hour: "2-digit", minute: "2-digit" });
    }
  }
  // one stamp pass per frame, and only when nodes were added (robustness 14)
  var stampQ = false;
  new MutationObserver(function (ms) {
    if (stampQ) return;
    for (var i = 0; i < ms.length; i++) if (ms[i].addedNodes.length) { stampQ = true; requestAnimationFrame(function () { stampQ = false; stamp(); }); return; }
  }).observe(document.documentElement, { childList: true, subtree: true });
  // the session page's job list: jobs.js asks this hook to open it; the LiveView renders #jobs-dlg and keeps it fresh
  // Status line: show data-t text, at most one change per 1.5 s, no reflow.
  Hooks.StableText = {
    mounted: function () { this.t = 0; this.apply(); },
    updated: function () { this.apply(); },
    apply: function () {
      var el = this.el, self = this, now = Date.now(), wait = 1500 - (now - this.t);
      clearTimeout(this.tm);
      var set = function () { var v = el.getAttribute('data-t') || ''; if (el.textContent !== v) el.textContent = v; self.t = Date.now(); };
      if (wait <= 0) set(); else this.tm = setTimeout(set, wait);
    }
  };
  Hooks.JobsHost = {
    mounted: function () { window.plkJobsHost = this; },
    destroyed: function () { if (window.plkJobsHost === this) window.plkJobsHost = null; }
  };
  window.PoliankaHooks = Hooks;
  function boot() {
    if (!window.LiveView || !window.Phoenix) return;
    var csrf = document.querySelector("meta[name='csrf-token']").getAttribute("content");
    var ls = new window.LiveView.LiveSocket("/live", window.Phoenix.Socket, { params: { _csrf_token: csrf }, hooks: Hooks });
    // A sidebar click whose live_patch push fails (channel closed by a reconnect / hot reload / LV crash)
    // makes LiveView fall back to reloading window.location.href, which is still the PREVIOUS page: the chat
    // stayed on the old session until a manual refresh. Reload to the page the user last clicked instead.
    var redirect = ls.redirect;
    ls.redirect = function (to, flash, token) {
      var t = window.plkNavTarget;
      if (t && Date.now() - t.at < 30000 && to === window.location.href && t.href !== to) to = t.href;
      return redirect.call(ls, to, flash, token);
    };
    // The same click can also be lost silently: the socket drops while the patch is in flight, the channel
    // rejoins at the old URL and nothing tells the client. Once the socket is back, if the page the user last
    // clicked (nav.js: window.plkNavTarget) is still not the current one, go there.
    function reconcileNav(retry) {
      var t = window.plkNavTarget;
      if (!t) return;
      var u; try { u = new URL(t.href); } catch (_) { window.plkNavTarget = null; return; }
      if ((u.pathname === location.pathname && u.search === location.search) || Date.now() - t.at > 30000) { window.plkNavTarget = null; return; }
      if (retry) return setTimeout(function () { reconcileNav(false); }, 700);
      ls.redirect(t.href);
    }
    try { ls.getSocket().onOpen(function () { setTimeout(function () { reconcileNav(true); }, 600); }); } catch (_) {}
    ls.connect();
    window.liveSocket = ls;
    document.addEventListener("click", function (e) {
      if (e.target.closest("#theme-btn")) {
        var r = document.documentElement, t = r.dataset.theme === "light" ? "dark" : "light";
        r.dataset.theme = t; try { localStorage.setItem("plk.theme", t); } catch (x) {}
      }
    });
  }
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", boot); else boot();
})();

// 112 data saver (port of the hub's datasaver.js): mode auto/on/off from Settings (server-stored, mirrored into
// localStorage plk.ds via [data-ds-mode]); on = html.data-saver + cookie plk_ds=1; tapping a .ds-ph loads that one image.
(function(){
  function mode(){ var el=document.querySelector('[data-ds-mode]'); if(el){ try{localStorage.setItem('plk.ds',el.dataset.dsMode)}catch(e){} return el.dataset.dsMode; }
    try { return localStorage.getItem('plk.ds') || 'auto'; } catch (e) { return 'auto'; } }
  function slow(){ var c = navigator.connection; return !!(c && (c.saveData || /(^|-)2g$|^3g$/.test(c.effectiveType || ''))); }
  function on(){ var m = mode(); return m === 'on' || (m === 'auto' && slow()); }
  function sync(){ var want = on(), has = /(^|;\s*)plk_ds=1/.test(document.cookie);
    if (want !== has) document.cookie = 'plk_ds=' + (want ? '1' : '0') + ';path=/;max-age=31536000;samesite=lax';
    document.documentElement.classList.toggle('data-saver', want);
    var st = document.getElementById('ds-state'); if (st) st.textContent = want ? 'on now' : 'off now'; }
  window.polianka_ds = {on: on, sync: sync};
  sync();
  if (navigator.connection && navigator.connection.addEventListener) navigator.connection.addEventListener('change', sync);
  window.addEventListener('phx:page-loading-stop', sync);
  document.addEventListener('click', function(e){
    var b = e.target.closest && e.target.closest('[data-set-ds]');
    if (b) { try { localStorage.setItem('plk.ds', b.dataset.setDs); } catch (x) {} setTimeout(sync, 0); return; }
    var ph = e.target.closest && e.target.closest('.ds-ph[data-ds-src]');
    if (!ph) return;
    e.preventDefault(); e.stopPropagation();
    var img = document.createElement('img'); img.src = ph.dataset.dsSrc; img.alt = ph.dataset.dsAlt || 'image'; img.decoding = 'async';
    ph.replaceWith(img);
  }, true);
})();

// Folded .md blocks on cards (details.mdx[data-src]): load the rendered text the first time one opens.
function mdxLoad(d){if(!d.open||d.dataset.loaded)return;d.dataset.loaded='1';var b=d.querySelector('.mdx-body');fetch(d.dataset.src).then(function(r){if(!r.ok)throw r.status;return r.text()}).then(function(h){if(b)b.innerHTML=h}).catch(function(s){d.dataset.loaded='';if(b)b.innerHTML='<span class="small muted">'+(s===415?'binary file: use Download':'not uploaded yet')+'</span>'})}
document.addEventListener('toggle',function(e){var d=e.target;if(d.matches&&d.matches('details.mdx[data-src]'))mdxLoad(d)},true);
// short text attachments render already open (inline body): load them as they appear
(function(){function scan(){document.querySelectorAll('details.mdx[data-src][open]:not([data-loaded])').forEach(mdxLoad)}var t=null;new MutationObserver(function(){if(t)return;t=setTimeout(function(){t=null;scan()},50)}).observe(document.documentElement,{childList:true,subtree:true});document.addEventListener('DOMContentLoaded',scan);scan()})();
document.addEventListener('click',function(e){var c=e.target.closest&&e.target.closest('[data-mdclose]');if(!c)return;var d=c.closest('details');if(d){d.open=false;d.scrollIntoView({block:'nearest'})}});

// thinking rows: the Haiku one-line summary arrives after the row rendered (ThinkSum)
window.addEventListener("phx:think_sum", (e) => {
  const {key, line} = e.detail || {};
  if (!key || !line) return;
  document.querySelectorAll(`.tsum[data-tsum="${key}"]`).forEach((el) => { el.textContent = line; });
});
