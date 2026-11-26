defmodule PoliankaWeb.TopicSettingsRootsE2ETest do
  @moduledoc """
  Project roots saved from the topic settings page, end to end through the real components:
  TopicSettingsLive form submit -> the `topic_settings` command (the map `PoliankaWeb.Actions`
  sends) -> the real edge `Runtime` (validates, stores, records the edge projection, publishes
  `topic.settings_changed`) -> the published event applied by a real core `ToolHandler` ->
  `hub_access_request` inside the root is then allowed at once. Only the core->edge command
  transport (Topic.command / EdgeLink) is bridged by `Bridge`.
  """
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  alias Polianka.Core.ToolHandler
  alias Polianka.EdgeLink.Core
  alias Polianka.Edge.Runtime
  alias Polianka.EventStore

  @endpoint PoliankaWeb.Endpoint
  @topic "tp_rootse2e"
  @root "s_root"
  @moduletag :tmp_dir

  defmodule Bridge do
    @moduledoc false
    defp cfg, do: :persistent_term.get({__MODULE__, :cfg})

    # PoliankaWeb.Actions.set_project_roots: validate, then the topic_settings command, here delivered to the edge runtime
    def set_project_roots(tid, list, opts) do
      bad = Enum.find(list, &(not (is_map(&1) and match?({:ok, _}, Polianka.ProjectRoots.validate(&1["path"])))))
      if bad do
        {:error, {:bad_arg, "project_roots"}}
      else
        c = %{"op" => "topic_settings", "topic" => tid, "args" => %{"patch" => %{"project_roots" => list}},
              "actor" => "human", "via" => "web", "idem_key" => opts[:idem]}
        r = Runtime.handle(cfg().rt, c)
        send(cfg().test, {:edge_reply, r})
        {:ok, "c1"}
      end
    end

    # the page reads the topic row: its settings are what the edge stored
    def topic_settings_row(tid) do
      s = :persistent_term.get({__MODULE__, :settings}, %{})
      {:ok, %{"id" => tid, "name" => "roots", "presence" => "away", "archived" => 0, "settings" => s}}
    end

    def table(_, "grants"), do: {:ok, []}
  end

  setup_all do
    unless Process.whereis(PoliankaWeb.Endpoint) do
      Application.put_env(:polianka, PoliankaWeb.Endpoint,
        Keyword.merge(Application.get_env(:polianka, PoliankaWeb.Endpoint, []), secret_key_base: String.duplicate("k", 64), server: false))
      {:ok, pid} = PoliankaWeb.Endpoint.start_link()
      Process.unlink(pid)
      on_exit(fn -> if Process.alive?(pid), do: Supervisor.stop(pid) end)
    end
    :ok
  end

  setup %{tmp_dir: dir} do
    for {name, spec} <- [{Polianka.Tasks, {Task.Supervisor, name: Polianka.Tasks}}], Process.whereis(name) == nil,
        do: start_supervised!(spec)
    old = Application.get_env(:polianka, :data_dir)
    Application.put_env(:polianka, :data_dir, Path.join(dir, "data"))
    Application.put_env(:polianka, :test_web_read, Bridge)
    Application.put_env(:polianka, :test_web_actions, Bridge)
    on_exit(fn ->
      if old, do: Application.put_env(:polianka, :data_dir, old), else: Application.delete_env(:polianka, :data_dir)
      Application.delete_env(:polianka, :test_web_read)
      Application.delete_env(:polianka, :test_web_actions)
      Application.delete_env(:polianka, :test_edge_core)
      :persistent_term.erase({Bridge, :settings})
    end)

    # core: event store, tool handler for a topic with no roots yet
    {:ok, store} = EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil, lock_wait: 2_000)
    core = :"edge_core_#{System.unique_integer([:positive])}"
    {:ok, _} = Core.start_link(name: core, store: store)
    Application.put_env(:polianka, :test_edge_core, core)
    at = "2024-11-20T00:00:00Z"
    folder = Path.join(dir, "repo")
    File.mkdir_p!(folder)
    hello = %{"id" => "hello", "seq" => 0, "rowid" => 0, "type" => "topic.hello", "topic" => @topic, "ts" => at, "received_at" => at,
              "payload" => %{"topic" => %{"id" => @topic, "name" => "roots", "root_session" => @root, "host" => "ws1", "folder" => folder, "settings" => %{}}}}
    {:ok, h} = ToolHandler.start_link(name: nil, store: store, topic: @topic, projection: Polianka.Projection.apply(Polianka.Projection.new(), hello))
    me = self()
    fwd = spawn(fn -> fwd(me) end)
    {:ok, _} = Core.register("ws1", fwd, core)

    # edge: the real runtime, its publish captured
    rt = :"rt#{System.unique_integer([:positive])}"
    start_supervised!({Runtime, [name: rt, root: Path.join(dir, "edge"), edge: "ws1", session: __MODULE__,
                                 start: fn _ -> {:ok, self()} end, stop: fn _ -> :ok end,
                                 publish: fn sid, topic, ev -> send(me, {:pub, sid, topic, ev}) end]}, id: rt)
    :persistent_term.put({Bridge, :cfg}, %{rt: rt, test: me})
    %{h: h, folder: folder, conn: build_conn()}
  end

  defp fwd(me) do
    receive do
      {:edge_push, f} -> for g <- (case f do %{"t" => "cmds", "items" => is} -> Enum.map(is, &Map.put(&1, "t", "cmd")); g -> [g] end), do: send(me, {:pushed, g}); fwd(me)
      _ -> fwd(me)
    end
  end

  defp req(n), do: "01JD5Z8K7Q" <> String.pad_leading(Integer.to_string(n), 16, "0")
  defp sid(n), do: "s_" <> String.downcase(req(n))
  defp call(h, n, tool, args, from),
    do: ToolHandler.handle(%{"t" => "tool_req", "req_id" => req(n), "tool" => tool, "args" => args, "session_id" => from, "cwd" => "/w", "edge" => "ws1"}, server: h)
  defp text(r), do: r["text"] || get_in(r, ["result", "text"]) || inspect(r)

  test "a root approved on the settings page is stored and then auto-approves a write request inside it", %{h: h, folder: folder, conn: conn} do
    assert call(h, 1, "hub_spawn", %{"task" => "x", "name" => "kid"}, @root)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    kid = sid(1)

    # before: no roots, so the request is Lili's card
    assert text(call(h, 2, "hub_access_request", %{"write" => [folder <> "/src/**"], "why" => "w"}, kid)) =~ "is with Lili"

    {:ok, v, html} = live_isolated(conn, PoliankaWeb.TopicSettingsLive, session: %{"tid" => @topic})
    refute html =~ ~s(class="small root-row">#{folder})

    # an invalid root is refused by the page, nothing reaches the edge
    assert v |> element("#roots-form") |> render_submit(%{"path" => "/tmp"}) =~ "too wide"
    refute_received {:edge_reply, _}

    v |> element("#roots-form") |> render_submit(%{"path" => "  " <> folder <> "  "})
    assert_receive {:edge_reply, %{"settings" => %{"project_roots" => [%{"path" => ^folder, "by" => "human"}]} = stored}}
    # the edge stored it and recorded its projection (edge-side readers: actions, worktrees)
    assert Polianka.ProjectRoots.for_topic(@topic) == [folder]
    assert_receive {:pub, _, @topic, %{"type" => "topic.settings_changed", "payload" => %{"patch" => patch}} = ev}
    assert patch == %{"project_roots" => stored["project_roots"]}

    # the page shows it once the row carries the stored settings
    :persistent_term.put({Bridge, :settings}, stored)
    assert render(v) =~ folder

    # core applies the edge's event; the next request inside the root is allowed at once
    at = "2024-11-21T00:00:00Z"
    send(h, {:appended, @topic, [Map.merge(%{"id" => "ev_set", "seq" => 1, "topic" => @topic, "ts" => at, "received_at" => at}, ev)]})
    _ = ToolHandler.projection(h)
    r = call(h, 3, "hub_access_request", %{"add" => %{"write" => ["src/**"], "commit" => true}, "why" => "the fix needs edits"}, kid)
    assert r["ok"], inspect(r)
    assert text(r) =~ "Allowed at once"
    id = "a_" <> String.downcase(req(3))
    assert_receive {:pushed, %{"cmd" => %{"op" => "answer_ask", "ask" => ^id, "option" => "allow", "args" => %{"actor" => "auto (project root)"}}}}
    # outside the root it stays Lili's
    assert text(call(h, 4, "hub_access_request", %{"write" => ["/etc/**"], "why" => "w"}, kid)) =~ "is with Lili"
  end

  # Runtime session module (no sessions are started here)
  def info(_), do: %{status: :idle}
end
