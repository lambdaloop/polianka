// Activity page: the Paths chart (one day at a time) and the Rhythm notes, drawn from the visit record in the
// `data-payload` of #attn-activity: {v: [[start_unix, seconds, session_index]], s: [[topic, name, is_manager]], now}.
// Everything is in the browser's own time zone. No animation, no sideways scroll: the chart is an SVG sized to the
// container. Port of the activity2 demo without sitting bands, jump lines, typing marks or manager colours.
(function () {
  "use strict";
  var TCOL = ["#7db8ff", "#ff9d86", "#8fe0b0", "#f3c969", "#c9a2ff", "#ff9ecb", "#7fdcdc", "#c8d37a", "#f0a070", "#a8b4ff"];
  // the same hues, dark enough to read on the light theme's white chart
  var TCOL_L = ["#1f6fd1", "#c8462c", "#1f8a52", "#9a6b00", "#7a45d6", "#c2307e", "#13827f", "#6b7a12", "#b85a1c", "#4656d6"];
  var MON = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
  var DOW = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
  var RHYTHM_DAYS = 60, HEAT_DAYS = 21;

  var p2 = function (n) { return (n < 10 ? "0" : "") + n; };
  var esc = function (s) { return String(s == null ? "" : s).replace(/[&<>"]/g, function (c) { return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]; }); };
  var dkey = function (t) { var d = new Date(t * 1000); return d.getFullYear() + "-" + p2(d.getMonth() + 1) + "-" + p2(d.getDate()); };
  var hm = function (t) { var d = new Date(t * 1000); return p2(d.getHours()) + ":" + p2(d.getMinutes()); };
  var midnight = function (key) { var a = key.split("-"); return new Date(+a[0], +a[1] - 1, +a[2]).getTime() / 1000; };
  var addDays = function (key, n) { var a = key.split("-"); return dkey(new Date(+a[0], +a[1] - 1, +a[2] + n).getTime() / 1000); };
  var dname = function (key) { var a = key.split("-"), d = new Date(+a[0], +a[1] - 1, +a[2]); return DOW[d.getDay()] + ", " + MON[d.getMonth()] + " " + d.getDate(); };
  var fd = function (s) { return s < 60 ? Math.round(s) + " s" : s < 3600 ? Math.round(s / 60) + " min" : (s / 3600).toFixed(1) + " h"; };

  function init(el) {
    if (el.dataset.ready) return;
    var A;
    try { A = JSON.parse(el.dataset.payload || "{}"); } catch (e) { return; }
    el.dataset.ready = "1";
    A.v = A.v || []; A.s = A.s || [];
    var now = A.now || Math.floor(Date.now() / 1000);
    var topics = {}, tlist = [];
    A.s.forEach(function (x) { if (!(x[0] in topics)) { topics[x[0]] = 0; tlist.push(x[0]); } });
    tlist.sort();
    tlist.forEach(function (t, i) { topics[t] = i; });
    var tcol = function (t) { return (document.documentElement.dataset.theme === "light" ? TCOL_L : TCOL)[topics[t] % TCOL.length]; };
    var byDay = {};
    A.v.forEach(function (v) { (byDay[dkey(v[0])] = byDay[dkey(v[0])] || []).push(v); });
    var today = dkey(now);
    var st = { day: today, zoom: null };
    if (!byDay[today] && A.v.length) st.day = dkey(A.v[A.v.length - 1][0]);
    st.off = Math.max(0, Math.floor(Math.round((midnight(today) - midnight(st.day)) / 86400) / 7));

    el.innerHTML = '<div id="at-top"></div><div id="at-chart"></div><div id="at-rhythm"></div>';
    var tip = document.getElementById("at-tip");
    if (!tip) { tip = document.createElement("div"); tip.id = "at-tip"; document.body.appendChild(tip); }
    var showTip = function (t, x, y) {
      if (!t) { tip.style.display = "none"; return; }
      tip.textContent = t; tip.style.display = "block";
      tip.style.left = Math.max(4, Math.min(x + 12, window.innerWidth - tip.offsetWidth - 4)) + "px";
      tip.style.top = Math.max(4, y - 30) + "px";
    };

    function pills() {
      var end = addDays(today, -7 * (st.off || 0)), h = "";
      h += '<button type="button" class="at-chip" data-off="' + ((st.off || 0) + 1) + '">‹ earlier</button>';
      for (var i = 6; i >= 0; i--) {
        var k = addDays(end, -i), d = new Date(midnight(k) * 1000);
        h += '<button type="button" class="at-chip' + (k === st.day ? " on" : "") + (byDay[k] ? "" : " dim") + '" data-day="' + k + '">' +
          DOW[d.getDay()] + " " + d.getDate() + "</button>";
      }
      if ((st.off || 0) > 0) h += '<button type="button" class="at-chip" data-off="' + ((st.off || 0) - 1) + '">later ›</button>';
      h += '<input type="date" id="at-date" value="' + st.day + '" max="' + today + '" aria-label="Pick a day">';
      document.getElementById("at-top").innerHTML = '<div class="at-days">' + h + "</div>";
    }

    function drawChart() {
      var box = document.getElementById("at-chart");
      var vs = byDay[st.day] || [];
      if (!vs.length) { box.innerHTML = '<p class="at-none">Nothing recorded for ' + esc(dname(st.day)) + ".</p>"; return; }
      var W = Math.max(280, box.clientWidth || 600), L = W < 700 ? 92 : 150, R = 18, TOP = 96, LH = 72, PW = W - L - R;
      var per = {};
      vs.forEach(function (v) { var t = A.s[v[2]][0]; var o = per[t] = per[t] || { t: t, sec: 0, vs: [] }; o.sec += v[1]; o.vs.push(v); });
      var rows = Object.keys(per).map(function (k) { return per[k]; }).sort(function (a, b) { return b.sec - a.sec; });
      var H = TOP + rows.length * LH + 40, total = 0;
      vs.forEach(function (v) { total += v[1]; });
      var firstT = vs[0][0], lastEnd = Math.max.apply(null, vs.map(function (v) { return v[0] + v[1]; }));
      var D0 = Math.floor((firstT - 600) / 3600) * 3600, D1 = Math.ceil((lastEnd + 600) / 3600) * 3600;
      if (st.day === today) D1 = Math.min(D1, now);
      var t0 = st.zoom ? st.zoom[0] : D0, t1 = st.zoom ? st.zoom[1] : D1, pps = PW / (t1 - t0);
      var X = function (t) { return L + (t - t0) * pps; };
      var s = '<svg viewBox="0 0 ' + W + " " + H + '" width="' + W + '" height="' + H + '" role="img" aria-label="Paths on ' + esc(dname(st.day)) + '">';
      s += '<defs><linearGradient id="at-bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#2d1420" class="b0"/><stop offset="1" stop-color="#1d0e15" class="b1"/></linearGradient>' +
        '<clipPath id="at-clip"><rect x="' + L + '" y="' + TOP + '" width="' + PW + '" height="' + (H - TOP) + '"/></clipPath></defs>';
      s += '<rect width="' + W + '" height="' + H + '" rx="18" fill="url(#at-bg)"/>';
      s += '<text class="pt" x="18" y="34">' + esc(dname(st.day)) + "</text>";
      var stat = fd(total) + " · " + vs.length + (vs.length === 1 ? " visit" : " visits");
      s += W < 700 ? '<text class="ps" x="18" y="52">' + stat + "</text>" : '<text class="ps" x="' + (W - 18) + '" y="34" text-anchor="end">' + stat + "</text>";
      s += windows(W, L, PW, vs);
      var span = t1 - t0, step = 14400, steps = [300, 600, 900, 1800, 3600, 7200, 14400];
      for (var q = 0; q < steps.length; q++) if (span / steps[q] <= PW / 70) { step = steps[q]; break; }
      for (var tt = Math.ceil(t0 / step) * step; tt <= t1; tt += step)
        s += '<text class="px" x="' + X(tt) + '" y="' + (H - 14) + '" text-anchor="middle">' + hm(tt) + "</text>";
      rows.forEach(function (r, i) { s += row(r, i, TOP + i * LH, L, X, pps, W); });
      box.innerHTML = s + "</svg>" + '<p class="at-hint">Tap a window above the chart to zoom in, tap it again for the whole day. Tap or hover a bar for its session.</p>';
    }

    function row(r, i, yy, L, X, pps, W) {
      var c = tcol(r.t), s = "";
      if (i > 0) s += '<line x1="12" x2="' + (W - 12) + '" y1="' + (yy - 2) + '" y2="' + (yy - 2) + '" class="rl" stroke="#fff" stroke-opacity=".07"/>';
      s += '<text class="pl" x="' + (L - 14) + '" y="' + (yy + 34) + '" text-anchor="end" fill="' + c + '">' + esc(clip(r.t, Math.floor((L - 18) / 8.4))) + "</text>";
      s += '<text class="pa" x="' + (L - 14) + '" y="' + (yy + 50) + '" text-anchor="end">' + fd(r.sec) + "</text>";
      s += '<g clip-path="url(#at-clip)">';
      r.vs.forEach(function (v) {
        var w = Math.max(v[1] * pps, 1.5), x = X(v[0]), nm = A.s[v[2]][1];
        var o = v[1] < 25 ? 0.4 : v[1] < 60 ? 0.7 : 1;
        s += '<rect x="' + x.toFixed(1) + '" y="' + (yy + 26) + '" width="' + w.toFixed(1) + '" height="16" rx="' + Math.min(4, w / 2).toFixed(1) +
          '" fill="' + c + '" opacity="' + o + '" data-tip="' + esc(hm(v[0]) + " " + nm + " · " + fd(v[1])) + '"/>';
        var n = Math.floor(w / 6.4);
        if (n >= 4) s += '<text class="pn" x="' + (x + 4).toFixed(1) + '" y="' + (yy + 38) + '">' + esc(clip(nm, n)) + "</text>";
      });
      return s + "</g>";
    }

    function clip(t, n) { return t.length > n ? t.slice(0, Math.max(1, n - 1)) + "…" : t; }

    function windows(W, L, PW, vs) {
      var m = midnight(st.day), s = "", bw = (W - 36) / 8;
      for (var k = 0; k < 8; k++) {
        var q = m + k * 10800;
        if (q >= now) continue;
        var has = vs.some(function (v) { return v[0] < q + 10800 && v[0] + v[1] > q; });
        var on = st.zoom && st.zoom[0] === q, x = 18 + k * bw;
        s += '<g class="wb' + (on ? " on" : "") + (has ? "" : " off") + '"' + (has ? ' data-b="' + q + "," + (q + 10800) + '"' : "") + ">" +
          '<rect x="' + x.toFixed(1) + '" y="52" width="' + bw.toFixed(1) + '" height="30" fill="transparent"/>' +
          '<rect class="wr" x="' + (x + 2).toFixed(1) + '" y="60" width="' + (bw - 4).toFixed(1) + '" height="5" rx="2.5"/>';
        if (bw > 44) s += '<text class="wl" x="' + (x + bw / 2).toFixed(1) + '" y="79">' + p2(k * 3) + "–" + p2(k * 3 + 3) + "</text>";
        s += "</g>";
      }
      return s;
    }

    function rhythm() {
      var box = document.getElementById("at-rhythm"), cut = now - RHYTHM_DAYS * 86400;
      var vs = A.v.filter(function (v) { return v[0] >= cut; });
      if (!vs.length) { box.innerHTML = ""; return; }
      var days = {}, total = 0, short = 0, long = 0, sess = {}, pairs = {}, jumps = 0, same = 0;
      vs.forEach(function (v, i) {
        days[dkey(v[0])] = 1; total += v[1];
        if (v[1] < 25) short++; if (v[1] > 300) long++;
        var o = sess[v[2]] = sess[v[2]] || { sec: 0, d: {} };
        o.sec += v[1]; o.d[dkey(v[0])] = 1;
        var p = vs[i - 1];
        if (p && p[2] !== v[2] && v[0] - (p[0] + p[1]) <= 1200) {
          jumps++;
          if (A.s[p[2]][0] === A.s[v[2]][0]) same++;
          var k = Math.min(p[2], v[2]) + "|" + Math.max(p[2], v[2]); pairs[k] = (pairs[k] || 0) + 1;
        }
      });
      var nd = Object.keys(days).length, ns = Object.keys(sess).length;
      var back = Object.keys(sess).filter(function (k) { return Object.keys(sess[k].d).length > 1; }).length;
      var pc = function (n, d) { return d ? Math.round(100 * n / d) : 0; };
      var lead = topicLine(vs) + "<p>You made " + vs.length + " visits over " + nd + (nd === 1 ? " day" : " days") + ", " + fd(total) + " in front of the hub in all.</p>" +
        "<p>" + pc(short, vs.length) + "% of visits were under 25 seconds. About " + pc(long, vs.length) + "% lasted over five minutes.</p>" +
        (jumps ? "<p>" + pc(same, jumps) + "% of jumps stayed inside one topic.</p>" : "") +
        "<p>You opened " + ns + (ns === 1 ? " session" : " sessions") + " and came back to " + back + " of them on a second day.</p>";
      var h = '<h2 class="at-h">Rhythm</h2><div class="at-card">' + lead + "</div>" + heat(vs, days);
      h += '<div class="at-two"><div class="at-card"><h3>Pairs you go back and forth between</h3>' + pairBars(pairs) + "</div>" +
        '<div class="at-card"><h3>Where the time went</h3>' + timeBars(sess) + "</div></div>";
      box.innerHTML = h;
    }

    // "Most of the time went to A (3.2 h), then B (40 min) and C (9 min)." from the time per topic
    function topicLine(vs) {
      var per = {};
      vs.forEach(function (v) { var t = A.s[v[2]][0]; per[t] = (per[t] || 0) + v[1]; });
      var items = Object.keys(per).map(function (t) { return [t, per[t]]; }).sort(function (a, b) { return b[1] - a[1]; }).slice(0, 3);
      if (!items.length) return "";
      var f = function (it) { return "<b>" + esc(it[0]) + "</b> (" + fd(it[1]) + ")"; };
      var s = "Most of the time went to " + f(items[0]);
      if (items[1]) s += ", then " + f(items[1]) + (items[2] ? " and " + f(items[2]) : "");
      return "<p>" + s + ".</p>";
    }

    function bars(items, unit) {
      var mx = items.length ? items[0][1] : 1;
      return items.map(function (it) {
        return '<div class="at-bar"><span title="' + esc(it[0]) + '">' + esc(it[0]) + '</span><span><u style="width:' + Math.max(2, Math.round(100 * it[1] / mx)) + '%"></u></span><span class="mut">' + unit(it[1]) + "</span></div>";
      }).join("");
    }
    function pairBars(pairs) {
      var items = Object.keys(pairs).map(function (k) { var a = k.split("|"); return [A.s[+a[0]][1] + " ⇄ " + A.s[+a[1]][1], pairs[k]]; })
        .sort(function (a, b) { return b[1] - a[1]; }).slice(0, 8);
      return items.length ? bars(items, function (n) { return n + (n === 1 ? " jump" : " jumps"); }) : '<p class="mut">No back-and-forth yet.</p>';
    }
    function timeBars(sess) {
      var items = Object.keys(sess).map(function (k) { return [A.s[+k][1], sess[k].sec]; }).sort(function (a, b) { return b[1] - a[1]; }).slice(0, 8);
      return bars(items, fd);
    }

    function heat(vs, days) {
      var keys = Object.keys(days).sort().reverse().slice(0, HEAT_DAYS), grid = {};
      vs.forEach(function (v) {
        var t = v[0], end = v[0] + v[1];
        while (t < end) {
          var d = new Date(t * 1000), k = dkey(t), hr = d.getHours();
          var nextH = new Date(d.getFullYear(), d.getMonth(), d.getDate(), hr + 1).getTime() / 1000;
          var part = Math.min(end, nextH) - t;
          (grid[k] = grid[k] || {})[hr] = ((grid[k] || {})[hr] || 0) + part; t = Math.min(end, nextH);
        }
      });
      var h = '<div class="at-card"><h3>When you are here</h3><div class="at-hm"><span></span>';
      for (var i = 0; i < 24; i += 3) h += '<span class="hh">' + p2(i) + "</span>";
      keys.forEach(function (k) {
        h += "<span>" + esc(dname(k).replace(/^(\w+), /, "$1 ")) + "</span>";
        for (var x = 0; x < 24; x++) {
          var sec = (grid[k] || {})[x] || 0;
          h += sec > 0 ? '<i style="background:#4a7fc8;opacity:' + Math.min(1, 0.2 + sec / 2400).toFixed(2) + '" data-tip="' + esc(dname(k) + " " + p2(x) + ":00 · " + fd(sec)) + '"></i>' : "<i></i>";
        }
      });
      return h + "</div></div>";
    }

    function render() { pills(); drawChart(); }
    render(); rhythm();

    el.addEventListener("click", function (e) {
      var t = e.target, c = t.closest && t.closest("[data-off],[data-day],[data-b]");
      if (c) {
        if (c.dataset.off != null) { st.off = +c.dataset.off; render(); return; }
        if (c.dataset.day) { st.day = c.dataset.day; st.zoom = null; render(); return; }
        if (c.dataset.b) {
          var b = c.dataset.b.split(",").map(Number);
          st.zoom = st.zoom && st.zoom[0] === b[0] ? null : b; drawChart(); return;
        }
      }
      var tp = t.closest && t.closest("[data-tip]");
      showTip(tp ? tp.getAttribute("data-tip") : "", e.clientX, e.clientY);
    });
    el.addEventListener("mousemove", function (e) {
      var tp = e.target.closest && e.target.closest("[data-tip]");
      showTip(tp ? tp.getAttribute("data-tip") : "", e.clientX, e.clientY);
    });
    el.addEventListener("mouseleave", function () { showTip(""); });
    el.addEventListener("change", function (e) {
      if (e.target.id !== "at-date" || !e.target.value) return;
      st.day = e.target.value; st.zoom = null;
      st.off = Math.max(0, Math.floor(Math.round((midnight(today) - midnight(st.day)) / 86400) / 7));
      render();
    });
    var rt;
    window.addEventListener("resize", function () { clearTimeout(rt); rt = setTimeout(function () { if (document.body.contains(el)) drawChart(); }, 120); });
  }

  function scan() { var el = document.getElementById("attn-activity"); if (el) init(el); }
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", scan); else scan();
  new MutationObserver(scan).observe(document.documentElement, { childList: true, subtree: true });
})();
