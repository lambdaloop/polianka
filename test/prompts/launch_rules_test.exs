defmodule Polianka.Prompts.LaunchRulesTest do
  @moduledoc """
  c12 (lane K): the launch path (`Launch.system_prompt/2`, the prompt a session starts with) reads the topic's
  switch records, so a kind switched to "new" gives the new rule text and rollback gives today's text back.
  """
  use ExUnit.Case, async: false

  alias Polianka.Edge.Runtime.Launch
  alias Polianka.Records.Switch
  alias Polianka.Root.{PromptCompose, PromptRules}

  @root Path.join(__DIR__, "..") |> Path.expand()
  @shipped Path.join([@root, "..", "priv", "prompts"]) |> Path.expand()
  @state Path.join([@root, "root", "fixtures", "input_compose.json"])
         |> File.read!()
         |> JSON.decode!()
         |> Map.fetch!("compose_cases")
         |> hd()
         |> Map.fetch!("state")

  @settings %{"access" => ["read", "jobs"], "pace" => "tending", "plan" => "off"}

  # stands in for the topic's Root.Server: answers root_view with the fixture view
  defmodule Root do
    @moduledoc false
    use GenServer
    def start_link(view), do: GenServer.start_link(__MODULE__, view)
    @impl true
    def init(view), do: {:ok, view}
    @impl true
    def handle_call({:root_view, _children}, _from, view), do: {:reply, view, view}
  end

  setup do
    on_exit(fn -> Polianka.Config.put_test(:records_rollback, false) end)
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    Polianka.Records.Sql.create!(db)
    root = start_supervised!({Root, view()})
    %{store: {:conn, db}, root: root, lib: PromptCompose.load_library(shipped_dir: @shipped, repo: nil)}
  end

  defp view do
    kids =
      Enum.map(@state["children"], fn c ->
        if c["id"] == "s_r1",
          do: Map.merge(c, %{"mode" => "research", "settings" => @settings, "access" => %{"jobs" => true}}),
          else: c
      end)

    @state |> Map.put("folder", false) |> Map.put("children", kids)
  end

  defp topic, do: get_in(view(), ["topic", "name"])

  defp system_prompt(root, o) do
    st = %{
      roots: %{topic() => root},
      mirror: :ets.new(:launch_rules_mirror, [:set, :public]),
      stab: nil,
      autonomy: %{},
      o: o
    }

    Launch.system_prompt(st, %{"id" => "s_r1", "topic" => topic(), "role" => "worker"})
  end

  defp new_text(lib, name), do: String.trim_trailing(PromptRules.fragments(lib)[name].new.body)
  defp old_text(lib, name), do: String.trim_trailing(PromptRules.fragments(lib)[name].old.body)

  test "a topic switched to new for grant starts sessions with the new access rule; rollback gives the old prompt",
       %{store: store, root: root, lib: lib} do
    o = [prompts_dir: @shipped, records_store: store]
    old = system_prompt(root, o)
    assert old =~ old_text(lib, "access_at_call")
    refute old =~ new_text(lib, "access_at_call")
    # with every switch old, the prompt is the one composed without any store
    assert old == system_prompt(root, prompts_dir: @shipped, records_store: nil)

    {:ok, _} = Switch.set(store, "lili", "grant", topic(), "new")
    new = system_prompt(root, o)
    assert new =~ new_text(lib, "access_at_call")
    refute new =~ old_text(lib, "access_at_call")
    # only grant's rules changed: the watch rule (another kind) is still the old text
    assert new =~ old_text(lib, "watch_jobs")

    Polianka.Config.put_test(:records_rollback, true)
    assert system_prompt(root, o) == old
  end

  test "another topic's switch does not reach this topic's sessions", %{store: store, root: root} do
    o = [prompts_dir: @shipped, records_store: store]
    old = system_prompt(root, o)
    {:ok, _} = Switch.set(store, "lili", "grant", "some-other-topic", "new")
    assert system_prompt(root, o) == old
  end

  test "a store that cannot be read leaves every rule old", %{store: store, root: root} do
    old = system_prompt(root, prompts_dir: @shipped, records_store: store)
    {:ok, dead} = Exqlite.Sqlite3.open(":memory:")
    :ok = Exqlite.Sqlite3.close(dead)
    assert system_prompt(root, prompts_dir: @shipped, records_store: {:conn, dead}) == old
  end
end
