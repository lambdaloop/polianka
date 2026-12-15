// Report page: the full-card popup viewer (port of the TS hub's feed.js PlkPop) and a figure lightbox.
// The popup is server-driven (ReportLive assigns :pop); the RpPop hook only opens/closes the native
// <dialog>, forwards keys (←/→, j/k, Esc) and keeps the URL hash (#pop=<id>) in sync.
// Clicks on interactive children of a card (links, figures, <details data-no-pop>, buttons) do not open it.
(function () {
  "use strict";
  if (window.__plkRpPop) return;
  window.__plkRpPop = true;
  var Hooks = window.PoliankaHooks || (window.PoliankaHooks = {});
  var NOPOP = "a[href], input, textarea, select, summary, label, video, [data-no-pop]";

  function lbOpenNow() { return !!document.querySelector("dialog.lightbox[open]"); }
  function hashId() { var m = /^#pop=(.+)$/.exec(location.hash); return m ? decodeURIComponent(m[1]) : null; }
  function setHash(id) {
    try {
      var base = location.pathname + location.search;
      if (id) history.replaceState(history.state, "", base + "#pop=" + encodeURIComponent(id));
      else if (hashId()) history.replaceState(history.state, "", base);
    } catch (e) {}
  }

  Hooks.RpPop = {
    mounted: function () {
      var self = this, d = this.el;
      d.addEventListener("cancel", function (e) { e.preventDefault(); self.pushEvent("popclose", {}); });
      d.addEventListener("click", function (e) {
        if (e.target === d || e.target.classList.contains("p-wrap")) self.pushEvent("popclose", {});
      });
      this.onKey = function (e) {
        if (!d.open || lbOpenNow() || e.ctrlKey || e.metaKey || e.altKey) return;
        var t = e.target;
        if (t && t.closest && t.closest("input, textarea, select, [contenteditable]")) return;
        var vs = (e.key === "ArrowUp" || e.key === "ArrowDown") && d.querySelector(".p-vs");
        if (vs || ["ArrowLeft", "ArrowRight", "j", "k"].indexOf(e.key) >= 0) {
          e.preventDefault(); e.stopPropagation(); self.pushEvent("popkey", {key: e.key});
        }
      };
      document.addEventListener("keydown", this.onKey, true);
      var h = hashId();
      if (h) this.pushEvent("pop", {id: h});
      this.sync();
    },
    updated: function () { this.sync(); },
    destroyed: function () { document.removeEventListener("keydown", this.onKey, true); document.documentElement.classList.remove("pop-open"); },
    sync: function () {
      var d = this.el, id = d.dataset.open;
      if (id) {
        if (!d.open) {
          this.from = document.activeElement;
          try { d.showModal(); } catch (e) { d.setAttribute("open", ""); }
          document.documentElement.classList.add("pop-open");
        }
        if (this.shown !== id) { var b = d.querySelector(".p-box"); if (b) b.scrollTop = 0; var pb = d.querySelector(".p-body"); if (pb) pb.focus({preventScroll: true}); }
        this.shown = id; setHash(id);
      } else {
        if (d.open) d.close();
        document.documentElement.classList.remove("pop-open");
        if (this.shown) { setHash(null); var f = this.from; if (f && document.contains(f)) { try { f.focus({preventScroll: true}); } catch (e) {} } }
        this.shown = null;
      }
    }
  };

  // ---- lightbox: any a[data-lightbox]; ←/→ page through the figures of the same card / strip / popup
  var LB = {d: null, set: [], i: 0};
  function lbBuild() {
    if (LB.d) return LB.d;
    var d = document.createElement("dialog");
    d.className = "lightbox rp-lb"; d.id = "lightbox"; d.setAttribute("aria-label", "Figure");
    d.innerHTML = '<div class="lb-wrap"><div class="lb-bar"><span class="lb-count"></span><a class="lb-orig" target="_blank" rel="noopener">original</a>' +
      '<button type="button" class="lb-x" aria-label="Close" title="Close (Esc)">✕</button></div>' +
      '<button type="button" class="lb-nav lb-prev" aria-label="Previous figure">‹</button><img alt="" />' +
      '<button type="button" class="lb-nav lb-next" aria-label="Next figure">›</button><div class="lb-cap"></div></div>';
    document.body.appendChild(d);
    d.addEventListener("click", function (e) {
      if (e.target.closest(".lb-x")) return d.close();
      if (e.target.closest(".lb-prev")) return lbShow(LB.i - 1);
      if (e.target.closest(".lb-next")) return lbShow(LB.i + 1);
      if (e.target === d || e.target.classList.contains("lb-wrap")) d.close();
    });
    d.addEventListener("keydown", function (e) {
      if (e.key === "ArrowLeft" || e.key === "k") { e.preventDefault(); e.stopPropagation(); lbShow(LB.i - 1); }
      else if (e.key === "ArrowRight" || e.key === "j") { e.preventDefault(); e.stopPropagation(); lbShow(LB.i + 1); }
    });
    LB.d = d; return d;
  }
  function lbShow(i) {
    if (i < 0 || i >= LB.set.length) return;
    LB.i = i;
    var a = LB.set[i], d = LB.d, n = LB.set.length;
    d.querySelector("img").src = a.getAttribute("href");
    d.querySelector("img").alt = a.dataset.caption || "";
    d.querySelector(".lb-cap").textContent = a.dataset.caption || "";
    d.querySelector(".lb-orig").href = a.dataset.full || a.getAttribute("href");
    d.querySelector(".lb-count").textContent = n > 1 ? (i + 1) + " / " + n : "";
    d.querySelector(".lb-count").hidden = n <= 1;
    d.querySelector(".lb-prev").hidden = d.querySelector(".lb-next").hidden = n <= 1;
    d.querySelector(".lb-prev").disabled = i <= 0; d.querySelector(".lb-next").disabled = i >= n - 1;
  }
  function lbOpen(a) {
    var d = lbBuild();
    var host = a.closest(".p-body, .f-card, .f-it, .rp-figs") || document;
    LB.set = Array.prototype.slice.call(host.querySelectorAll("a[data-lightbox]"));
    if (LB.set.indexOf(a) < 0) LB.set = [a];
    lbShow(LB.set.indexOf(a));
    if (!d.open) d.showModal();
  }
  window.PlkLightbox = {open: lbOpen};

  // capture phase: runs before LiveView's (window, bubble) phx-click handling
  document.addEventListener("click", function (e) {
    if (e.button || e.ctrlKey || e.metaKey || e.shiftKey || e.altKey) return;
    var t = e.target; if (!t || !t.closest) return;
    var a = t.closest("a[data-lightbox]");
    if (a) { e.preventDefault(); e.stopPropagation(); lbOpen(a); return; }
    // claim video: a click plays it (and pauses every other video); a second click pauses
    var vw = t.closest(".vw");
    if (vw && !t.closest("video[controls]")) {
      var v = vw.querySelector("video");
      if (v) {
        e.stopPropagation();
        if (v.paused) {
          document.querySelectorAll("video").forEach(function (o) { if (o !== v && !o.paused) o.pause(); });
          v.controls = true; v.play(); vw.classList.add("playing");
        } else { v.pause(); }
        return;
      }
    }
    var host = t.closest('[phx-click="pop"]');
    if (!host) return;
    var n = t.closest(NOPOP);
    if (n && n !== host && host.contains(n)) { e.stopPropagation(); return; }   // the child's own action only
    var sel = window.getSelection && window.getSelection();
    if (sel && String(sel).length > 0 && sel.anchorNode && host.contains(sel.anchorNode)) { e.stopPropagation(); return; }   // a text selection is not a click
  }, true);
  // Enter / Space on a focused card opens it
  document.addEventListener("keydown", function (e) {
    var t = e.target;
    if ((e.key === "Enter" || e.key === " ") && t && t.matches && t.matches('[phx-click="pop"][tabindex],[data-xtoggle][tabindex]')) { e.preventDefault(); t.click(); }
  });
})();
