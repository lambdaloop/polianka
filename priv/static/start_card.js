// Start / access-request card popup: [data-pop] on an ask card -> GET fragment into <dialog id="sc-pop">.
(function () {
  function dlg() {
    var d = document.getElementById("sc-pop");
    if (!d) { d = document.createElement("dialog"); d.id = "sc-pop"; d.className = "sc-dialog"; document.body.appendChild(d);
      d.addEventListener("click", function (e) { if (e.target === d) d.close(); }); }
    return d;
  }
  function csrf() { var m = document.querySelector("meta[name=csrf-token]"); return m ? m.content : ""; }
  function open(url) {
    var d = dlg(); d.innerHTML = '<div class="sc-pop sc-loading">Loading…</div>'; if (!d.open) d.showModal();
    d.dataset.url = url;
    fetch(url, {credentials: "same-origin"}).then(function (r) { return r.text().then(function (t) { return [r.ok, t]; }); })
      .then(function (x) { d.innerHTML = x[0] ? x[1] : '<div class="sc-pop"><p class="sc-err">Could not load: ' + x[1] + '</p></div>'; });
  }
  document.addEventListener("click", function (e) {
    var t = e.target;
    var d = document.getElementById("sc-pop");
    if (d && d.contains(t)) {
      if (t.closest("[data-sc-close]")) { d.close(); return; }
      var more = t.closest("[data-sc-more]");
      if (more) { var tk = d.querySelector("[data-sc-task]"); if (tk) tk.classList.toggle("sc-open"); more.textContent = tk && tk.classList.contains("sc-open") ? "Show less" : "Show more"; return; }
      var b = t.closest("[data-sc-answer]");
      if (b) {
        var root = b.closest("[data-start-card]"), msg = d.querySelector("[data-sc-msg]");
        if (b.dataset.scAnswer === "edit") {  // hand over to the card's inline AccessEditor (LiveView)
          var card = document.querySelector('[data-pc="ask:' + root.dataset.startCard + '"]');
          var ed = card && card.querySelector('button[phx-click="toggle"]');
          d.close();
          if (ed) { card.scrollIntoView({block: "center"}); ed.click(); }
          else if (msg) msg.textContent = "Open the card in its session to edit.";
          return;
        }
        var fd = new URLSearchParams({option: b.dataset.scAnswer, sha: b.dataset.sha || "", node: root.dataset.node || "", topic: root.dataset.topic || ""});
        b.disabled = true;
        if (window.PoliankaAnswered) window.PoliankaAnswered(root.dataset.startCard, b.textContent, b.dataset.scAnswer);
        fetch(root.dataset.answer, {method: "POST", credentials: "same-origin", headers: {"x-csrf-token": csrf()}, body: fd})
          .then(function (r) { return r.json(); })
          .then(function (j) { if (msg) msg.textContent = j.ok ? "Sent: " + b.dataset.scAnswer : "Failed: " + j.error; if (j.ok) setTimeout(function () { d.close(); }, 600); else b.disabled = false; })
          .catch(function (err) { b.disabled = false; if (msg) msg.textContent = "Failed: " + err; });
        return;
      }
      return;
    }
    var c = t.closest("[data-pop]");
    if (!c) return;
    // controls inside the card keep their own click; a details around the card (the fold) does not count
    var hit = t.closest("button, a, input, textarea, select, label, form, details, summary");
    if (hit && c.contains(hit)) return;
    e.preventDefault(); open(c.dataset.pop);
  });
  document.addEventListener("keydown", function (e) {
    if (e.key !== "Enter") return; var c = e.target.closest && e.target.closest("[data-pop]");
    if (c && e.target === c) { e.preventDefault(); open(c.dataset.pop); }
  });
})();
