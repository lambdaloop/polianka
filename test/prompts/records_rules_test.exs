defmodule Polianka.Prompts.RecordsRulesTest do
  @moduledoc "c12 (lane K): prompt rules follow the records switch per kind and topic; old text is today's wording."
  use ExUnit.Case, async: false

  alias Polianka.Edge.Runtime.{Launch, Prompts}
  alias Polianka.Records.{Kinds, Sql, Switch}
  alias Polianka.Root.{PromptCompose, PromptRules, PromptsRt}

  @root Path.join(__DIR__, "..") |> Path.expand()
  @shipped Path.join([@root, "..", "priv", "prompts"]) |> Path.expand()
  @state Path.join([@root, "root", "fixtures", "input_compose.json"])
         |> File.read!()
         |> JSON.decode!()
         |> Map.fetch!("compose_cases")
         |> hd()
         |> Map.fetch!("state")

  @settings %{"access" => ["read", "jobs"], "pace" => "tending", "plan" => "off"}

  setup do
    on_exit(fn -> Polianka.Config.put_test(:records_rollback, false) end)
    %{lib: PromptCompose.load_library(shipped_dir: @shipped, repo: nil)}
  end

  # a child with jobs access and tending pace, so every fragment's parent layer is in its prompt
  defp state do
    kids =
      Enum.map(@state["children"], fn c ->
        if c["id"] == "s_r1",
          do: Map.merge(c, %{"mode" => "research", "settings" => @settings, "access" => %{"jobs" => true}}),
          else: c
      end)

    @state |> Map.put("folder", false) |> Map.put("children", kids)
  end

  defp compose(opts \\ []) do
    {:ok, text, c} = Prompts.compose(state(), "s_r1", [prompts_dir: @shipped, read_task: fn _ -> nil end] ++ opts)
    {text, c.record}
  end

  defp all(lib, mode), do: Map.new(PromptRules.kinds(lib), &{&1, mode})
  defp text(lib, name, half), do: String.trim_trailing(Map.fetch!(PromptRules.fragments(lib)[name], half).body)

  test "every fragment has an old and a new text, a rule id, a summary and known kinds", %{lib: lib} do
    frags = PromptRules.fragments(lib)
    assert map_size(frags) == 11

    for {name, f} <- frags do
      assert f.old && f.new, name
      assert f.new.meta["rule"] in ~w(K1 K2 K3 K4 K5 K6), name
      assert is_binary(f.new.meta["summary"]), name
      assert PromptRules.needs(f) != [], name
      assert Enum.all?(PromptRules.needs(f), &(&1 in Kinds.names())), name
    end
  end

  test "each fragment is used exactly once across the shipped prompt files", %{lib: lib} do
    bodies = lib.shipped |> Enum.reject(fn {id, _} -> PromptRules.fragment_id?(id) end) |> Enum.map(&elem(&1, 1).body)

    for name <- Map.keys(PromptRules.fragments(lib)) do
      n = bodies |> Enum.map(&length(String.split(&1, "{{rule_#{name}}}"))) |> Enum.map(&(&1 - 1)) |> Enum.sum()
      assert n == 1, name
    end
  end

  test "with no switch, old and shadow modes, the prompt uses only the old texts", %{lib: lib} do
    {none, rec} = compose()
    assert {^none, _} = compose(record_modes: all(lib, "old"))
    assert {^none, _} = compose(record_modes: all(lib, "shadow"))
    refute none =~ "{{"
    assert rec.record_modes |> Map.values() |> Enum.uniq() == ["old"]

    for name <- Map.keys(PromptRules.fragments(lib)) do
      assert none =~ text(lib, name, :old), name
      refute none =~ text(lib, name, :new), name
    end

    # today's wording, byte for byte, for the lines a running session reads most
    assert none =~ "on approval your session restarts with the access within seconds"
    assert none =~ "If she hasn't answered in 10 min"
    assert none =~ "- Keep hub_status current: what you're doing and your next step."
  end

  test "all new: every new text and none of the old", %{lib: lib} do
    {text, rec} = compose(record_modes: all(lib, "new"))
    refute text =~ "{{"
    assert rec.record_modes |> Map.values() |> Enum.uniq() == ["new"]

    for name <- Map.keys(PromptRules.fragments(lib)) do
      assert text =~ text(lib, name, :new), name
      refute text =~ text(lib, name, :old), name
    end
  end

  test "one kind switched changes only the rules that need it" do
    {old, _} = compose()
    {grant, rec} = compose(record_modes: %{"grant" => "new"})
    assert rec.record_modes["access_at_call"] == "new"
    assert rec.record_modes["access_session"] == "new"
    assert rec.record_modes["wake_digest"] == "old"
    assert grant =~ "on approval the access applies at your next tool call, without a restart"

    # a rule needing several kinds waits for all of them
    {_, rec} = compose(record_modes: %{"adhoc" => "new", "land" => "new"})
    assert rec.record_modes["requests_asks"] == "new"
    assert rec.record_modes["requests"] == "old"

    # undoing the switch restores the old prompt exactly
    assert {^old, _} = compose(record_modes: %{"grant" => "old"})
  end

  test "the rollback flag gives the old texts whatever the modes", %{lib: lib} do
    {old, _} = compose()
    Polianka.Config.put_test(:records_rollback, true)
    assert {^old, rec} = compose(record_modes: all(lib, "new"))
    assert rec.record_modes |> Map.values() |> Enum.uniq() == ["old"]
  end

  test "modes come from a records store per topic, and rollback wins there too", %{lib: lib} do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    Sql.create!(db)
    store = {:conn, db}
    topic = get_in(state(), ["topic", "name"])
    {old, _} = compose(records_store: store)

    {:ok, _} = Switch.set(store, "lili", "watch", topic, "new")
    {:ok, _} = Switch.set(store, "lili", "watch", "other", "new")
    {text, rec} = compose(records_store: store)
    assert rec.record_modes["watch_jobs"] == "new" and rec.record_modes["watch_tending"] == "new"
    assert text =~ text(lib, "watch_jobs", :new)

    {:ok, _} = Switch.set(store, "lili", "watch", topic, "shadow")
    assert {^old, _} = compose(records_store: store)

    {:ok, _} = Switch.set(store, "lili", "watch", topic, "new")
    Polianka.Config.put_test(:records_rollback, true)
    assert {^old, _} = compose(records_store: store)
  end

  test "the manager's per-turn view carries record_modes from the switch, so presence follows a flip" do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    Sql.create!(db)
    st = %{o: [records_store: {:conn, db}]}
    s = %{"id" => "r", "topic" => "t9"}
    base = %{"now" => 1_000_000, "root_sid" => "r", "children" => [], "topic" => %{"name" => "t9"}}
    turn = fn -> PromptsRt.dynamic_for(Launch.with_record_modes(base, st, s), "r") end

    view = Launch.with_record_modes(base, st, s)
    assert view["record_modes"] == Map.new(Kinds.names(), &{&1, "old"})
    assert turn.() =~ "Every ask waits up to 10 min"

    {:ok, _} = Switch.set({:conn, db}, "lili", "ask_answer", "t9", "new")
    assert Launch.with_record_modes(base, st, s)["record_modes"]["ask_answer"] == "new"
    assert turn.() =~ "Every ask waits until its deadline"

    Polianka.Config.put_test(:records_rollback, true)
    assert turn.() =~ "Every ask waits up to 10 min"
    # no readable store: every kind stays old
    assert Launch.with_record_modes(base, %{o: [records_store: {:conn, :gone}]}, s)["record_modes"]["ask_answer"] ==
             "old"
  end

  test "a running session is told which rules changed since its prompt", %{lib: lib} do
    {_, rec} = compose()
    assert PromptRules.changed_lines(lib, rec.record_modes, %{}) == []
    refute PromptRules.stale?(lib, rec.record_modes, %{"watch" => "shadow"})

    # two fragments of the same rule share one line
    assert PromptRules.changed_lines(lib, rec.record_modes, %{"grant" => "new"}) == [
             "rule changed: access you are granted applies at your next tool call, without a restart",
             "rule changed: if a write still fails after approval, contact_parent \"blocked\" with the path, the error and the time"
           ]

    {_, rec} = compose(record_modes: %{"grant" => "new"})
    assert PromptRules.changed_lines(lib, rec.record_modes, %{"grant" => "new"}) == []
    # rolled back: the old wording is the change
    assert [_, _, _] = PromptRules.changed_lines(lib, rec.record_modes, %{})
  end

  test "the checking-your-own-work section is in every prompt", %{lib: lib} do
    for opts <- [[], [record_modes: all(lib, "new")]] do
      {text, _} = compose(opts)
      assert text =~ "## Checking your own work"
      assert text =~ "A first-try success gets one more check"
    end
  end

  test "a library without fragments gives no rule vars and no record_modes key (golden records unchanged)" do
    lib = PromptCompose.library_from(%{"base" => "---\nid: base\nversion: 1\n---\nhi"})
    assert PromptRules.vars(lib, %{"grant" => "new"}, %{}) == %{}
    assert PromptRules.used(lib, nil) == %{}
  end
end
