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
      this.sync();
    },
    updated: function () { this.sync(); },
    sync: function () {
      var d = this.el, want = d.hasAttribute("open");
      if (want && !modal(d)) {
        d.removeAttribute("open");
        try { d.showModal(); } catch (e) { d.setAttribute("open", ""); }
        var f = d.querySelector("[autofocus]");
        if (f) f.focus();
      } else if (!want && modal(d)) {
        d.close();
      }
    }
  };

  // <details class="modelsel" phx-hook="MpOpen">: a picker opened before the LiveView connected (its phx-click was
  // never sent) or opened from the keyboard asks for its list once connected / on toggle (the server ignores repeats)
  Hooks.MpOpen = {
    mounted: function () {
      var el = this.el, self = this;
      function ask() { if (el.open) self.pushEventTo(el, "open", {}); }
      el.addEventListener("toggle", ask);
      ask();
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
    },
    destroyed: function () { if (this._t) this.el.removeEventListener("toggle", this._t); }
  };
})();
