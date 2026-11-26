defmodule Polianka.Core.ToolHandler.ProjectRootsTest do
  # global :test_edge_core app env: not async
  use ExUnit.Case, async: false
  alias Polianka.Core.ToolHandler
  alias Polianka.EdgeLink.Core
  alias Polianka.EventStore
  alias Polianka.Projection.Db

  @moduletag :tmp_dir
  @topic "tp_roots"
  @root "s_root"

  setup %{tmp_dir: dir} do
    {:ok, store} = EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil, lock_wait: 2_000)
    core = :"edge_core_#{System.unique_integer([:positive])}"
    {:ok, _} = Core.start_link(name: core, store: store)
    Application.put_env(:polianka, :test_edge_core, core)
    on_exit(fn -> Application.delete_env(:polianka, :test_edge_core) end)
    at = "2024-11-20T00:00:00Z"
    folder = Path.join(dir, "repo")
    File.mkdir_p!(folder)
    roots = [%{"path" => folder, "by" => "human", "at" => at}]
    hello = %{"id" => "hello", "seq" => 0, "rowid" => 0, "type" => "topic.hello", "topic" => @topic, "ts" => at, "received_at" => at,
              "payload" => %{"topic" => %{"id" => @topic, "name" => "roots", "root_session" => @root, "host" => "ws1", "folder" => folder,
                                          "settings" => %{"project_roots" => roots}}}}
    {:ok, h} = ToolHandler.start_link(name: nil, store: store, topic: @topic, projection: Polianka.Projection.apply(Polianka.Projection.new(), hello))
    me = self()
    pid = spawn(fn -> fwd(me) end)
    {:ok, _} = Core.register("ws1", pid, core)
    %{h: h, folder: folder, store: store}
  end

  defp fwd(me) do
    receive do
      {:edge_push, f} -> for g <- (case f do %{"t" => "cmds", "items" => is} -> Enum.map(is, &Map.put(&1, "t", "cmd")); g -> [g] end), do: send(me, {:pushed, g}); fwd(me)
      _ -> fwd(me)
    end
  end

  defp req(n), do: "01JD5Z8K7Q" <> String.pad_leading(Integer.to_string(n), 16, "0")
  defp sid(n), do: "s_" <> String.downcase(req(n))

  defp call(h, n, tool, args, from) do
    ToolHandler.handle(%{"t" => "tool_req", "req_id" => req(n), "tool" => tool, "args" => args, "session_id" => from, "cwd" => "/w", "edge" => "ws1"}, server: h)
  end

  defp text(r), do: r["text"] || get_in(r, ["result", "text"]) || inspect(r)

  defp spawn_kid(h, n) do
    assert call(h, n, "hub_spawn", %{"task" => "x", "name" => "kid"}, @root)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    sid(n)
  end

  defp inject(h, type, payload, node) do
    at = "2024-11-21T00:00:00Z"
    ev = %{"id" => "ev_#{System.unique_integer([:positive])}", "seq" => 1, "type" => type, "topic" => @topic, "node" => node, "ts" => at, "received_at" => at, "payload" => payload}
    send(h, {:appended, @topic, [ev]})
    _ = ToolHandler.projection(h)
  end

  defp events(store), do: elem(EventStore.read(store, @topic, 0, 100_000), 1)

  test "a write request inside an approved root is allowed at once, card-less, by auto (project root)", %{h: h, store: store} do
    kid = spawn_kid(h, 1)
    r = call(h, 2, "hub_access_request", %{"add" => %{"write" => ["src/**"], "commit" => true}, "why" => "the fix needs edits"}, kid)
    assert r["ok"], inspect(r)
    assert text(r) =~ "Allowed at once"
    id = "a_" <> String.downcase(req(2))
    assert_receive {:pushed, %{"cmd" => %{"op" => "answer_ask", "ask" => ^id, "option" => "allow", "args" => %{"actor" => "auto (project root)"} = args}}}
    # the edge routes the allow to its access handler only with the ask record (proposed access)
    assert args["via"] == "project_root"
    assert args["ask_record"]["id"] == id and args["ask_record"]["irreversible_class"] == "access"
    assert args["ask_record"]["access"]["op"] == "request" and "src/**" in args["ask_record"]["access"]["proposed"]["write"]
    refute Map.has_key?(r["details"] || %{}, "ask_record")
    ev = Enum.find(events(store), &(&1["type"] == "approval.delegated"))
    assert ev["payload"]["by"] == "auto (project root)"
    assert ev["payload"]["ask"] == id
  end

  test "outside the root, network and data areas stay Lili's card", %{h: h} do
    kid = spawn_kid(h, 1)
    assert text(call(h, 2, "hub_access_request", %{"write" => ["/etc/**"], "why" => "w"}, kid)) =~ "is with Lili"
    assert text(call(h, 3, "hub_access_request", %{"write" => ["src/**"], "network" => "on", "why" => "w"}, kid)) =~ "is with Lili"
    refute_receive {:pushed, %{"cmd" => %{"op" => "answer_ask"}}}, 50
  end

  test "hub_approve answers a routine start card inside the roots without a delegation; irreversible stays Lili's", %{h: h, folder: folder} do
    kid = spawn_kid(h, 1)
    start = fn id, prop ->
      inject(h, "ask.created", %{"id" => id, "node" => kid, "session" => kid, "irreversible_class" => "access", "status" => "open",
                                 "access" => %{"op" => "start", "session" => kid, "proposed" => prop},
                                 "options" => [%{"id" => "start"}, %{"id" => "cancel"}], "takeaway" => "start?"}, kid)
    end
    start.("ask_s", %{"write" => [folder <> "/**"], "network" => "off"})
    r = call(h, 2, "hub_approve", %{"ask" => "ask_s", "option" => "start"}, @root)
    assert r["ok"], inspect(r)
    assert text(r) =~ "inside the approved project roots"
    assert_receive {:pushed, %{"cmd" => %{"op" => "answer_ask", "ask" => "ask_s", "option" => "start"}}}
    start.("ask_n", %{"write" => [folder <> "/**"], "network" => "on"})
    r = call(h, 3, "hub_approve", %{"ask" => "ask_n", "option" => "start"}, @root)
    refute r["ok"]
    assert text(r) =~ "outside the project roots"
    inject(h, "ask.created", %{"id" => "ask_u", "node" => kid, "session" => kid, "irreversible_class" => "upload", "gate" => %{"fingerprint" => "f"}}, kid)
    r = call(h, 4, "hub_approve", %{"ask" => "ask_u", "option" => "approve"}, @root)
    refute r["ok"]
    assert text(r) =~ "no delegation is active"
    assert Db.get(ToolHandler.projection(h), "asks", "ask_u")
  end

  test "a build spawn writing inside the root launches at once (no Start card)", %{h: h} do
    r = call(h, 1, "hub_spawn", %{"task" => "fix the crate", "name" => "wake", "mode" => "build",
                                    "access" => %{"write" => ["crates/**", "tests/**"], "commit" => true}}, @root)
    assert r["ok"], inspect(r)
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    refute Enum.any?(Map.values(ToolHandler.projection(h).tables["asks"] || %{}), &(&1["status"] == "open"))
  end

  test "with commit, the root's .git is inside: a request for it is allowed at once", %{h: h, folder: folder} do
    kid = spawn_kid(h, 1)
    r = call(h, 2, "hub_access_request", %{"add" => %{"write" => [folder <> "/.git/**"], "commit" => true}, "why" => "commit"}, kid)
    assert text(r) =~ "Allowed at once", inspect(r)
  end

  test "a card the manager approves is no longer open for Lili", %{h: h, folder: folder, store: store} do
    kid = spawn_kid(h, 1)
    inject(h, "ask.created", %{"id" => "ask_m", "node" => kid, "session" => kid, "irreversible_class" => "access", "status" => "open",
                               "access" => %{"op" => "start", "session" => kid, "proposed" => %{"write" => [folder <> "/**"], "network" => "off"}},
                               "options" => [%{"id" => "start"}, %{"id" => "cancel"}], "takeaway" => "start?"}, kid)
    r = call(h, 2, "hub_approve", %{"ask" => "ask_m", "option" => "start"}, @root)
    assert r["ok"], inspect(r)
    d = Enum.filter(events(store), &(&1["type"] == "approval.delegated"))
    assert [_] = d
    send(h, {:appended, @topic, d})
    assert Db.get(ToolHandler.projection(h), "asks", "ask_m")["status"] == "answered"
  end
end
