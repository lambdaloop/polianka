defmodule Polianka.TopicNode.OpenStatesTest do
  # pjcode opening a topic on its topic node in every state the Quint model covers
  # (quint/topic_open.qnt, notes and the scenario -> test map in quint/topic_open.md): one test per state row.
  use ExUnit.Case, async: false
  alias Polianka.CLI.Open
  alias Polianka.TopicNode.OpenApi

  @id "t_01M7XDFDD2KVA2AVE6Y65G7JGF"

  # the node's backend with its runtime's rows and the topic name lookup the test sets (a closed topic's node at boot:
  # the manager row is paused, the topics table is still restoring so the name lookup times out)
  defmodule NodeApi do
    alias Polianka.TopicNode.{Boot, OpenApi}
    def sessions, do: :persistent_term.get({__MODULE__, :rows})

    def handle(c) do
      send(:persistent_term.get({__MODULE__, :test}), {:handle, c})
      %{"accepted" => true}
    end

    def info(_), do: %{home: "/h", run: "/r", jsid: "session_1"}
    def create(name, kw), do: OpenApi.create(name, Keyword.put(kw, :sessions_fun, &sessions/0))
    def topic_name(_), do: nil
    def moved(_, _), do: :none
    def own_topic, do: Boot.config()[:id]
  end

  # the hub's backend (no own topic): it matches by folder and name, and a name may not be readable yet
  defmodule HubApi do
    def sessions, do: :persistent_term.get({__MODULE__, :rows})
    def handle(_), do: %{"accepted" => true}
    def info(_), do: %{home: "/h", run: "/r", jsid: "session_1"}
    def name_state(tid), do: Map.get(:persistent_term.get({__MODULE__, :names}), tid, :none)
    def moved(_, _), do: :none

    def create(name, _kw) do
      send(:persistent_term.get({NodeApi, :test}), {:create, name})
      {:error, "create spy"}
    end
  end

  setup do
    old = Application.get_env(:polianka, :topic_node)
    Application.put_env(:polianka, :topic_node, id: @id, edge: "ws1")
    :persistent_term.put({NodeApi, :test}, self())

    on_exit(fn ->
      if old, do: Application.put_env(:polianka, :topic_node, old), else: Application.delete_env(:polianka, :topic_node)
    end)

    :ok
  end

  defp mgr(over \\ %{}) do
    Map.merge(
      %{
        "id" => "s_mgr",
        "topic" => @id,
        "slug" => "jcode",
        "role" => "manager",
        "status" => "paused",
        "cwd" => "/w/jcode"
      },
      over
    )
  end

  defp rows(r), do: :persistent_term.put({NodeApi, :rows}, r)

  # the live bug of 2026-12-08 03:35Z: the topic was closed (manager paused), renamed to polianka after its manager
  # took the slug jcode; at node boot the name lookup timed out, find matched nothing and create refused
  test "a closed, renamed topic opens on its node while its tables are still loading" do
    rows([mgr()])
    assert {:ok, r} = Open.resolve("polianka", "/w/jcode", api: NodeApi, wait_ms: 0)
    assert r.topic == @id and r.manager == "s_mgr" and r.created == false
    assert_received {:handle, %{"op" => "resume", "session" => "s_mgr"}}
  end

  test "the node's backend names its own topic" do
    assert OpenApi.own_topic() == @id
  end

  # ---- node side (OWN_TOPIC): the node resolves its own id, whatever name, folder or table state

  test "ready: a running manager attaches without a resume" do
    rows([mgr(%{"status" => "idle"})])
    assert {:ok, %{manager: "s_mgr", created: false}} = Open.resolve("polianka", "/w/jcode", api: NodeApi, wait_ms: 0)
    refute_received {:handle, %{"op" => "resume"}}
  end

  test "open by name from another folder still opens the node's own topic" do
    rows([mgr(%{"status" => "idle"})])
    assert {:ok, %{topic: @id}} = Open.resolve("jcode", "/elsewhere", api: NodeApi, wait_ms: 0)
    assert {:ok, %{topic: @id}} = Open.resolve(nil, "/elsewhere", api: NodeApi, wait_ms: 0)
  end

  test "a manager and a root row of the topic: the manager is the one opened" do
    rows([mgr(%{"id" => "s_root", "role" => "root", "status" => "idle"}), mgr(%{"status" => "idle"})])
    assert {:ok, %{manager: "s_mgr"}} = Open.resolve("polianka", "/w/jcode", api: NodeApi, wait_ms: 0)
  end

  for status <- ~w(complete killed released) do
    test "manager #{status}: an actionable answer, never a create error or a second topic" do
      rows([mgr(%{"status" => unquote(status)})])
      assert {:error, e} = Open.resolve("polianka", "/w/jcode", api: NodeApi, wait_ms: 0)
      assert e =~ "has ended" and e =~ unquote(status) and e =~ "new name"
      refute e =~ "creating topic"
    end
  end

  test "two opens racing on a fresh node: the second finds the first's manager and attaches (CREATE_SERIAL)" do
    rows([mgr(%{"status" => "starting"})])
    assert {:ok, %{topic: @id, manager: "s_mgr", existing: true}} = NodeApi.create("polianka", [])
  end

  test "the topic's name falls back to its registry slug while its tables are not loaded" do
    dir = Path.join(System.tmp_dir!(), "pe-ostates-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    Polianka.TopicNode.Registry.put(dir, @id, %{"slug" => "polianka", "home" => "ws1", "cwd" => "/w/jcode"})
    Application.put_env(:polianka, :topic_node, id: @id, edge: "ws1", topics_dir: dir)
    assert Open.name_state(@id, 0) == :none
    assert OpenApi.topic_name(@id) == "polianka"
    assert OpenApi.topic_name("t_other") == nil
  end

  # ---- hub side (NAME_WAIT): a busy name lookup is a retry, never "no such topic"

  defp hub(r, names) do
    :persistent_term.put({HubApi, :rows}, r)
    :persistent_term.put({HubApi, :names}, names)
  end

  test "hub, tables loading: the open is told to retry and nothing is created" do
    hub([mgr()], %{@id => :busy})
    assert {:retry, e} = Open.resolve("polianka", "/w/jcode", api: HubApi, wait_ms: 0)
    assert e =~ "still loading"
    refute_received {:create, _}
    assert Polianka.CLI.format({:retry, "polianka: " <> e}) =~ ~r/^error 75\n/
  end

  test "hub, renamed topic with its tables ready: found by its new name" do
    hub([mgr(%{"status" => "idle"})], %{@id => {:ok, "Polianka"}})
    assert {:ok, %{topic: @id}} = Open.resolve("polianka", "/w/jcode", api: HubApi, wait_ms: 0)
  end

  test "hub, no topic in the folder: a new name is created" do
    hub([mgr(%{"cwd" => "/w/other"})], %{})
    assert {:error, "creating topic fresh: create spy"} = Open.resolve("fresh", "/w/jcode", api: HubApi, wait_ms: 0)
    assert_received {:create, "fresh"}
  end

  test "hub, several topics in one folder and no name: asked to name one" do
    hub(
      [mgr(%{"status" => "idle"}), mgr(%{"id" => "s2", "topic" => "t_two", "slug" => "two", "status" => "idle"})],
      %{}
    )

    assert {:error, e} = Open.resolve(nil, "/w/jcode", api: HubApi, wait_ms: 0)
    assert e =~ "several topics"
  end

  test "hub, several topics in one folder: the named one opens, the other's name is not taken again" do
    hub(
      [mgr(%{"status" => "idle"}), mgr(%{"id" => "s2", "topic" => "t_two", "slug" => "two", "status" => "idle"})],
      %{}
    )

    assert {:ok, %{topic: "t_two"}} = Open.resolve("two", "/w/jcode", api: HubApi, wait_ms: 0)
    assert {:ok, %{topic: @id}} = Open.resolve("jcode", "/w/jcode", api: HubApi, wait_ms: 0)
    refute_received {:create, _}
  end
end
