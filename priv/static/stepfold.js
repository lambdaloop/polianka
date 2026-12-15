(function () {
  // Step folds (spec 2.2): tool calls, thinking and notices between two messages fold into one line
  // "▸ 12 steps · 9 tool calls · thinking · 1 notice · 1 failed"; a click opens the rows. The run at
  // the end of the transcript (the live turn) stays open until a message follows it.
  var sfOpen = {};
  function sfKind(n) {
    if (n.nodeType !== 1 || n.classList.contains("sf-line") || n.classList.contains("day")) return "line";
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
      r.nodes.concat(r.skip).forEach(function (n) { n.classList.toggle("sf-hide", !open); n.classList.toggle("sf-open", open); });
    });
    // lines whose run is gone, and rows no longer in a folded run
    Array.prototype.forEach.call(el.querySelectorAll(":scope>.sf-line"), function (l) { if (!keep[l.id]) l.remove(); });
    if (cur) cur.nodes.concat(cur.skip).forEach(function (n) { n.classList.remove("sf-hide", "sf-open"); });
    kids.forEach(function (n) { if (n.classList && n.classList.contains("sf-hide") && sfKind(n) === null) n.classList.remove("sf-hide", "sf-open"); });
    dayMarks(el);
  }
  // Day labels: a hairline "Today · Tue 15 Dec" before the first shown row of each local day, and the
  // last day again as a caption under the chat (#endday-<nid>). A folded run counts from its step line.
  function dayKey(d) { return d.getFullYear() + "-" + (d.getMonth() + 1) + "-" + d.getDate(); }
  function dayHtml(d) {
    var now = new Date(), y = new Date(now); y.setDate(now.getDate() - 1);
    var full = d.toLocaleDateString(undefined, { weekday: "short" }) + " " + d.getDate() + " " +
      d.toLocaleDateString(undefined, { month: "short" }) + (d.getFullYear() !== now.getFullYear() ? " " + d.getFullYear() : "");
    var k = dayKey(d), b = k === dayKey(now) ? "Today" : k === dayKey(y) ? "Yesterday" : null;
    return b ? "<span><b>" + b + "</b> · " + full + "</span>" : "<span>" + full + "</span>";
  }
  function rowTime(n) {
    if (n.classList.contains("sf-line")) { var h = document.getElementById(n.dataset.run); n = h || n; }
    var ts = n.dataset && n.dataset.ts, d = ts && new Date(ts);
    return d && !isNaN(d) ? d : null;
  }
  function dayMarks(el) {
    var last = null, keep = {}, lastHtml = null, today = dayKey(new Date());
    Array.prototype.slice.call(el.children).forEach(function (n) {
      if (n.nodeType !== 1 || n.classList.contains("day") || n.hidden || n.classList.contains("sf-hide")) return;
      var d = rowTime(n);
      if (!d) return;
      var k = dayKey(d);
      if (k === last) return;
      last = k;
      // today needs no date: only earlier days get a label (and the closing caption)
      if (k === today) { lastHtml = ""; return; }
      var id = "day-" + el.id + "-" + k, m = document.getElementById(id);
      if (!m) { m = document.createElement("div"); m.id = id; m.className = "entry day"; m.setAttribute("role", "separator"); }
      var html = dayHtml(d);
      if (m.innerHTML !== html) m.innerHTML = html;
      if (n.previousElementSibling !== m) el.insertBefore(m, n);
      keep[id] = 1; lastHtml = html;
    });
    Array.prototype.forEach.call(el.querySelectorAll(":scope>.entry.day"), function (m) { if (!keep[m.id]) m.remove(); });
    var end = document.getElementById("endday-" + (el.id || "").replace(/^transcript-/, ""));
    if (end && lastHtml !== null && end.innerHTML !== lastHtml) end.innerHTML = lastHtml;
  }
  window.plkStepFold = stepFold;
  window.plkSfOpen = sfOpen;
  // The dead-rendered transcript is folded and scrolled to the newest entry before first paint, so the
  // LiveView join (which re-folds in its hook) changes nothing visible.
  function scroller(el) {
    for (var n = el.parentElement; n && n !== document.body; n = n.parentElement) {
      var o = getComputedStyle(n).overflowY;
      if ((o === "auto" || o === "scroll") && n.scrollHeight > n.clientHeight + 1) return n;
    }
    return document.scrollingElement || document.documentElement;
  }
  var t = document.querySelector('[phx-hook="TxStick"]');
  if (t) { stepFold(t); var s = scroller(t); s.scrollTop = s.scrollHeight; }
})();
