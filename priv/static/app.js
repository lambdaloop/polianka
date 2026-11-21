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
      this.ta.addEventListener("keydown", function (ev) {
        if (ev.key === "Enter" && (ev.ctrlKey || ev.metaKey)) {
          ev.preventDefault();
          var b = self.el.querySelector("[data-send]"); b ? b.click() : self.el.requestSubmit();
        } else if (ev.key === "Escape") {
          var st = self.el.querySelector("[data-stop]"); if (st) st.click();
        }
      });
      this.handleEvent("sent", function (p) {
        if (key !== "draft:" + p.nid) return;
        self.ta.value = ""; self.grow();
        try { localStorage.removeItem(key); } catch (e) {}
        self.idem.value = rid(); sessionStorage.setItem("idem:" + key, self.idem.value);
      });
    },
    updated: function () {
      // the hidden idem input is server-rendered empty; keep ours
      var k = sessionStorage.getItem("idem:" + this.el.dataset.draft);
      if (k && !this.idem.value) this.idem.value = k;
    },
    grow: function () { var t = this.ta; t.style.height = "auto"; t.style.height = Math.min(t.scrollHeight, 320) + "px"; }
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
