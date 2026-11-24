// Show every timestamp in the browser's local time. The server renders UTC (<time datetime="ISO">HH:MM</time>,
// "2026-11-24 01:48Z" in text, ISO strings in titles); this rewrites them in place and again after every
// LiveView patch (MutationObserver). Relative times ("3 min ago") stay as they are and get a local title.
(function () {
  var p2 = function (n) { return (n < 10 ? "0" : "") + n; };
  var MON = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
  var hm = function (d) { return p2(d.getHours()) + ":" + p2(d.getMinutes()); };
  var ymd = function (d) { return d.getFullYear() + "-" + p2(d.getMonth() + 1) + "-" + p2(d.getDate()); };
  var full = function (d) { return ymd(d) + " " + hm(d); };
  function parse(s) {
    if (!s) return null;
    s = String(s).trim();
    if (/^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}/.test(s)) {
      s = s.replace(" ", "T");
      if (!/(Z|[+-]\d{2}:?\d{2})$/.test(s)) s += "Z";
    }
    var d = new Date(s);
    return isNaN(d) ? null : d;
  }
  var SKIP = { SCRIPT: 1, STYLE: 1, TEXTAREA: 1, INPUT: 1, CODE: 1, PRE: 1, TIME: 1 };
  var RE_ISO = /\b(\d{4}-\d{2}-\d{2})[ T](\d{2}:\d{2})(?::\d{2}(?:\.\d+)?)?Z\b/g;
  var RE_HM = /(^|[^\d:])(\d{2}):(\d{2})Z\b/g;
  function fixText(s) {
    if (s.indexOf("Z") < 0) return s;
    var out = s.replace(RE_ISO, function (m, dpart, t) { var d = parse(dpart + "T" + t + "Z"); return d ? full(d) : m; });
    out = out.replace(RE_HM, function (m, pre, h, mi) {
      var d = new Date(); d.setUTCHours(+h, +mi, 0, 0); return pre + hm(d);
    });
    return out;
  }
  function fixTime(el) {
    var d = parse(el.getAttribute("datetime"));
    if (!d) return;
    var key = el.getAttribute("datetime") + "|" + el.textContent;
    if (el.__lt === key) return;
    var t = el.textContent, n;
    if (/\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}(:\d{2})?Z?/.test(t)) n = t.replace(/\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}(:\d{2})?Z?/, full(d));
    else if (/\b[A-Z][a-z]{2} \d{1,2} \d{2}:\d{2}\b/.test(t)) n = t.replace(/\b[A-Z][a-z]{2} \d{1,2} \d{2}:\d{2}\b/, MON[d.getMonth()] + " " + d.getDate() + " " + hm(d));
    else if (/\b\d{1,2}:\d{2}Z?\b/.test(t)) n = t.replace(/\b\d{1,2}:\d{2}Z?\b/, hm(d));
    else n = t;
    if (n !== t) el.textContent = n;
    el.title = full(d);
    el.__lt = el.getAttribute("datetime") + "|" + el.textContent;
  }
  function walk(root) {
    if (!root) return;
    if (root.nodeType === 3) { if (!root.parentNode || !SKIP[root.parentNode.nodeName]) { var v = fixText(root.nodeValue); if (v !== root.nodeValue) root.nodeValue = v; } var tp = root.parentNode && root.parentNode.closest && root.parentNode.closest("time[datetime]"); if (tp) fixTime(tp); return; }
    if (root.nodeType !== 1) return;
    if (root.matches && root.matches("time[datetime]")) fixTime(root);
    if (root.title && root.title.indexOf("Z") >= 0) { var tt = fixText(root.title); if (tt !== root.title) root.title = tt; }
    root.querySelectorAll("time[datetime]").forEach(fixTime);
    root.querySelectorAll("[title*='Z']").forEach(function (e) { var x = fixText(e.title); if (x !== e.title) e.title = x; });
    var w = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, {
      acceptNode: function (n) {
        for (var p = n.parentNode; p && p !== root.parentNode; p = p.parentNode) if (SKIP[p.nodeName] || (p.isContentEditable)) return NodeFilter.FILTER_REJECT;
        return n.nodeValue.indexOf("Z") >= 0 ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_SKIP;
      }
    });
    var list = [], c;
    while ((c = w.nextNode())) list.push(c);
    list.forEach(function (n) { var v = fixText(n.nodeValue); if (v !== n.nodeValue) n.nodeValue = v; });
  }
  window.plkLocalTime = { walk: walk, fixText: fixText };
  function start() {
    walk(document.body);
    new MutationObserver(function (ms) {
      ms.forEach(function (m) {
        if (m.type === "characterData") walk(m.target);
        else if (m.type === "attributes") walk(m.target);
        else m.addedNodes.forEach(walk);
      });
    }).observe(document.body, { childList: true, subtree: true, characterData: true, attributes: true, attributeFilter: ["datetime", "title"] });
  }
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", start); else start();
})();
