// Server-rendered <dialog open phx-hook="AutoModal">: LiveView owns whether it exists or is open; this hook
// promotes it to a real modal (top layer: centred, backdrop, never clipped or left in the page flow) and
// routes Esc / backdrop clicks to its [data-dlg-close] button, so the server state stays the source of truth.
(function () {
  "use strict";
  if (window.__plkAutoModal) return;
  window.__plkAutoModal = true;
  var Hooks = window.PoliankaHooks || (window.PoliankaHooks = {});

  function modal(d) { try { return d.matches(":modal"); } catch (e) { return false; } }
  function closeBtn(d) { return d.querySelector("[data-dlg-close]"); }
  function dismiss(d) { var b = closeBtn(d); if (b) b.click(); else d.close(); }
  // close() is a no-op once `open` is gone, but the dialog stays in the top layer and the page stays inert:
  // put `open` back first so close() really runs
  function forceClose(d) {
    try { if (!d.hasAttribute("open")) d.setAttribute("open", ""); d.close(); } catch (e) {}
  }
  function hiddenEl(d) {
    if (!d.isConnected || d.hidden) return true;
    var s = window.getComputedStyle(d);
    return s.display === "none" || s.visibility === "hidden";
  }
  // safety net: after any LiveView patch, no hidden or detached dialog may stay modal (it blocks every click)
  function releaseStuck() {
    var ms = document.querySelectorAll("dialog");
    for (var i = 0; i < ms.length; i++) {
      var d = ms[i];
      if (modal(d) && (!d.hasAttribute("open") || hiddenEl(d))) { forceClose(d); }
    }
  }
  window.PoliankaReleaseModals = releaseStuck;
  window.addEventListener("phx:page-loading-stop", releaseStuck);
  document.addEventListener("plk:dlg-close", function () { setTimeout(releaseStuck, 0); }, true);

  Hooks.AutoModal = {
    mounted: function () {
      var d = this.el;
      // Esc: the server closes it when the dialog has its own phx-window-keydown, else the close button does
      d.addEventListener("cancel", function (e) {
        e.preventDefault();
        if (!d.hasAttribute("phx-window-keydown")) dismiss(d);
      });
      // a press that starts and ends on the backdrop (the dialog box itself, outside its body) closes it
      var downOnSelf = false;
      d.addEventListener("pointerdown", function (e) { downOnSelf = e.target === d; });
      d.addEventListener("click", function (e) { if (e.target === d && downOnSelf) dismiss(d); downOnSelf = false; });
      // a modal dialog that loses `open` (server patch) or is hidden (JS.hide) without close() keeps the rest of
      // the page inert: watch for both and close it properly
      var self = this;
      this._mo = new MutationObserver(function () { self.sync(); });
      this._mo.observe(d, {attributes: true, attributeFilter: ["open", "style", "class", "hidden"]});
      this.sync();
    },
    updated: function () { this.sync(); },
    destroyed: function () {
      if (this._mo) this._mo.disconnect();
      if (modal(this.el)) forceClose(this.el);
      releaseStuck();
    },
    sync: function () {
      var d = this.el, want = d.hasAttribute("open") && !hiddenEl(d);
      if (!want && modal(d)) { forceClose(d); return; }
      if (want && !modal(d)) {
        d.removeAttribute("open");
        try { d.showModal(); } catch (e) { d.setAttribute("open", ""); }
        var f = d.querySelector("[autofocus]");
        if (f) f.focus();
      }
    }
  };

  // <details class="modelsel" phx-hook="MpOpen">: a picker opened before the LiveView connected (its phx-click was
  // never sent) or opened from the keyboard asks for its list once connected / on toggle (the server ignores repeats)
  Hooks.MpOpen = {
    // the first list load re-renders the picker and the patch can drop the browser-owned `open` (the list then
    // shut as soon as it arrived): remember the reader's open/closed per picker and restore it after each patch
    mounted: function () {
      var el = this.el, self = this, want = (window.__mpOpen = window.__mpOpen || {});
      if (want[el.id] && !el.open) el.open = true;
      function ask() { want[el.id] = el.open; if (el.open) self.pushEventTo(el, "open", {}); }
      el.addEventListener("toggle", ask);
      ask();
    },
    updated: function () {
      var want = window.__mpOpen || {};
      if (want[this.el.id] && !this.el.open) this.el.open = true;
    }
  };

  // <details data-fold phx-hook="Fold">: foldable cards and lines remember open / folded per card for this browser
  // session (sessionStorage); the server's default applies until the reader toggles one.
  Hooks.Fold = {
    mounted: function () {
      var el = this.el, k = "fold:" + location.pathname.replace(/\/report$/, "") + ":" + el.id;
      try { var v = sessionStorage.getItem(k); if (v !== null) el.open = v === "1"; } catch (e) {}
      this._t = function () { try { sessionStorage.setItem(k, el.open ? "1" : "0"); } catch (e) {} };
      el.addEventListener("toggle", this._t);
      tcApply(el);
    },
    updated: function () { tcApply(this.el); },
    destroyed: function () { if (this._t) this.el.removeEventListener("toggle", this._t); }
  };

  // H27: a tool card's Show all (output) and Raw (markdown arg) choices, per card for this browser session, kept
  // when LiveView re-renders the card (TS transcript.js keepOpen)
  function tcKey(card, w) { return "tc" + w + ":" + location.pathname + ":" + card.id; }
  function tcGet(card, w) { try { return sessionStorage.getItem(tcKey(card, w)) === "1"; } catch (e) { return false; } }
  function tcSet(card, w, on) { try { if (on) sessionStorage.setItem(tcKey(card, w), "1"); else sessionStorage.removeItem(tcKey(card, w)); } catch (e) {} }
  function setAll(card, on) {
    var b = card.querySelector("[data-tres-all]"), pre = card.querySelector("pre.tres");
    if (!b || !pre) return;
    pre.classList.toggle("all", on);
    b.textContent = on ? "Collapse" : "Show all (" + b.dataset.lines + " lines)";
  }
  function setRaw(card, on) {
    var b = card.querySelector("[data-tc-raw]"), md = card.querySelector("[data-tc-md]"), src = card.querySelector("[data-tc-src]");
    if (!b || !md || !src) return;
    md.hidden = on; src.hidden = !on;
    b.setAttribute("aria-pressed", on ? "true" : "false");
    b.textContent = on ? "Rendered" : "Raw";
  }
  function tcApply(card) { if (card.id) { setAll(card, tcGet(card, "all")); setRaw(card, tcGet(card, "raw")); } }
  window.__tcApply = tcApply;
  document.addEventListener("click", function (ev) {
    var b = ev.target.closest && ev.target.closest("[data-tres-all],[data-tc-raw]");
    if (!b) return;
    var card = b.closest(".entry.tool");
    if (!card || !card.id) return;
    ev.preventDefault();
    var w = b.hasAttribute("data-tres-all") ? "all" : "raw", on = !tcGet(card, w);
    if (w === "all" && on && b.dataset.src && !b.dataset.loaded) {
      // the page holds only the first part of a long output: fetch the whole call and swap its output in
      b.dataset.loaded = "1"; b.textContent = "Loading…";
      fetch(b.dataset.src, {credentials: "same-origin"}).then(function (r) { return r.ok ? r.text() : Promise.reject(r.status); })
        .then(function (h) {
          var full = new DOMParser().parseFromString(h, "text/html").querySelector("pre.tres"), pre = card.querySelector("pre.tres");
          if (full && pre) pre.textContent = full.textContent;
        })
        .catch(function () { delete b.dataset.loaded; })
        .then(function () { tcSet(card, w, on); setAll(card, on); });
      return;
    }
    tcSet(card, w, on);
    if (w === "all") setAll(card, on); else setRaw(card, on);
  });
})();

