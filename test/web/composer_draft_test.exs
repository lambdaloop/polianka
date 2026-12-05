defmodule PoliankaWeb.ComposerDraftTest do
  # The composer's draft leaves the box only when the hub accepts the send ("sent": sent or queued), never at submit.
  # A failed send ("send_failed") keeps the text in the box, and a submit waits while an answer is still pending.
  use ExUnit.Case, async: true
  alias PoliankaWeb.Assets

  setup_all do
    {:ok, app: File.read!(Path.join(Assets.static_dir(), "app.js"))}
  end

  # the source of one composer method, from its header to the next method (4-space indent)
  defp method(app, header) do
    [_, rest] = String.split(app, header, parts: 2)
    [body | _] = String.split(rest, "\n    }", parts: 2)
    body
  end

  test "the optimistic echo shows a ghost bubble but does not clear the box or the saved draft", %{app: app} do
    body = method(app, "optimistic: function (idem, text) {")
    assert body =~ "ghost.className"
    refute body =~ ~s(this.ta.value = "")
    refute body =~ "localStorage.removeItem"
    refute body =~ "this.idem.value = rid()"
  end

  test "a sent answer clears the box only when it still holds the accepted text", %{app: app} do
    assert app =~ "var f = self.inflight[p.idem], same = !f || self.ta.value === f.text;"
    assert app =~ "if (same) { self.ta.value = \"\"; self.grow(); try { localStorage.removeItem(key); }"
  end

  test "a submit waits while an unanswered send is in flight", %{app: app} do
    assert app =~ "if (t.trim() && self.busy()) { ev.preventDefault(); ev.stopImmediatePropagation(); return; }"
    assert app =~ "busy: function () {"
  end

  test "a failed send keeps the text in the box instead of adding a second copy", %{app: app} do
    body = method(app, "revert: function (idem) {")
    assert body =~ "if (!this.ta.value) { this.ta.value = f.text"
    refute body =~ "cur ?"
  end

  test "the composer script still parses as JavaScript" do
    case System.find_executable("node") do
      nil ->
        :ok

      node ->
        path = Path.join(Assets.static_dir(), "app.js")
        assert {_, 0} = System.cmd(node, ["--check", path], stderr_to_stdout: true, env: [])
    end
  end
end
