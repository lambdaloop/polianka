defmodule PoliankaWeb.SwitchRaceTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.{Assets, SessionLive}

  defp sock(nid), do: %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, nid: nid, cards: [], card_lo: :unloaded}}

  # The cards of the session just left are read off the LiveView process; the user may already be on
  # another session by the time they arrive (patches reuse the process). Those cards must not land there.
  test "a late post_cards result for the session we left is dropped" do
    s = sock("n2")
    card = %{id: "c1", ts: "2026-11-24T20:00:00Z", kind: "claim"}
    assert {:noreply, ^s} = SessionLive.handle_async(:post_cards, {:ok, {"n1", [card]}}, s)
    assert {:noreply, ^s} = SessionLive.handle_async(:post_cards, {:exit, :boom}, s)
    assert {:noreply, ^s} = SessionLive.handle_async(:post_cards, {:ok, [card]}, s)
  end

  test "a post_cards result for the current session is merged" do
    s = sock("n1")
    assert {:noreply, s2} = SessionLive.handle_async(:post_cards, {:ok, {"n1", []}}, s)
    assert s2.assigns.cards == []
  end

  # Client-side contract (no JS runner in the suite; scripts/switch_stress.py exercises it in a browser):
  # a failed live_patch makes LiveView reload window.location.href, still the PREVIOUS page, so the chat
  # stayed on the old session after a reconnect/hot reload. nav.js records the clicked page, app.js
  # makes that fallback reload go there instead, and re-applies the click when the socket reopens still on the old page.
  test "sidebar clicks record the target and the LiveView redirect fallback uses it" do
    dir = Assets.static_dir()
    nav = File.read!(Path.join(dir, "nav.js"))
    app = File.read!(Path.join(dir, "app.js"))
    assert nav =~ "window.plkNavTarget = {"
    # a click back to the current page clears the target, so a later reconnect never jumps elsewhere
    assert nav =~ "window.plkNavTarget = null; return; }"
    assert nav =~ "addEventListener('popstate'"
    assert app =~ "ls.redirect = function"
    assert app =~ "window.plkNavTarget"
    assert :binary.match(app, "ls.redirect = function") < :binary.match(app, "ls.connect()")
    # a patch lost silently (socket dropped in flight, channel rejoined at the old URL) is re-applied on reopen
    assert app =~ "function reconcileNav"
    assert app =~ "getSocket().onOpen("
    assert :binary.match(app, "getSocket().onOpen(") < :binary.match(app, "ls.connect()")
  end

  # The chat froze on the previous session after any redirect-type navigation (clicks from Overview, inbox, home):
  # stepfold.js was only inlined in dead-rendered session pages, so on other first loads window.plkStepFold was
  # undefined, the Tx hook threw "stepFold is not a function" while the new page mounted, and LiveView left that
  # join pending for good (every later diff queued, DOM stuck, URL/title/sidebar moving on).
  test "stepfold.js is loaded on every page before app.js and app.js never throws without it" do
    layout = File.read!(Path.expand("../../lib/polianka_web/components/layouts.ex", __DIR__))
    app = File.read!(Path.join(Assets.static_dir(), "app.js"))
    assert :binary.match(layout, ~s|Assets.url("stepfold.js")|) < :binary.match(layout, ~s|Assets.url("app.js")|)
    refute app =~ "var stepFold = window.plkStepFold"
    assert app =~ "function stepFold(el) { if (window.plkStepFold)"

    assert "stepfold.js" in String.split(
             File.read!(Path.expand("../../lib/polianka_web/pwa_controller.ex", __DIR__)),
             ~r/[\s~w()]+/
           )
  end

  # A short page shows the older-rows button just above the fold; without a reader input guard the hook loaded
  # 100 older rows by itself ~300 ms after every sidebar switch, and they shifted the view (CLS 0.24-0.39 at 1280 px).
  test "older rows load by themselves only after the reader scrolled or pressed a key" do
    app = File.read!(Path.join(Assets.static_dir(), "app.js"))
    assert app =~ "es[i].isIntersecting && !self.loading && self.ready && self.user"
    assert app =~ ~s|this.uev = ["wheel", "touchstart", "keydown", "mousedown"]|
  end

  # The overlay shown on a sidebar click stood over the whole main column, so the sticky tab bar and the composer
  # vanished for ~100-400 ms while the cloned transcript stayed; it must stop below the bar and above the composer.
  test "the switch overlay leaves the tab bar and the composer uncovered" do
    nav = File.read!(Path.join(Assets.static_dir(), "nav.js"))
    assert nav =~ "document.querySelector('.topstack')"
    assert nav =~ "var bot = cp ? Math.max(0, innerHeight - cp.getBoundingClientRect().top) : 0;"
    assert nav =~ "if (bot) sk.style.bottom = bot + 'px';"
  end

  # The cloned session header is sticky at top: var(--top-h) inside the overlay, which itself starts below the tab bar:
  # it painted one bar height (42 px, 90 px on a phone) too low for 1-8 frames and jumped up when the page arrived.
  test "the switch overlay restarts sticky offsets at its own top" do
    nav = File.read!(Path.join(Assets.static_dir(), "nav.js"))
    assert nav =~ "sk.style.setProperty('--top-h', '0px');"
  end

  # Pages load fast enough that the thin progress line at the top of the screen only made a switch feel slower; the
  # instant overlay stays, the line (nav.js bar and the cached-page ::after line in core.css) is gone.
  test "a sidebar switch shows no loading line at the top" do
    nav = File.read!(Path.join(Assets.static_dir(), "nav.js"))
    css = File.read!(Path.join(Assets.static_dir(), "core.css"))
    refute nav =~ "nav-bar"
    refute css =~ "#nav-bar"
    refute css =~ "@keyframes navbar"
    refute css =~ "plk-cached"
    assert nav =~ "sk.id = 'nav-skel'"
  end
end
