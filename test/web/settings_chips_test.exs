defmodule PoliankaWeb.SettingsChipsTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias PoliankaWeb.Controls.SettingsChips
  alias PoliankaWeb.Read.Marks

  defmodule Fake do
    defp tell(msg), do: send(List.last(Process.get(:"$callers")), msg)

    def set_settings(nid, name, value, opts) do
      tell({:set_settings, nid, name, value, opts})
      if value == "bad", do: {:error, "nope"}, else: {:ok, "c1"}
    end
  end

  defp sock(assigns) do
    {:ok, s} = SettingsChips.mount(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, myself: nil}})
    {:ok, s} = SettingsChips.update(assigns, s)
    s
  end

  defp html(s), do: render_component(SettingsChips, Map.drop(s.assigns, [:__changed__, :myself, :flash]))

  @node %{"id" => "n_1", "name" => "w", "mode" => "research"}
  @base %{id: "settings-n_1", node: @node, actions: Fake, marks_inject: %{}}

  defp opened(assigns) do
    {:noreply, s} = SettingsChips.handle_event("info", %{}, sock(assigns))
    s
  end

  test "the header holds only one small info icon, the popover stays closed until tapped" do
    h = html(sock(@base))
    assert h =~ ~s(id="settings-n_1-info")
    refute h =~ "settings-n_1-pop"
    refute h =~ "set-chip\""
    refute h =~ "mark-"
  end

  test "the popover lists the settings of an old session, mapped by its type" do
    for {mode, a, p, l} <- [
          {"build", "code", "solo", "first"},
          {"research", "read", "solo", "off"},
          {"ops", "jobs + data", "tending", "off"},
          {"studio", "code", "together", "off"}
        ] do
      h = html(opened(%{@base | node: %{@node | "mode" => mode}}))
      assert h =~ ~r/id="settings-n_1-access"[^>]*>.*<b>Access<\/b><span>#{Regex.escape(a)}</s
      assert h =~ ~r/id="settings-n_1-pace"[^>]*>.*<b>Pace<\/b><span>#{p}</s
      assert h =~ ~r/id="settings-n_1-plan"[^>]*>.*<b>Plan<\/b><span>#{l}</s
    end
  end

  test "the popover also lists model, effort, harness and notes, and the icon warns when offline" do
    node = Map.merge(@node, %{"model" => "claude-opus-5-5", "thinking" => "medium"})
    h = html(opened(Map.merge(@base, %{node: node, harness: "jcode", online: false, access_pending: true})))
    assert h =~ ~r/settings-n_1-fact-Model.*claude-opus-5-5/s
    assert h =~ ~r/settings-n_1-fact-Effort.*medium/s
    assert h =~ "settings-n_1-fact-Harness"
    assert h =~ "settings-n_1-fact-Offline"
    assert h =~ "settings-n_1-fact-Access"
    assert h =~ ~r/info-btn[^"]* warn/
  end

  test "a manager's popover has facts but no settings or marks" do
    h = html(opened(Map.merge(@base, %{root: true, harness: "jcode", marks_inject: %{made: 2}})))
    refute h =~ "settings-n_1-pace"
    refute h =~ "mark-made"
    assert h =~ "settings-n_1-fact-Harness"
  end

  test "one tap opens a setting and one tap on an option changes it" do
    s = opened(@base)
    refute html(s) =~ "settings-n_1-pop-pace"
    {:noreply, s} = SettingsChips.handle_event("open", %{"s" => "pace"}, s)
    h = html(s)
    assert h =~ ~s(id="settings-n_1-pop-pace")
    for v <- ~w(together solo tending), do: assert(h =~ ~s(id="settings-n_1-pace-#{v}"))

    {:noreply, s} = SettingsChips.handle_event("pick", %{"s" => "pace", "v" => "together"}, s)
    assert_receive {:set_settings, "n_1", "pace", "together", _}
    # render_component re-runs update/2 from the row, so read the optimistic value off the socket
    assert s.assigns.set["pace"] == "together"
    assert s.assigns.open == nil
  end

  test "access toggles one tag at a time and read alone is the floor" do
    assert SettingsChips.toggled(["read"], "code") == ["code"]
    assert SettingsChips.toggled(["code"], "jobs") == ["code", "jobs"]
    assert SettingsChips.toggled(["code", "jobs"], "code") == ["jobs"]
    assert SettingsChips.toggled(["code"], "code") == ["read"]
    assert SettingsChips.toggled(["code", "data"], "read") == ["read"]

    s = sock(@base)
    {:noreply, _} = SettingsChips.handle_event("pick", %{"s" => "access", "v" => "code"}, s)
    assert_receive {:set_settings, "n_1", "access", ["code"], opts}
    assert opts[:confirm_widen] == true
  end

  test "a failed change keeps the old value and says why" do
    s = sock(@base)
    {:noreply, s} = SettingsChips.handle_event("pick", %{"s" => "plan", "v" => "bad"}, s)
    assert s.assigns.set["plan"] == "off"
    assert s.assigns.error =~ "nope"
  end

  test "marks show only the kinds of work present in the record" do
    h = html(opened(%{@base | marks_inject: %{made: 3, found: 1, ran: 0}}))
    assert h =~ ~s(id="settings-n_1-mark-made")
    assert h =~ ~s(id="settings-n_1-mark-found")
    refute h =~ "mark-ran"
    refute h =~ "mark-talked"
    assert Marks.present(%{"talked" => 2, made: 1}) == [made: 1, talked: 2]
    assert Marks.present(nil) == []
  end

  test "the strip above the header shows the three settings as one row of tags" do
    h = render_component(&SettingsChips.strip/1, %{node: %{@node | "mode" => "ops"}, nid: "n_1"})
    assert h =~ ~s(id="settings-n_1-strip")
    assert h =~ ~r/id="settings-n_1-tag-access".*Access<\/b> jobs \+ data/s
    assert h =~ ~r/id="settings-n_1-tag-pace".*Pace<\/b> tending/s
    assert h =~ ~r/id="settings-n_1-tag-plan".*Plan<\/b> off/s
    assert h =~ ~s(phx-target="#settings-n_1")
  end

  test "the info icon toggles the popover on tap and closes it on a second tap" do
    {:noreply, s} = SettingsChips.handle_event("info", %{}, sock(@base))
    assert s.assigns.info
    {:noreply, s} = SettingsChips.handle_event("info", %{}, s)
    refute s.assigns.info
  end

  test "the stylesheet never clips the title row, so the info popover is visible" do
    css = File.read!(Path.join(:code.priv_dir(:polianka), "static/core.css"))
    # the last rule for .sh-main wins: it must be overflow:visible
    [last | _] = Regex.scan(~r/[^{}]*\.sh-main\s*\{[^}]*\}/, css) |> Enum.reverse() |> hd()
    assert last =~ "overflow:visible"
  end
end
