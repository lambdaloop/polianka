// /table (TableLive): camera (pan, pinch, wheel, fly), drag of cards and notes (a note brings its cards),
// tap to open in place, strings from each note to its cards, zoom levels and the find box.
(function () {
  var Hooks = window.PoliankaHooks || (window.PoliankaHooks = {});
  var NS = "http://www.w3.org/2000/svg";
  var CAM_KEY = "plk.table.cam";

  Hooks.TableCam = {
    mounted: function () {
      var self = this, V = this.el, W = V.querySelector("#tbl-world"), SV = V.querySelector("#tbl-strings");
      var cam = { x: 0, y: 0, k: 1 }, z = 10, openEl = null, dirty = true, tAt = 0;
      this.cam = cam;

      var items = function () { return Array.prototype.slice.call(W.querySelectorAll(".tnote,.tcard")); };
      var cardsOf = function (note) { return Array.prototype.slice.call(W.querySelectorAll('.tcard[data-t="' + note.id + '"]')); };
      var pos = function (e) { return [parseFloat(e.style.left) || 0, parseFloat(e.style.top) || 0]; };
      var place = function (e, x, y) { e.style.left = x + "px"; e.style.top = y + "px"; };

      function apply() {
        W.style.transform = "translate(" + cam.x + "px," + cam.y + "px) scale(" + cam.k + ")";
        V.style.backgroundSize = "auto," + 15 * cam.k + "px 100%";
        V.style.backgroundPosition = "0 0," + cam.x + "px 0";
        V.classList.toggle("zfar", cam.k < 0.85);
        V.classList.toggle("znear", cam.k > 1.5);
        dirty = true;
        try { sessionStorage.setItem(CAM_KEY, JSON.stringify(cam)); } catch (_) {}
      }
      function anim(ms) { W.style.transition = "transform " + ms + "ms"; setTimeout(function () { W.style.transition = ""; }, ms + 20); }
      function bounds(list) {
        var a = 1e9, b = 1e9, c = -1e9, d = -1e9;
        list.forEach(function (e) { var p = pos(e); a = Math.min(a, p[0]); b = Math.min(b, p[1]); c = Math.max(c, p[0] + e.offsetWidth); d = Math.max(d, p[1] + e.offsetHeight); });
        return list.length ? [a - 20, b - 20, c + 20, d + 20] : [0, 0, 600, 400];
      }
      function fly(bx, ms) {
        var vw = V.clientWidth, top = 60, vh = V.clientHeight - top - 80;
        var k = Math.max(0.2, Math.min(vw / (bx[2] - bx[0]), vh / (bx[3] - bx[1]), 1.3));
        cam.k = k; cam.x = (vw - (bx[2] - bx[0]) * k) / 2 - bx[0] * k; cam.y = top + (vh - (bx[3] - bx[1]) * k) / 2 - bx[1] * k;
        if (ms) anim(ms);
        apply();
      }
      function zoomAt(cx, cy, f) {
        var k = Math.max(0.2, Math.min(2.5, cam.k * f)); f = k / cam.k;
        cam.x = cx - (cx - cam.x) * f; cam.y = cy - (cy - cam.y) * f; cam.k = k;
      }
      function group(key) {
        var e = document.getElementById(key);
        if (!e) return [];
        return e.classList.contains("tnote") ? [e].concat(cardsOf(e)) : [e];
      }
      this.fly = fly; this.bounds = bounds;

      // strings: one dotted path per card, from its note's centre with a little sag; redrawn when something moved
      function strings() {
        if (dirty) {
          dirty = false;
          var seen = {};
          W.querySelectorAll(".tcard").forEach(function (e) {
            var n = document.getElementById(e.dataset.t), p = SV.querySelector('path[data-c="' + e.id + '"]');
            if (!n) return;
            if (!p) { p = document.createElementNS(NS, "path"); p.setAttribute("data-c", e.id); SV.appendChild(p); }
            p.setAttribute("stroke", getComputedStyle(n).getPropertyValue("--c"));
            seen[e.id] = 1;
            var ax = n.offsetLeft + n.offsetWidth / 2, ay = n.offsetTop + n.offsetHeight / 2;
            var bx = e.offsetLeft + e.offsetWidth / 2, by = e.offsetTop + e.offsetHeight / 2;
            var d = Math.hypot(bx - ax, by - ay), mx = (ax + bx) / 2, my = (ay + by) / 2 + d * 0.18;
            p.setAttribute("d", "M" + ax + "," + ay + " Q" + mx + "," + my + " " + bx + "," + by);
            var gone = e.classList.contains("tgone");
            p.style.opacity = gone ? 0 : e.classList.contains("dim") ? 0.15 : 1;
            // a knot on the string for each approach change (up to the time slider's moment)
            var ks = (e.dataset.knots || "").split(",").filter(function (t) { return t !== "" && (!tAt || +t <= tAt); });
            SV.querySelectorAll('circle[data-k="' + e.id + '"]').forEach(function (c) { c.remove(); });
            if (gone) return;
            ks.forEach(function (_, i) {
              var t = 0.3 + 0.5 * (i + 1) / (ks.length + 1), u = 1 - t, c = document.createElementNS(NS, "circle");
              c.setAttribute("cx", u * u * ax + 2 * u * t * mx + t * t * bx);
              c.setAttribute("cy", u * u * ay + 2 * u * t * my + t * t * by);
              c.setAttribute("r", 7); c.setAttribute("fill", p.getAttribute("stroke")); c.setAttribute("data-k", e.id);
              SV.appendChild(c);
            });
          });
          SV.querySelectorAll("path").forEach(function (p) { if (!seen[p.getAttribute("data-c")]) p.remove(); });
          SV.querySelectorAll("circle").forEach(function (c) { if (!seen[c.getAttribute("data-k")]) c.remove(); });
        }
        self.raf = requestAnimationFrame(strings);
      }

      // keep an opened item on screen
      function onScreen(e) {
        var r = e.getBoundingClientRect(), vw = V.clientWidth, vh = V.clientHeight - 80, dx = 0, dy = 0;
        if (r.right > vw - 8) dx = vw - 8 - r.right;
        if (r.left + dx < 8) dx = 8 - r.left;
        if (r.bottom > vh) dy = vh - r.bottom;
        if (r.top + dy < 56) dy = 56 - r.top;
        if (dx || dy) { cam.x += dx; cam.y += dy; anim(300); apply(); }
      }
      function close() { if (openEl) { openEl.classList.remove("open"); openEl = null; dirty = true; } }
      function open(e) {
        if (openEl === e) return;
        close(); openEl = e; e.classList.add("open"); e.style.zIndex = z++;
        e.removeAttribute("data-new");
        dirty = true;
        // on a phone the opened note or card fills the width, elsewhere it is only kept on screen
        requestAnimationFrame(function () { if (V.clientWidth < 600) fly(bounds([e]), 300); else onScreen(e); });
      }
      this.open = open;

      // drag: a card alone, a note with its cards; a tap (no move) opens it
      function grab(ev, e) {
        if (ev.button > 0 || ev.target.closest("a,button,input,.trel i,.tall")) return;
        ev.stopPropagation();
        e.setPointerCapture(ev.pointerId);
        var g = group(e.id), sx = ev.clientX, sy = ev.clientY, p0 = g.map(pos), moved = false;
        g.forEach(function (x) { x.style.zIndex = z++; x.classList.add("lift"); });
        e.onpointermove = function (m) {
          var dx = (m.clientX - sx) / cam.k, dy = (m.clientY - sy) / cam.k;
          if (!moved && Math.hypot(dx, dy) * cam.k <= 4) return;
          moved = true;
          g.forEach(function (x, i) { place(x, p0[i][0] + dx, p0[i][1] + dy); });
          dirty = true;
        };
        e.onpointerup = e.onpointercancel = function () {
          e.onpointermove = e.onpointerup = e.onpointercancel = null;
          g.forEach(function (x) { x.classList.remove("lift"); });
          if (moved) {
            g.forEach(function (x) { var p = pos(x); x.dataset.x = p[0]; x.dataset.y = p[1]; });
            self.pushEvent("layout", { items: g.map(function (x) { var p = pos(x); return { id: x.id, x: Math.round(p[0]), y: Math.round(p[1]) }; }) });
          } else open(e);
        };
      }
      W.addEventListener("pointerdown", function (ev) {
        var e = ev.target.closest(".tnote,.tcard");
        if (e) grab(ev, e);
      });

      W.addEventListener("click", function (ev) {
        var f = ev.target.closest("[data-fly]"), s = ev.target.closest("[data-show]"), kn = ev.target.closest("circle[data-k]");
        if (kn) { ev.stopPropagation(); flyTo(kn.getAttribute("data-k"), true); }
        else if (f) { ev.stopPropagation(); flyTo(f.dataset.fly, true); }
        else if (s) { ev.stopPropagation(); close(); fly(bounds(group(s.dataset.show)), 500); }
      });
      function flyTo(key, openIt) {
        var g = group(key), e = document.getElementById(key);
        if (!e) return;
        close();
        fly(bounds(g), 500);
        if (openIt && e.classList.contains("tcard")) setTimeout(function () { open(e); }, 520);
      }

      // pan with one pointer on the wood, pinch with two, wheel zooms at the cursor
      var pts = new Map();
      V.addEventListener("pointerdown", function (e) {
        if (!e.target.closest(".tnote,.tcard")) close();
        if (e.target.closest(".tnote,.tcard,.tdock,.ttop,.tfind")) return;
        pts.set(e.pointerId, e);
      });
      V.addEventListener("pointermove", function (e) {
        if (!pts.has(e.pointerId)) return;
        var p = pts.get(e.pointerId);
        if (pts.size === 1) { cam.x += e.clientX - p.clientX; cam.y += e.clientY - p.clientY; }
        else {
          var o = null; pts.forEach(function (v, k) { if (k !== e.pointerId) o = v; });
          var d0 = Math.hypot(p.clientX - o.clientX, p.clientY - o.clientY), d1 = Math.hypot(e.clientX - o.clientX, e.clientY - o.clientY);
          if (d0 > 0) zoomAt((e.clientX + o.clientX) / 2, (e.clientY + o.clientY) / 2, d1 / d0);
        }
        pts.set(e.pointerId, e);
        apply();
      });
      ["pointerup", "pointercancel", "pointerleave"].forEach(function (n) { V.addEventListener(n, function (e) { pts.delete(e.pointerId); }); });
      V.addEventListener("wheel", function (e) {
        if (e.target.closest(".tdock")) return;
        e.preventDefault();
        zoomAt(e.clientX, e.clientY, Math.exp(-e.deltaY / 400));
        apply();
      }, { passive: false });

      // dock and find
      var FB = V.querySelector("#tbl-find"), FQ = V.querySelector("#tbl-fq"), FN = V.querySelector("#tbl-fn");
      function findq(q) {
        q = q.trim().toLowerCase();
        var hits = [], tm = {};
        W.querySelectorAll(".tnote").forEach(function (n) { tm[n.id] = !!q && n.dataset.q.indexOf(q) >= 0; });
        var any = {};
        W.querySelectorAll(".tcard").forEach(function (c) {
          var h = !q || tm[c.dataset.t] || c.dataset.q.indexOf(q) >= 0;
          c.classList.toggle("dim", !h); c.classList.toggle("hit", !!q && h);
          if (q && h) { hits.push(c); any[c.dataset.t] = 1; }
        });
        W.querySelectorAll(".tnote").forEach(function (n) {
          n.classList.toggle("dim", !!q && !any[n.id] && !tm[n.id]);
          if (tm[n.id] && hits.indexOf(n) < 0) hits.push(n);
        });
        FN.textContent = q ? hits.length : "";
        dirty = true;
        return hits;
      }
      function clearFind() { if (!FB.classList.contains("on")) return; FB.classList.remove("on"); FQ.value = ""; findq(""); FQ.blur(); }
      FQ.addEventListener("input", function () { findq(FQ.value); });
      FQ.addEventListener("keydown", function (e) {
        if (e.key === "Enter") { var h = findq(FQ.value); if (h.length) fly(bounds(h), 500); }
        if (e.key === "Escape") clearFind();
      });
      this.onKey = function (e) { if (e.key === "Escape") { clearFind(); close(); } };
      document.addEventListener("keydown", this.onKey);
      this.onDown = function (e) { if (FB.classList.contains("on") && !FB.contains(e.target) && !e.target.closest('[data-act="find"]')) clearFind(); };
      document.addEventListener("pointerdown", this.onDown, true);

      V.querySelector("#tbl-dock").addEventListener("click", function (e) {
        var b = e.target.closest("[data-act]"), f = e.target.closest("[data-fly]");
        if (f) return flyTo(f.dataset.fly, false);
        if (!b) return;
        var a = b.dataset.act, cx = V.clientWidth / 2, cy = V.clientHeight / 2;
        if (a === "in") { zoomAt(cx, cy, 1.3); anim(200); apply(); }
        if (a === "out") { zoomAt(cx, cy, 1 / 1.3); anim(200); apply(); }
        if (a === "fit") fly(bounds(items()), 500);
        if (a === "time") { if (!TB.classList.toggle("on")) at(0); }
        if (a === "find") { if (FB.classList.toggle("on")) FQ.focus(); else { FQ.value = ""; findq(""); } }
      });

      // time slider: the last 7 days in hours; cards started later and later knots are hidden, ▶ plays to now
      var TB = V.querySelector("#tbl-time"), TR = V.querySelector("#tbl-tr"), TN = V.querySelector("#tbl-tn"), TP = V.querySelector("#tbl-play");
      function at(h) {
        h = Math.round(h); TR.value = h;
        tAt = h < 0 ? Date.now() + h * 3600e3 : 0;
        TN.textContent = h === 0 ? "now" : -h < 48 ? -h + " h ago" : Math.round(-h / 24) + " days ago";
        W.querySelectorAll(".tcard").forEach(function (c) { var b = +c.dataset.born; c.classList.toggle("tgone", !!tAt && b > tAt); });
        dirty = true;
      }
      TR.addEventListener("input", function () { stop(); at(+TR.value); });
      function stop() { if (self.play) { clearInterval(self.play); self.play = null; TP.textContent = "▶"; } }
      TP.addEventListener("click", function () {
        if (self.play) return stop();
        var h = +TR.value >= 0 ? -168 : +TR.value;
        TP.textContent = "❚❚"; at(h);
        self.play = setInterval(function () { h += 2; at(Math.min(h, 0)); if (h >= 0) stop(); }, 60);
      });

      // a move from another device (or a new default place) arrives as data-x/data-y
      this.mo = new MutationObserver(function (ms) {
        ms.forEach(function (m) {
          var e = m.target;
          if (m.type === "attributes" && !e.classList.contains("lift")) place(e, e.dataset.x, e.dataset.y);
        });
        dirty = true;
      });
      this.mo.observe(W, { subtree: true, childList: true, attributes: true, attributeFilter: ["data-x", "data-y"] });

      var saved = null;
      try { saved = JSON.parse(sessionStorage.getItem(CAM_KEY) || "null"); } catch (_) {}
      if (saved && isFinite(saved.k) && isFinite(saved.x) && isFinite(saved.y)) { cam.x = saved.x; cam.y = saved.y; cam.k = saved.k; apply(); }
      else {
        // a phone starts on the first topic and its sessions, a wide screen on the whole table
        var first = W.querySelector(".tnote");
        fly(bounds(V.clientWidth < 600 && first ? group(first.id) : items()), 0);
      }
      V.classList.add("ready");
      this.raf = requestAnimationFrame(strings);
    },
    destroyed: function () {
      cancelAnimationFrame(this.raf);
      if (this.play) clearInterval(this.play);
      if (this.mo) this.mo.disconnect();
      document.removeEventListener("keydown", this.onKey);
      document.removeEventListener("pointerdown", this.onDown, true);
    }
  };
})();
