defmodule Polianka.Prompts.LaunchRulesTest do
  @moduledoc """
  c12 (lane K): the launch path (`Launch.system_prompt/2`, the prompt a session starts with) always renders the
  new rule texts; it no longer reads the records switch.
  """
  use ExUnit.Case, async: false

  alias Polianka.Edge.Runtime.Launch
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

  defp golden, do: File.read!(Path.join([__DIR__, "fixtures", "all_new", "s_r1.txt"]))

  test "sessions start with every rule's new text, whatever the store holds", %{store: s, root: root, lib: lib} do
    prompt = system_prompt(root, prompts_dir: @shipped, records_store: s)
    assert prompt == golden()

    for {name, f} <- PromptRules.fragments(lib) do
      assert prompt =~ String.trim_trailing(f.body), name
    end

    assert system_prompt(root, prompts_dir: @shipped, records_store: nil) == prompt
    {:ok, dead} = Exqlite.Sqlite3.open(":memory:")
    :ok = Exqlite.Sqlite3.close(dead)
    assert system_prompt(root, prompts_dir: @shipped, records_store: {:conn, dead}) == prompt
  end
end
