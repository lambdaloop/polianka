// Model picker: type to filter (ModelPicker.mp_list/1). The server renders every row once per list; this hook
// filters them (fuzzy: each word in order inside a row's data-q), ranks matches inside their group, moves a
// highlight with the arrow keys, picks with Enter or a tap, and keeps the last picks in a Recent group. The pick
// goes into the hidden `model` field (an input event tells the server), so Apply posts it as before.
(function () {
  var Hooks = window.PoliankaHooks || (window.PoliankaHooks = {});
  var KEY = "plk.models.recent";

  function recent() { try { return JSON.parse(localStorage.getItem(KEY) || "[]").filter(function (r) { return typeof r === "string"; }); } catch (e) { return []; } }
  function remember(ref) {
    if (!ref) return;
    var l = recent().filter(function (r) { return r !== ref; });
    l.unshift(ref);
    try { localStorage.setItem(KEY, JSON.stringify(l.slice(0, 5))); } catch (e) {}
  }

  // 0 = no match; higher is better: a whole-word start beats a substring beats a scattered subsequence
  function score(q, words) {
    var total = 0;
    for (var i = 0; i < words.length; i++) {
      var w = words[i], at = q.indexOf(w);
      if (at === 0 || (at > 0 && /[\s\/:\-_.]/.test(q[at - 1]))) { total += 30; continue; }
      if (at > 0) { total += 20; continue; }
      var j = 0, gaps = 0;
      for (var k = 0; k < q.length && j < w.length; k++) { if (q[k] === w[j]) j++; else if (j > 0) gaps++; }
      if (j < w.length) return 0;
      total += Math.max(1, 10 - gaps);
    }
    return total;
  }

  var SHAPE = /^[a-z0-9][\w.\-]*\/[\w.:\-\/]+$/i;

  Hooks.ModelFilter = {
    mounted: function () {
      var self = this, el = this.el;
      this.hi = null;
      this.box = function () { return el.querySelector(".mp-search"); };
      this.list = function () { return el.querySelector(".mp-list"); };
      this.field = function () { return el.querySelector("input[data-mp-model]"); };

      el.addEventListener("input", function (e) { if (e.target.classList.contains("mp-search")) self.filter(); });
      el.addEventListener("keydown", function (e) { if (e.target.classList.contains("mp-search")) self.key(e); });
      el.addEventListener("click", function (e) {
        var row = e.target.closest(".mp-opt");
        if (row && el.contains(row)) { e.preventDefault(); self.pick(row); }
      });
      // Apply (inside this picker's .mp, or the composer's) remembers the pick for the Recent group
      this.mp = el.closest(".mp") || el.parentNode;
      this.onApply = function (e) { if (e.target.closest("button[type=submit]")) remember(self.field().value); };
      this.mp.addEventListener("click", this.onApply, true);
      this.details = el.closest("details");
      this.onToggle = function () {
        if (!self.details.open) return;
        var b = self.box();
        if (b) setTimeout(function () { b.focus({ preventScroll: true }); }, 0);
        var on = self.list() && self.list().querySelector(".mp-grp[data-g=p] .mp-opt.on");
        if (on && !(b && b.value)) on.scrollIntoView({ block: "center" });
      };
      if (this.details) this.details.addEventListener("toggle", this.onToggle);
      // a new list (refresh, first load) replaces .mp-list; the server moving the pick rewrites the field's value
      this.obs = new MutationObserver(function () { self.ready(); });
      this.obs.observe(el, { childList: true, subtree: false, attributes: true, attributeFilter: ["value"] });
      this.fobs = new MutationObserver(function () { self.mark(self.field().value); });
      if (this.field()) this.fobs.observe(this.field(), { attributes: true, attributeFilter: ["value"] });
      this.ready();
      if (this.details && this.details.open) this.onToggle();
    },
    updated: function () { this.ready(); },
    destroyed: function () {
      if (this.obs) this.obs.disconnect();
      if (this.fobs) this.fobs.disconnect();
      if (this.mp) this.mp.removeEventListener("click", this.onApply, true);
      if (this.details) this.details.removeEventListener("toggle", this.onToggle);
    },

    ready: function () {
      var list = this.list();
      if (!list) return;
      if (list !== this.seen) { this.seen = list; this.fillRecent(list); }
      this.mark(this.field() && this.field().value);
      this.filter();
    },

    fillRecent: function (list) {
      var g = list.querySelector(".mp-grp[data-g=recent]");
      if (!g) return;
      var cur = list.querySelector(".mp-grp[data-g=current] .mp-opt");
      var curRef = cur && cur.getAttribute("data-ref"), n = 0;
      recent().forEach(function (r) {
        if (r === curRef) return;
        var src = list.querySelector('.mp-grp[data-g=p] .mp-opt[data-ref="' + CSS.escape(r) + '"]');
        if (src) { g.appendChild(src.cloneNode(true)); n++; }
      });
      g.hidden = n === 0;
    },

    rows: function () { return Array.prototype.slice.call(this.list().querySelectorAll(".mp-opt")); },

    filter: function () {
      var list = this.list(), b = this.box();
      if (!list) return;
      var q = (b && b.value || "").trim().toLowerCase(), words = q.split(/\s+/).filter(Boolean);
      var any = false, exact = false;
      list.querySelectorAll(".mp-grp").forEach(function (g) {
        var shown = 0;
        g.querySelectorAll(".mp-opt").forEach(function (r) {
          if (r.classList.contains("mp-use")) return;
          var s = words.length ? score(r.getAttribute("data-q") || "", words) : 1;
          r.hidden = s === 0;
          r.style.order = words.length && s ? String(100 - Math.min(99, s)) : "";
          if (s) shown++;
          if (q && (r.getAttribute("data-ref") || "").toLowerCase().replace(/^openrouter\//, "") === q.replace(/^openrouter\//, "")) exact = true;
        });
        var empty = g.getAttribute("data-g") === "recent" && g.querySelectorAll(".mp-opt").length === 0;
        g.hidden = empty || shown === 0;
        if (shown) any = true;
      });
      this.useRow(list, q, exact);
      var none = list.querySelector(".mp-none");
      if (none) none.hidden = any || (SHAPE.test(q) && !exact);
      // keep the highlight on a shown row, else the first one
      var vis = this.visible();
      if (this.hi && vis.indexOf(this.hi) < 0) this.hi = null;
      this.light(words.length ? (this.hi || vis[0] || null) : this.hi);
    },

    // an id jcode may know that the list lacks (an OpenRouter vendor/model): offer it as typed
    useRow: function (list, q, exact) {
      var row = list.querySelector(".mp-use");
      if (!SHAPE.test(q) || exact) { if (row) row.remove(); return; }
      if (!row) {
        row = document.createElement("div");
        row.className = "mp-opt mp-use";
        row.setAttribute("role", "option");
        list.insertBefore(row, list.firstChild);
      }
      var ref = /^openrouter\//.test(q) ? q : "openrouter/" + q;
      row.setAttribute("data-ref", ref);
      row.textContent = "Use \u201c" + q + "\u201d (not in the list)";
    },

    // shown rows in screen order: groups in document order, rows by their rank
    visible: function () {
      var out = [], list = this.list();
      var use = list.querySelector(".mp-use");
      if (use) out.push(use);
      list.querySelectorAll(".mp-grp").forEach(function (g) {
        if (g.hidden) return;
        var rs = Array.prototype.slice.call(g.querySelectorAll(".mp-opt")).filter(function (r) { return !r.hidden; });
        rs.sort(function (a, b) { return (+a.style.order || 0) - (+b.style.order || 0); });
        out = out.concat(rs);
      });
      return out;
    },

    light: function (row) {
      if (this.hi) this.hi.classList.remove("hi");
      this.hi = row;
      if (row) { row.classList.add("hi"); row.scrollIntoView({ block: "nearest" }); }
    },

    key: function (e) {
      var vis = this.visible(), i = vis.indexOf(this.hi);
      if (e.key === "ArrowDown" || e.key === "ArrowUp") {
        e.preventDefault();
        if (!vis.length) return;
        i = e.key === "ArrowDown" ? Math.min(vis.length - 1, i + 1) : Math.max(0, i < 0 ? 0 : i - 1);
        this.light(vis[i]);
      } else if (e.key === "Enter") {
        e.preventDefault();
        if (this.hi) this.pick(this.hi);
      } else if (e.key === "Escape") {
        e.preventDefault();
        var b = this.box();
        if (b && b.value) { b.value = ""; this.filter(); }
        else if (this.details) { this.details.open = false; var s = this.details.querySelector("summary"); if (s) s.focus(); }
      }
    },

    mark: function (ref) {
      if (!this.list()) return;
      this.rows().forEach(function (r) {
        var on = !!ref && r.getAttribute("data-ref") === ref;
        r.classList.toggle("on", on);
        r.setAttribute("aria-selected", on ? "true" : "false");
      });
    },

    pick: function (row) {
      var ref = row.getAttribute("data-ref"), f = this.field();
      if (!ref || !f) return;
      f.value = ref;
      this.mark(ref);
      this.light(row);
      f.dispatchEvent(new Event("input", { bubbles: true }));
      var t = this.mp && this.mp.querySelector("select[data-mp-think]");
      if (t) t.focus({ preventScroll: true });
    }
  };
})();
