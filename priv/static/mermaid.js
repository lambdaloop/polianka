// ```mermaid blocks (Md renders <div class="mmd" data-mermaid><pre class="mmd-src">src</pre></div>):
// mermaid.min.js (vendored, 2.5 MB) loads only when a page has one; each block is drawn once and the
// SVG kept (the container is phx-update=ignore). A parse error keeps the source visible with the error.
(function () {
  let lib = null;
  function load() {
    if (lib) return lib;
    lib = new Promise((ok, bad) => {
      const s = document.createElement("script");
      s.src = "/static/vendor/mermaid.min.js";
      s.onload = () => ok(window.mermaid);
      s.onerror = () => { lib = null; bad(new Error("mermaid.js failed to load")); };
      document.head.appendChild(s);
    });
    return lib;
  }
  let n = 0, theme = null;
  async function draw(el) {
    if (el.dataset.mmdState) return;
    el.dataset.mmdState = "busy";
    const pre = el.querySelector(".mmd-src");
    const src = pre ? pre.textContent : "";
    try {
      const m = await load();
      const t = document.documentElement.dataset.theme === "light" ? "default" : "dark";
      if (t !== theme) { m.initialize({ startOnLoad: false, theme: t, securityLevel: "strict" }); theme = t; }
      const { svg } = await m.render("mmd-svg-" + (++n), src);
      const fig = document.createElement("div");
      fig.className = "mmd-fig";
      fig.innerHTML = svg;
      const det = document.createElement("details");
      det.className = "mmd-srcbox";
      det.innerHTML = "<summary>source</summary>";
      if (pre) det.appendChild(pre);
      el.replaceChildren(fig, det);
      el.dataset.mmdState = "ok";
    } catch (e) {
      document.getElementById("dmmd-svg-" + n)?.remove(); // mermaid leaves its error svg in <body>
      const note = document.createElement("div");
      note.className = "mmd-err";
      note.textContent = "diagram not drawn: " + String((e && e.message) || e).split("\n")[0].slice(0, 200);
      el.insertBefore(note, el.firstChild);
      el.dataset.mmdState = "err";
    }
  }
  function scan(root) {
    (root.querySelectorAll ? root : document).querySelectorAll("[data-mermaid]:not([data-mmd-state])").forEach(draw);
  }
  function boot() {
    scan(document);
    new MutationObserver((ms) => {
      for (const m of ms) for (const a of m.addedNodes) if (a.nodeType === 1) {
        if (a.matches("[data-mermaid]")) draw(a); else if (a.querySelector("[data-mermaid]")) scan(a);
      }
    }).observe(document.body, { childList: true, subtree: true });
  }
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", boot); else boot();
})();