// Answered cards fold at once: a click on an answer (ask buttons, the free-text form, the Start popup) folds every
// copy of that card on the page to one line showing the answer, before the server replies. Kept per browser
// session (sessionStorage "asksent:<id>") and re-applied when LiveView re-renders the card, until the server
// shows the decided outcome line instead, or for ASK_TTL ms at most (a click whose answer never landed must not
// leave a "✓ grant sent" on a card that is still open).
(function () {
  var NEG = /^(no|reject|rejected|deny|denied|cancel|stop|decline|skip|never)\b/i;
  function verdict(id, label) {
    label = (label || "").replace(/\s+/g, " ").trim();
    if (label.length > 60) label = label.slice(0, 59) + "…";
    return (NEG.test(id || label) ? "✕ " : "✓ ") + (label || "Answered");
  }
  var ASK_TTL = 15000;
  function key(id) { return "asksent:" + id; }
  function apply(id, v) {
    var cards = document.querySelectorAll('[data-pc="ask:' + id + '"]');
    for (var i = 0; i < cards.length; i++) {
      var c = cards[i];
      if (!c.classList.contains("ask")) continue;          // decided outcome lines are already one line
      if (c.classList.contains("ask-sent") && c.dataset.sent === v) continue;
      c.classList.add("ask-sent"); c.dataset.sent = v;
      var head = c.querySelector(".pc-head"), tag = head && head.querySelector(".ask-verdict");
      if (head && !tag) { tag = document.createElement("b"); tag.className = "ask-verdict"; head.insertBefore(tag, head.firstChild); }
      if (tag) tag.textContent = v;
      var f = c.closest("details.fold");
      if (f) {
        var s = f.querySelector(":scope > summary .mnr-s"), take = c.querySelector(".pc-take");
        f.classList.add("fold-sent");
        if (s) s.textContent = v + " · " + ((take && take.textContent) || s.textContent);
        if (f.open) f.open = false;
        try { sessionStorage.setItem("fold:" + location.pathname.replace(/\/report$/, "") + ":" + f.id, "0"); } catch (e) {}
      }
    }
  }
  function unapply(id) {
    var cards = document.querySelectorAll('[data-pc="ask:' + id + '"].ask-sent');
    for (var i = 0; i < cards.length; i++) {
      var c = cards[i], tag = c.querySelector(".ask-verdict");
      c.classList.remove("ask-sent"); delete c.dataset.sent;
      if (tag) tag.remove();
      var f = c.closest("details.fold"); if (f) f.classList.remove("fold-sent");
    }
  }
  setInterval(reapply, 5000);
  function sent(id, label, optId) {
    if (!id) return;
    var v = verdict(optId, label);
    try { sessionStorage.setItem(key(id), JSON.stringify({v: v, t: Date.now()})); } catch (e) {}
    apply(id, v);
  }
  window.PoliankaAnswered = sent;
  function reapply() {
    try {
      for (var i = 0; i < sessionStorage.length; i++) {
        var k = sessionStorage.key(i);
        if (!k || k.indexOf("asksent:") !== 0) continue;
        var r = null; try { r = JSON.parse(sessionStorage.getItem(k)); } catch (e) {}
        if (!r || !r.t || Date.now() - r.t > ASK_TTL) { sessionStorage.removeItem(k); i--; unapply(k.slice(8)); continue; }
        apply(k.slice(8), r.v);
      }
    } catch (e) {}
  }
  document.addEventListener("click", function (e) {
    var b = e.target.closest && e.target.closest('button[phx-click="answer"][phx-value-ask]');
    if (b) sent(b.getAttribute("phx-value-ask"), b.textContent, b.getAttribute("phx-value-answer"));
  }, true);
  document.addEventListener("submit", function (e) {
    var f = e.target;
    if (!f.matches || !f.matches('form[phx-submit="answer"]')) return;
    var a = f.querySelector('input[name="ask"]'), t = f.querySelector('input[name="answer"]');
    if (a && t && t.value.trim()) sent(a.value, t.value, "");
  }, true);
  var pend = false;
  new MutationObserver(function () {
    if (pend) return; pend = true;
    requestAnimationFrame(function () { pend = false; reapply(); });
  }).observe(document.documentElement, {childList: true, subtree: true});
  document.addEventListener("DOMContentLoaded", reapply);
})();
