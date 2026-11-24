defmodule PoliankaWeb.StartCardTest do
  @moduledoc "Start / access-request popup: real hub_spawn asks and proposals copied from var/import/hub.db."
  use ExUnit.Case, async: true
  alias PoliankaWeb.Components.StartCard, as: SC

  @fx "test/web/fixtures/start_card.json" |> File.read!() |> JSON.decode!()
  @golden "test/web/fixtures/plain_access_cases.json" |> File.read!() |> JSON.decode!()

  defp ask(id), do: Enum.find(@fx["asks"], &(&1["id"] == id))
  defp prop(id), do: Enum.find(@fx["proposals"], &(&1["id"] == id))

  defp render(v) do
    %{v: v, __changed__: nil} |> SC.popup() |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()
  end

  defp open_ask(id), do: Map.put(ask(id), "status", "open")

  describe "plain access matches the TS golden cases (hub/tests/plain_access_cases.json)" do
    for c <- @golden["cases"] do
      @c c
      test "#{c["name"]}" do
        assert SC.line(@c["access"], @c["mode"]) == @c["line"]
        assert SC.parts(@c["access"], @c["mode"]) == @c["parts"]
        assert Enum.map(SC.risks(@c["access"], @c["mode"]), & &1.k) |> Enum.uniq() |> Enum.sort() == Enum.sort(@c["risks"])
      end
    end
  end

  test "model_short" do
    assert SC.model_short("anthropic/claude-opus-4") == "claude-opus-4"
    assert SC.model_short(nil) == "default model"
  end

  test "start ask v4 with proposal: title, version chip, diff, meta, access, note, actions" do
    a = open_ask("a_01M7ZR835Y0X3QXV97YWVHA38E")
    v = SC.view(a, proposal: prop("pr_01M7ZQZAGA2Y0586TGNRF0SCH2"))
    refute v.request?
    assert v.prop.version == 4
    assert v.prop.changed_labels != []
    assert v.title == "Polianka Elixir rewrite (from unified spec)"
    assert v.task =~ ~r/\S/
    assert v.meta =~ "build"
    assert Enum.map(v.options, & &1.id) == ~w(start edit cancel)

    h = render(v)
    assert h =~ "data-start-card=\"a_01M7ZR835Y0X3QXV97YWVHA38E\""
    assert h =~ "Polianka Elixir rewrite"
    assert h =~ ~r/v4<span[^>]*> · changed: /
    assert h =~ "What changed from v3"
    assert h =~ "Not a session yet"
    assert h =~ "data-sc-answer=\"start\""
    assert h =~ "data-sha=\"4ffdb24c2443\""
    assert h =~ "data-sc-answer=\"cancel\""
    assert h =~ "data-sc-answer=\"edit\""
    assert h =~ "data-answer=\"/frag/start/a_01M7ZR835Y0X3QXV97YWVHA38E/answer\""
    assert h =~ "data-sc-more"
    assert h =~ "Works in"
  end

  test "revised card leads with the diff and folds the unchanged card into a closed details" do
    v = SC.view(open_ask("a_01M7ZR835Y0X3QXV97YWVHA38E"), proposal: prop("pr_01M7ZQZAGA2Y0586TGNRF0SCH2"))
    assert SC.revised?(v)
    h = render(v)
    {d, _} = :binary.match(h, "data-pc-diff")
    {w, _} = :binary.match(h, "data-pc-what")
    assert d < w
    assert h =~ ~r/<details class="pc-full" data-pc-full[^>]*>\s*<summary>Full card \(v4\)/
    refute h =~ ~r/<details class="pc-full"[^>]* open/
  end

  test "start ask v2 (access changed): mode research, done_when, diff vs v1" do
    v = SC.view(open_ask("a_01M7KKGMDHZ5BZYA1K421DJGZA"), proposal: prop("pr_01M7KKGECZSK7QG0X7WD9B3QZF"))
    assert v.mode == "research"
    assert v.prop.version == 2
    h = render(v)
    assert h =~ "What changed from v1"
    assert h =~ "mouse-headfixed-review" or h =~ v.title
  end

  test "access request: adds, current line, allow/deny" do
    v = SC.view(open_ask("a_01M7JZ6RMX7K8BR6265CWXFMK9"))
    assert v.request?
    assert v.adds != []
    assert Enum.join(v.adds, " ") =~ "worktree for branch"
    assert v.now_line =~ "commits"
    h = render(v)
    assert h =~ "data-sc-answer=\"allow\""
    assert h =~ "data-sc-answer=\"deny\""
    refute h =~ "Not a session yet"
  end

  test "answered asks render without action buttons" do
    h = render(SC.view(ask("a_01M7ZR835Y0X3QXV97YWVHA38E"), proposal: prop("pr_01M7ZQZAGA2Y0586TGNRF0SCH2")))
    refute h =~ "data-sc-answer"
  end

  test "line_diff marks added and removed lines" do
    assert SC.line_diff("a\nb\nc", "a\nc\nd") == [{" ", "a"}, {"-", "b"}, {" ", "c"}, {"+", "d"}]
  end

  test "Elixir core start asks carry the bare proposal id (revised v2 card renders, no crash)" do
    a = open_ask("a_01M7KKGMDHZ5BZYA1K421DJGZA")
    ac = a["access"] |> then(&(if is_binary(&1), do: JSON.decode!(&1), else: &1))
    pid = ac["proposal"]["id"]
    bare = Map.put(a, "access", Map.put(Map.drop(ac, ["proposal"]), "proposal", pid))
    assert SC.prop_ref(bare["access"]) == %{"id" => pid, "version" => nil, "sha" => nil}
    v = SC.view(bare, proposal: prop(pid))
    assert v.prop.id == pid
    assert v.prop.version == 2
    h = render(v)
    assert h =~ "data-sc-answer=\"start\""
    assert SC.prop_ref(%{"proposal" => nil}) == nil
    assert SC.view(Map.put(bare, "access", Map.put(bare["access"], "proposal", "p_missing")), proposal: nil).id == bare["id"]
  end
end
