// Zoom lightbox for every page: inline images (a[data-lightbox], markdown images, transcript images) and
// drawn mermaid diagrams. Full-viewport, fits the screen, wheel / pinch zoom around the pointer, drag to pan,
// double-click or double-tap toggles 1x / 2.5x, Esc, ✕ or a backdrop click close it.
// Zoom resizes the element (the SVG stays vector, images switch to the original when enlarged), never a
// CSS scale of a bitmap. Registered on window in the capture phase so it runs before pop.js and LiveView.
(function () {
  "use strict";
  if (window.PlkZoom) return;
  var MAX = 12, MIN = 1;
  var Z = { d: null, stage: null, box: null, el: null, set: [], i: 0, nw: 0, nh: 0, bw: 0, bh: 0, s: 1, x: 0, y: 0, full: null, hi: false };

  function build() {
    if (Z.d) return Z.d;
    var d = document.createElement("dialog");
    d.className = "lightbox zlb"; d.id = "zlb"; d.setAttribute("aria-label", "Zoomed view");
    d.innerHTML = '<div class="zl-stage"><div class="zl-box"></div></div>' +
      '<div class="zl-bar"><span class="zl-count"></span>' +
      '<button type="button" class="zl-out" aria-label="Zoom out" title="Zoom out (-)">−</button>' +
      '<button type="button" class="zl-fit" aria-label="Fit" title="Fit (0)">fit</button>' +
      '<button type="button" class="zl-in" aria-label="Zoom in" title="Zoom in (+)">+</button>' +
      '<a class="zl-orig" target="_blank" rel="noopener">original</a>' +
      '<button type="button" class="zl-x" autofocus aria-label="Close" title="Close (Esc)">✕</button></div>' +
      '<button type="button" class="zl-nav zl-prev" aria-label="Previous">‹</button>' +
      '<button type="button" class="zl-nav zl-next" aria-label="Next">›</button>' +
      '<div class="zl-cap"></div>';
    document.body.appendChild(d);
    Z.d = d; Z.stage = d.querySelector(".zl-stage"); Z.box = d.querySelector(".zl-box");
    d.addEventListener("click", function (e) {
      var t = e.target;
      if (t.closest(".zl-x")) return close();
      if (t.closest(".zl-in")) return zoomAt(Z.s * 1.6);
      if (t.closest(".zl-out")) return zoomAt(Z.s / 1.6);
      if (t.closest(".zl-fit")) return fit();
      if (t.closest(".zl-prev")) return show(Z.i - 1);
      if (t.closest(".zl-next")) return show(Z.i + 1);
      if ((t === d || t === Z.stage) && !Z.moved) close();
    });
    d.addEventListener("keydown", function (e) {
      if (e.key === "ArrowLeft") { e.preventDefault(); e.stopPropagation(); show(Z.i - 1); }
      else if (e.key === "ArrowRight") { e.preventDefault(); e.stopPropagation(); show(Z.i + 1); }
      else if (e.key === "+" || e.key === "=") { e.preventDefault(); zoomAt(Z.s * 1.6); }
      else if (e.key === "-") { e.preventDefault(); zoomAt(Z.s / 1.6); }
      else if (e.key === "0") { e.preventDefault(); fit(); }
    });
    d.addEventListener("close", function () { Z.box.replaceChildren(); Z.el = null; document.documentElement.classList.remove("zl-on"); });
    Z.stage.addEventListener("wheel", function (e) {
      e.preventDefault();
      var r = Z.stage.getBoundingClientRect();
      zoomAt(Z.s * Math.exp(-e.deltaY * (e.ctrlKey ? 0.01 : 0.0025)), e.clientX - r.left, e.clientY - r.top);
    }, { passive: false });
    // pointers: one = pan, two = pinch
    var P = new Map(), start = null, lastTap = 0;
    Z.stage.addEventListener("pointerdown", function (e) {
      if (e.target.closest("a, button, video")) return;
      if (P.size === 0) Z.sw = { x: e.clientX, y: e.clientY, t: Date.now() };
      try { Z.stage.setPointerCapture(e.pointerId); } catch (_) {}
      P.set(e.pointerId, { x: e.clientX, y: e.clientY });
      Z.moved = false;
      start = snap();
      if (P.size === 1) {
        var now = Date.now();
        if (now - lastTap < 300) { var r = Z.stage.getBoundingClientRect(); zoomAt(Z.s > 1.05 ? 1 : 2.5, e.clientX - r.left, e.clientY - r.top); lastTap = 0; Z.moved = true; }
        else lastTap = now;
      }
    });
    Z.stage.addEventListener("pointermove", function (e) {
      if (!P.has(e.pointerId)) return;
      P.set(e.pointerId, { x: e.clientX, y: e.clientY });
      var c = snap();
      if (!start || c.n !== start.n) { start = c; return; }
      if (Math.abs(c.cx - start.cx) + Math.abs(c.cy - start.cy) > 4) Z.moved = true;
      if (c.n === 2 && start.dist > 0) {
        var r = Z.stage.getBoundingClientRect();
        Z.x += c.cx - start.cx; Z.y += c.cy - start.cy;
        zoomAt(Z.s * c.dist / start.dist, c.cx - r.left, c.cy - r.top);
        Z.moved = true;
      } else { Z.x += c.cx - start.cx; Z.y += c.cy - start.cy; layout(); }
      start = c;
    });
    function up(e) {
      // swipe left/right (not zoomed): next / previous
      if (Z.sw && P.size === 1 && Z.s <= 1.01 && Z.set.length > 1) {
        var dx = e.clientX - Z.sw.x, dy = e.clientY - Z.sw.y;
        if (Math.abs(dx) > 50 && Math.abs(dx) > 1.5 * Math.abs(dy) && Date.now() - Z.sw.t < 800) { Z.sw = null; P.delete(e.pointerId); Z.moved = true; setTimeout(function () { Z.moved = false; }, 0); show(Z.i + (dx < 0 ? 1 : -1)); return; }
      }
      P.delete(e.pointerId); start = snap(); if (Z.moved) setTimeout(function () { Z.moved = false; }, 0); }
    Z.stage.addEventListener("pointerup", up);
    Z.stage.addEventListener("pointercancel", up);
    function snap() {
      var ps = Array.from(P.values()), n = ps.length;
      if (!n) return { n: 0, cx: 0, cy: 0, dist: 0 };
      var cx = ps.reduce(function (a, p) { return a + p.x; }, 0) / n, cy = ps.reduce(function (a, p) { return a + p.y; }, 0) / n;
      var dist = n > 1 ? Math.hypot(ps[0].x - ps[1].x, ps[0].y - ps[1].y) : 0;
      return { n: n, cx: cx, cy: cy, dist: dist };
    }
    window.addEventListener("resize", function () { if (d.open) { base(); layout(); } });
    return d;
  }

  function close() { if (Z.d && Z.d.open) Z.d.close(); }

  // fitted size at scale 1: the whole thing visible (images no larger than 2x their pixels)
  function base() {
    var W = Z.stage.clientWidth, H = Z.stage.clientHeight;
    if (!Z.nw || !Z.nh) { Z.bw = W; Z.bh = H; return; }
    var k = Math.min(W / Z.nw, H / Z.nh);
    if (Z.el && Z.el.tagName === "IMG") k = Math.min(k, 2);
    Z.bw = Z.nw * k; Z.bh = Z.nh * k;
  }
  function clampPan() {
    var W = Z.stage.clientWidth, H = Z.stage.clientHeight, w = Z.bw * Z.s, h = Z.bh * Z.s;
    var mx = Math.max(0, (w - W) / 2), my = Math.max(0, (h - H) / 2);
    Z.x = Math.max(-mx, Math.min(mx, Z.x)); Z.y = Math.max(-my, Math.min(my, Z.y));
  }
  function layout() {
    if (!Z.el) return;
    clampPan();
    var W = Z.stage.clientWidth, H = Z.stage.clientHeight, w = Z.bw * Z.s, h = Z.bh * Z.s;
    Z.el.style.width = w + "px"; Z.el.style.height = h + "px";
    Z.el.style.left = ((W - w) / 2 + Z.x) + "px"; Z.el.style.top = ((H - h) / 2 + Z.y) + "px";
    Z.d.classList.toggle("zl-zoomed", Z.s > 1.01);
    if (!Z.hi && Z.full && Z.el.tagName === "IMG" && w > Z.nw * 1.05) { Z.hi = true; Z.el.src = Z.full; }
  }
  function zoomAt(s2, px, py) {
    s2 = Math.max(MIN, Math.min(MAX, s2));
    var W = Z.stage.clientWidth, H = Z.stage.clientHeight;
    if (px == null) { px = W / 2; py = H / 2; }
    // keep the point under the pointer still: its offset from the stage centre scales with s
    var ox = px - W / 2 - Z.x, oy = py - H / 2 - Z.y, k = s2 / Z.s;
    Z.x = px - W / 2 - ox * k; Z.y = py - H / 2 - oy * k; Z.s = s2;
    layout();
  }
  function fit() { Z.s = 1; Z.x = 0; Z.y = 0; layout(); }

  function itemOf(t) {
    var svg = t.closest(".mmd-fig");
    if (svg) return { kind: "svg", src: svg.querySelector("svg"), cap: "diagram" };
    var a = t.closest("a[data-lightbox], a.md-imgl, .timgs a");
    if (a && a.dataset.video) return { kind: "video", a: a, src: a.dataset.video, full: a.getAttribute("href") || a.dataset.video, cap: a.dataset.caption || "" };
    if (a) {
      var img = a.querySelector("img");
      return { kind: "img", a: a, src: a.getAttribute("href"), full: a.dataset.full || (a.classList.contains("md-imgl") ? null : a.getAttribute("href")), cap: a.dataset.caption || (img && img.alt) || "" };
    }
    return null;
  }

  function show(i) {
    if (i < 0 || i >= Z.set.length) return;
    Z.i = i;
    var it = Z.set[i], n = Z.set.length, el;
    Z.s = 1; Z.x = 0; Z.y = 0; Z.hi = false; Z.full = null;
    if (it.kind === "svg") {
      el = it.src.cloneNode(true);
      var vb = el.viewBox && el.viewBox.baseVal, bb = it.src.getBoundingClientRect();
      Z.nw = vb && vb.width ? vb.width : bb.width; Z.nh = vb && vb.height ? vb.height : bb.height;
      el.removeAttribute("style"); el.removeAttribute("width"); el.removeAttribute("height");
      el.setAttribute("preserveAspectRatio", "xMidYMid meet");
      el.classList.add("zl-el", "zl-svg");
      Z.box.replaceChildren(el); Z.el = el; base(); layout();
    } else if (it.kind === "video") {
      el = document.createElement("video");
      el.className = "zl-el zl-vid"; el.controls = true; el.playsInline = true; el.preload = "metadata";
      el.onloadedmetadata = function () { if (Z.el !== el) return; Z.nw = el.videoWidth; Z.nh = el.videoHeight; base(); layout(); };
      Z.nw = 0; Z.nh = 0;
      Z.box.replaceChildren(el); Z.el = el; el.src = it.src; base(); layout();
      var pr = el.play(); if (pr && pr.catch) pr.catch(function () {});
    } else {
      el = new Image();
      el.className = "zl-el zl-img"; el.alt = it.cap; el.draggable = false;
      var hrefImg = it.src;
      // view1600 for the first paint; the original when zoomed past its pixels
      Z.full = it.full && it.full !== hrefImg ? it.full : null;
      el.onload = function () { if (Z.el !== el || Z.hi) return; Z.nw = el.naturalWidth; Z.nh = el.naturalHeight; base(); layout(); };
      Z.nw = 0; Z.nh = 0;
      Z.box.replaceChildren(el); Z.el = el; el.src = hrefImg; base(); layout();
    }
    var d = Z.d;
    d.querySelector(".zl-cap").textContent = it.cap && it.cap !== "diagram" ? it.cap : "";
    var o = d.querySelector(".zl-orig");
    o.hidden = it.kind === "svg"; if (it.kind !== "svg") o.href = it.full || it.src;
    d.querySelector(".zl-count").textContent = n > 1 ? (i + 1) + " / " + n : "";
    d.querySelector(".zl-prev").hidden = d.querySelector(".zl-next").hidden = n <= 1;
    d.querySelector(".zl-prev").disabled = i <= 0; d.querySelector(".zl-next").disabled = i >= n - 1;
  }

  function open(t) {
    var it = itemOf(t);
    if (!it) return false;
    var d = build();
    Z.set = [it];
    if (it.a && it.a.matches("a[data-lightbox]")) {
      var host = it.a.closest(".p-car, .p-body, .f-card, .f-it, .rp-figs");
      if (host) {
        var list = Array.prototype.slice.call(host.querySelectorAll("a[data-lightbox]"));
        if (list.indexOf(it.a) >= 0) { Z.set = list.map(function (a) { return itemOf(a); }); Z.i = list.indexOf(it.a); }
      }
    }
    document.querySelectorAll("video").forEach(function (v) { if (!v.paused) v.pause(); });
    if (!d.open) d.showModal();
    document.documentElement.classList.add("zl-on");
    show(Z.set.length > 1 ? Z.i : 0);
    return true;
  }
  window.PlkZoom = { open: open, close: close, state: Z };
  // Esc closes only the lightbox, wherever focus is, before any popup/card dialog under it or LiveView's
  // phx-window-keydown sees the key (the next Esc reaches them). preventDefault stops the native cancel.
  window.addEventListener("keydown", function (e) {
    if (e.key !== "Escape" || !Z.d || !Z.d.open) return;
    e.preventDefault(); e.stopImmediatePropagation(); close();
  }, true);
  window.addEventListener("cancel", function (e) { if (Z.d && e.target === Z.d) { e.preventDefault(); close(); } }, true);

  window.addEventListener("click", function (e) {
    if (e.button || e.ctrlKey || e.metaKey || e.shiftKey || e.altKey) return;
    var t = e.target; if (!t || !t.closest || t.closest("#zlb")) return;
    if (!t.closest(".mmd-fig, a[data-lightbox], a.md-imgl, .timgs a")) return;
    if (t.closest(".mmd-fig") && t.closest("a[href]") && !t.closest("a[data-lightbox]")) return; // a link inside a diagram
    if (open(t)) { e.preventDefault(); e.stopPropagation(); }
  }, true);
})();
