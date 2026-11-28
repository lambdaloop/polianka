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

  test "three chips show the settings of an old session, mapped by its type" do
    for {mode, a, p, l} <- [
          {"build", "code", "solo", "first"},
          {"research", "read", "solo", "off"},
          {"ops", "jobs + data", "tending", "off"},
          {"studio", "code", "together", "off"}
        ] do
      h = html(sock(%{@base | node: %{@node | "mode" => mode}}))
      assert h =~ ~r/id="settings-n_1-access"[^>]*>.*<b>Access<\/b> #{Regex.escape(a)}/s
      assert h =~ ~r/id="settings-n_1-pace"[^>]*>.*<b>Pace<\/b> #{p}/s
      assert h =~ ~r/id="settings-n_1-plan"[^>]*>.*<b>Plan<\/b> #{l}/s
    end
  end

  test "one tap opens a chip and one tap on an option changes the setting" do
    s = sock(@base)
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
    h = html(sock(%{@base | marks_inject: %{made: 3, found: 1, ran: 0}}))
    assert h =~ ~s(id="settings-n_1-mark-made")
    assert h =~ ~s(id="settings-n_1-mark-found")
    refute h =~ "mark-ran"
    refute h =~ "mark-talked"
    assert Marks.present(%{"talked" => 2, made: 1}) == [made: 1, talked: 2]
    assert Marks.present(nil) == []
  end
end
