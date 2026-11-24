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
      this.el.addEventListener("keydown", function (ev) {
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
      });
      // 87: what was submitted stays in localStorage ("pend:<nid>") until the transcript shows it; after a
      // reload or reconnect it comes back as an unconfirmed bubble with Resend
      this.pkey = "pend:" + key.slice(6);
      this.inflight = {};
      this.el.addEventListener("submit", function () {
        var t = self.ta.value;
        if (t.trim()) self.pend(function (a) { a.push({ idem: self.idem.value, text: t, mode: (self.el.querySelector("[name=as]:checked") || {}).value || "send", at: Date.now() }); return a; });
        // optimistic echo: LiveView serializes the form during this very event, so clear the box and show
        // the bubble right after it (next task), without waiting for the server round trip. "send_failed"
        // (or no answer within 6 s) puts the text back; "sent" confirms and the server bubble takes over.
        var idem = self.idem.value, att = self.el.querySelector(".attached");
        if (!t.trim() || (att && att.childElementCount) || !window.liveSocket || !liveSocket.isConnected()) return;
        setTimeout(function () { self.optimistic(idem, t); }, 0);
      }, true);
      this.handleEvent("sent", function (p) {
        if (key !== "draft:" + p.nid) return;
        // optimistic path: the box was cleared and the idem rotated at submit; the server bubble (same id)
        // replaces the ghost in this patch
        if (self.settle(p.idem)) return;
        self.ta.value = ""; self.grow();
        try { localStorage.removeItem(key); } catch (e) {}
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
    destroyed: function () { if (this.onstorage) window.removeEventListener("storage", this.onstorage); },
    // show the sent text at once: clear the composer, rotate the idem key (a second message typed while
    // this one is in flight must not reuse it), and add a ghost bubble that the server's own pending
    // bubble (same id) patches over
    optimistic: function (idem, text) {
      var self = this, nid = this.el.dataset.draft.slice(6), box = document.getElementById("transcript-" + nid), gid = "e-pend-" + String(idem).replace(/[^A-Za-z0-9_-]/g, "_");
      this.ta.value = ""; this.grow();
      try { localStorage.removeItem(this.el.dataset.draft); } catch (e) {}
      this.idem.value = rid(); sessionStorage.setItem("idem:" + this.el.dataset.draft, this.idem.value);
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
      this.inflight[idem] = { text: text, ghost: ghost, timer: setTimeout(function () { self.revert(idem); }, 6000) };
    },
    settle: function (idem) {
      var f = this.inflight[idem]; if (!f) return false;
      clearTimeout(f.timer); delete this.inflight[idem];
      return true;
    },
    revert: function (idem) {
      var f = this.inflight[idem]; if (!f) return;
      clearTimeout(f.timer); delete this.inflight[idem];
      if (f.ghost && f.ghost.parentNode) f.ghost.parentNode.removeChild(f.ghost);
      var cur = this.ta.value;
      this.ta.value = cur ? f.text + "\n" + cur : f.text; this.grow();
      try { localStorage.setItem(this.el.dataset.draft, this.ta.value); } catch (e) {}
      if (!cur) { this.idem.value = idem; sessionStorage.setItem("idem:" + this.el.dataset.draft, idem); }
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
  // Step folds (spec 2.2): tool calls, thinking and notices between two messages fold into one line
  // "▸ 12 steps · 9 tool calls · thinking · 1 notice · 1 failed"; a click opens the rows. The run at
  // the end of the transcript (the live turn) stays open until a message follows it.
  var sfOpen = {};
  function sfKind(n) {
    if (n.nodeType !== 1 || n.classList.contains("sf-line")) return "line";
    var c = n.classList;
    if (n.hidden || c.contains("folded") || c.contains("mnr-dup")) return "skip";
    if (c.contains("thinking")) return "think";
    if (c.contains("tool")) return c.contains("err") ? "fail" : "tool";
    if (c.contains("hnotes")) return n.querySelector(".user") ? null : "notice";
    if (c.contains("mnr") || c.contains("ctxsum") || c.contains("trace")) return c.contains("mnr-err") ? "fail" : "notice";
    return null;
  }
  function sfLabel(st) {
    var p = [st.n + (st.n === 1 ? " step" : " steps")];
    var calls = st.tool + st.fail;
    if (calls) p.push(calls + (calls === 1 ? " tool call" : " tool calls"));
    if (st.think) p.push("thinking");
    if (st.notice) p.push(st.notice + (st.notice === 1 ? " notice" : " notices"));
    if (st.fail) p.push(st.fail + " failed");
    return p.join(" · ");
  }
  function stepFold(el) {
    var kids = Array.prototype.slice.call(el.children), runs = [], cur = null;
    kids.forEach(function (n) {
      var k = sfKind(n);
      if (k === "line" || k === "skip") { if (cur && k === "skip") cur.skip.push(n); return; }
      if (k === null) { if (cur) { runs.push(cur); cur = null; } return; }
      if (!cur) cur = { nodes: [], skip: [], n: 0, tool: 0, fail: 0, think: 0, notice: 0 };
      cur.nodes.push(n); cur.n++; cur[k]++;
    });
    // a trailing run is the live turn: leave it open
    var keep = {};
    runs.forEach(function (r) {
      if (r.n < 2) return;
      var head = r.nodes[0], key = head.id, lid = "sf-" + key;
      keep[lid] = 1;
      var line = document.getElementById(lid);
      if (!line) {
        line = document.createElement("div");
        line.id = lid; line.className = "entry sf-line mnr"; line.dataset.run = key;
        line.setAttribute("role", "button"); line.tabIndex = 0;
      }
      if (line.nextElementSibling !== head) el.insertBefore(line, head);
      var open = !!sfOpen[key];
      var txt = (open ? "▾ " : "▸ ") + sfLabel(r);
      if (line.textContent !== txt) line.textContent = txt;
      line.classList.toggle("sf-has-fail", r.fail > 0);
      line.setAttribute("aria-expanded", open ? "true" : "false");
      r.nodes.concat(r.skip).forEach(function (n) { n.classList.toggle("sf-hide", !open); });
    });
    // lines whose run is gone, and rows no longer in a folded run
    Array.prototype.forEach.call(el.querySelectorAll(":scope>.sf-line"), function (l) { if (!keep[l.id]) l.remove(); });
    if (cur) cur.nodes.concat(cur.skip).forEach(function (n) { n.classList.remove("sf-hide"); });
    kids.forEach(function (n) { if (n.classList && n.classList.contains("sf-hide") && sfKind(n) === null) n.classList.remove("sf-hide"); });
  }
  window.plkStepFold = stepFold;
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
            if (es[i].isIntersecting && !self.loading && self.ready) {
              self.loading = true; self.older = true;
              self.pushEvent("load_older", {}, function () { self.loading = false; });
            }
          }
        }, { rootMargin: "600px 0px 0px 0px" });
        this.watchOlder();
      }
      // no auto-load until the page has been shown at the bottom
      setTimeout(function () { self.ready = true; self.watchOlder(true); }, 300);
    },
    watchOlder: function (again) {
      if (!this.io) return;
      var tx = this.el.closest(".tx") || document, b = tx.querySelector("[data-load-older]");
      if (b !== this.olderEl || again) { this.io.disconnect(); this.olderEl = b; if (b) this.io.observe(b); }
    },
    destroyed: function () { document.removeEventListener("click", this.onclick, true); this.el.removeEventListener("click", this.onsf); if (this.io) this.io.disconnect(); },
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
      els[i].title = els[i].title || d.toLocaleString();
      var sm = els[i].tagName === "DETAILS" && els[i].querySelector(":scope>summary");
      if (sm) sm.dataset.hm = hm;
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

// transcript view filter (session header "Everything ▾" popover): state on <html> so LiveView patches keep it
(function(){
  var NAMES={all:'Everything',msgs:'Messages',notools:'No tools',nothink:'No thinking',errors:'Errors'};
  function apply(k){
    if(!NAMES[k])k='all';
    if(k==='all')delete document.documentElement.dataset.txf;else document.documentElement.dataset.txf=k;
    document.querySelectorAll('[data-view-l]').forEach(function(e){e.textContent=NAMES[k]});
    document.querySelectorAll('[data-txf-k]').forEach(function(b){b.setAttribute('aria-pressed',b.dataset.txfK===k?'true':'false')});
  }
  document.addEventListener('click',function(e){var b=e.target.closest&&e.target.closest('[data-txf-k]');if(b)apply(b.dataset.txfK)});
  // reset on navigation to another page (labels re-render as "Everything")
  window.addEventListener('phx:page-loading-stop',function(){apply(document.documentElement.dataset.txf||'all')});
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
