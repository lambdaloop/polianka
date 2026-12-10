// The sidebar's live order (PoliankaWeb.Sidebar.Events.side_hold/3). While the pointer, a touch, focus or a
// scroll is in the sidebar the page holds the topic order, so a live re-sort never moves a row under Lili's
// hand; a moment after she leaves it is released and the server sorts. Rows that moved then slide from where
// they were to where they are (transform only: no layout shift, nothing to click moves while held).
(function () {
  var held = false, timer = null, touchy = false, snap = null;
  var reduce = window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)");
  function side() { return document.getElementById("side"); }
  function inSide(n) { var s = side(); return !!(s && n && s.contains(n)); }
  function push(on) {
    var h = window.__sideHook;
    if (h && h.pushEvent) { try { h.pushEvent("side_hold", { on: on }); } catch (e) {} }
  }
  function hold() {
    clearTimeout(timer); timer = null;
    if (!held) { held = true; push(true); }
  }
  function release(ms) {
    clearTimeout(timer);
    timer = setTimeout(function () {
      timer = null;
      var s = side();
      if (!held) return;
      if (s && ((!touchy && s.matches(":hover")) || s.contains(document.activeElement))) return;
      held = false; push(false);
    }, ms);
  }
  document.addEventListener("pointerover", function (e) {
    touchy = e.pointerType === "touch";
    if (inSide(e.target)) hold();
  }, true);
  document.addEventListener("pointerout", function (e) {
    if (inSide(e.target) && !inSide(e.relatedTarget)) release(touchy ? 3000 : 800);
  }, true);
  document.addEventListener("pointerdown", function (e) {
    touchy = e.pointerType === "touch";
    if (inSide(e.target)) { hold(); if (touchy) release(3000); }
  }, true);
  document.addEventListener("scroll", function (e) {
    if (inSide(e.target) || e.target === side()) { hold(); release(touchy ? 3000 : 1500); }
  }, true);
  document.addEventListener("focusin", function (e) { if (inSide(e.target)) hold(); }, true);
  document.addEventListener("focusout", function (e) {
    if (inSide(e.target) && !inSide(e.relatedTarget)) release(800);
  }, true);
  // the hook is new on every page: a page joined while held starts unheld on the server, so tell it again
  window.addEventListener("phx:page-loading-stop", function () { if (held) push(true); });

  function rows() {
    var t = document.getElementById("side-tree"), m = {}, keys = [];
    if (!t) return null;
    t.querySelectorAll(".sb-topic[data-key]").forEach(function (e) {
      m[e.dataset.key] = e.getBoundingClientRect().top; keys.push(e.dataset.key);
    });
    return { top: m, keys: keys.join(" ") };
  }
  window.PlkSideSnap = function () { snap = rows(); };
  window.PlkSideMoved = function () {
    var was = snap; snap = null;
    if (!was || (reduce && reduce.matches)) return;
    var now = rows();
    if (!now || now.keys === was.keys) return;
    var t = document.getElementById("side-tree");
    t.querySelectorAll(".sb-topic[data-key]").forEach(function (e) {
      var a = was.top[e.dataset.key], d = a == null ? 0 : a - e.getBoundingClientRect().top;
      if (Math.abs(d) < 1) return;
      e.style.transition = "none";
      e.style.transform = "translateY(" + d + "px)";
      requestAnimationFrame(function () {
        requestAnimationFrame(function () {
          e.style.transition = "transform .25s ease";
          e.style.transform = "";
          setTimeout(function () { e.style.transition = ""; }, 300);
        });
      });
    });
  };
})();
