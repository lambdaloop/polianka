defmodule Polianka.TopicLink.OwnerContractTest do
  # architecture B5 (F5, F6): every hub-side caller that reaches a topic goes through Owner.route/lookup, or is
  # classified as edge-scoped. The scan fails on a new, unclassified caller. The behaviour tests run the routed
  # sender against both owner kinds and against an unreachable node.
  use ExUnit.Case, async: false
  alias Polianka.Commands.Native
  alias Polianka.EventStore
  alias Polianka.Topic.CommandLog
  alias Polianka.TopicLink.{Catalog, Hub}

  @moduletag :tmp_dir

  # files that name a topic and ask the owner
  @routed %{
    "lib/polianka/commands/native.ex" => "Owner.route(",
    "lib/polianka/topic/command_log.ex" => "Owner.lookup("
  }

  # files that name an edge or a session's edge, never a topic's owner
  @edge_scoped %{
    "lib/polianka/commands/edge.ex" => "the door itself: takes the edge it is told",
    "lib/polianka/edge_link/hub.ex" => "the edge server picker Owner.route calls for a live topic",
    "lib/polianka/topic_link/owner.ex" => "the router",
    "lib/polianka/tools/hub/edge_io.ex" => "commands to a host's edge and session homes: edges, not topics",
    "lib/polianka/topic/create.ex" => "_topic_create picks the edge a new topic is created on",
    "lib/polianka/topic/idle.ex" =>
      "holds the server while its native edge link is up; a node's replica needs no holder",
    "lib/polianka_web/actions/broker_remote.ex" => "broker commands to the edge of a session",
    "lib/polianka_web/blob_controller.ex" => "blob fetch from the edge that holds the session's file"
  }

  @pattern ~r/EdgeLink\.Hub\b|Commands\.Edge\b|EdgeLink\.\{[^}]*\bHub\b|Commands\.\{[^}]*\bEdge\b/

  @doc false
  def callers(root \\ File.cwd!()) do
    for f <- Path.wildcard(Path.join(root, "lib/**/*.ex")), File.read!(f) =~ @pattern, do: Path.relative_to(f, root)
  end

  @doc false
  def unclassified(files), do: Enum.reject(files, &(Map.has_key?(@routed, &1) or Map.has_key?(@edge_scoped, &1)))

  test "every caller of the edge routing functions is classified" do
    assert unclassified(callers()) == [],
           "a new caller of EdgeLink.Hub or Commands.Edge: route it through Polianka.TopicLink.Owner or list it as edge-scoped"
  end

  test "the scan sees a caller that is not in the lists (mutation check)" do
    assert unclassified(["lib/polianka/new_sender.ex" | callers()]) == ["lib/polianka/new_sender.ex"]
  end

  test "each routed file asks the owner" do
    for {f, call} <- @routed, do: assert(File.read!(f) =~ call, "#{f} must call #{call}")
  end

  test "each classified file still exists and still matches" do
    files = callers()

    for f <- Map.keys(@routed) ++ Map.keys(@edge_scoped),
        do: assert(f in files, "#{f} no longer calls the edge routing")
  end

  # ------------------------------------------------------------ behaviour

  defmodule FakeCore do
    @moduledoc false
    def calls, do: :persistent_term.get({__MODULE__, :calls}, 0)
    def reset, do: :persistent_term.put({__MODULE__, :calls}, 0)
    def command(_edge, _id, _frame, _ttl), do: bump({:ok, "pending"})
    def command_status(_id), do: %{"status" => "applied", "result" => %{"via" => "edge"}}

    defp bump(r),
      do:
        (
          :persistent_term.put({__MODULE__, :calls}, calls() + 1)
          r
        )
  end

  setup %{tmp_dir: dir} do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    store = :"contract_store_#{System.unique_integer([:positive])}"

    start_supervised!(
      {EventStore, path: Path.join(dir, "c.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off},
      id: store
    )

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    hub = :"contract_hub_#{System.unique_integer([:positive])}"
    start_supervised!({Hub, name: hub, store: store}, id: hub)
    FakeCore.reset()
    Polianka.Config.put_test(:test_edge_core, FakeCore)
    Polianka.Config.put_test(:test_topic_link_owner, enabled: true, store: store, hub: hub)

    on_exit(fn ->
      Polianka.Config.delete_test(:test_edge_core)
      Polianka.Config.delete_test(:test_topic_link_owner)
    end)

    {:ok, store: store, hub: hub}
  end

  defp frame(topic), do: %{"op" => "send", "topic" => topic, "args" => %{}}

  defp hello(topic),
    do: %{
      "proto" => 1,
      "mode" => "normal",
      "topic" => topic,
      "home" => "m1",
      "node_epoch" => 1,
      "window_epoch" => 1,
      "schema_version" => 1,
      "head_seq" => 0,
      "acked_seq" => 0,
      "release" => "r"
    }

  test "a live topic goes to the edge queue", _c do
    assert {:ok, %{"via" => "edge"}} = Native.command("e1", "c1", frame("t1"), 2_000)
    assert FakeCore.calls() == 1
  end

  test "a topic node's command goes through the hub inbox and never touches the edge queue", c do
    :ok = Catalog.put(c.store, "t1", Catalog.moved_row("m1", 1, "slug", "/work"))
    assert {:ok, _} = Hub.register(c.hub, "t1", self(), hello("t1"))
    task = Task.async(fn -> Native.command("e1", "c2", frame("t1"), 5_000) end)

    assert_receive {:topic_push, %{"t" => "cmds", "cmds" => [%{"id" => "topic:c2", "cmd" => %{"op" => "send"}}]}}, 2_000
    Hub.cmd_result(c.hub, "t1", self(), "topic:c2", {"delivered", %{"via" => "node"}})

    assert {:ok, %{"via" => "node"}} = Task.await(task, 5_000)
    assert FakeCore.calls() == 0
  end

  test "a failed node command is an error with the node's text", c do
    :ok = Catalog.put(c.store, "t1", Catalog.moved_row("m1", 1, "slug", "/work"))
    assert {:ok, _} = Hub.register(c.hub, "t1", self(), hello("t1"))
    task = Task.async(fn -> Native.command("e1", "c3", frame("t1"), 5_000) end)
    assert_receive {:topic_push, %{"t" => "cmds"}}, 2_000
    Hub.cmd_result(c.hub, "t1", self(), "topic:c3", {"failed", "boom"})
    assert {:error, "boom"} = Task.await(task, 5_000)
  end

  test "an unreachable node fails with where the topic lives, with no fallback to the edge", c do
    :ok = Catalog.put(c.store, "t1", Catalog.moved_row("m1", 1, "slug", "/work"))
    assert {:error, text} = Native.command("e1", "c4", frame("t1"), 2_000)
    assert text =~ "t1 lives on m1"
    assert FakeCore.calls() == 0
  end

  test "the banner flag follows the owner: a node topic is online only while linked", c do
    :ok = Catalog.put(c.store, "t1", Catalog.moved_row("m1", 1, "slug", "/work"))
    refute CommandLog.native_up?("e1", "t1")
    assert {:ok, _} = Hub.register(c.hub, "t1", self(), hello("t1"))
    assert CommandLog.native_up?("e1", "t1")
  end
end
