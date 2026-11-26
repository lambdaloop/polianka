defmodule Polianka.Core.ToolHandler.LifecycleTest do
  # global :test_edge_core app env: not async
  use ExUnit.Case, async: false
  alias Polianka.Core.ToolHandler
  alias Polianka.EdgeLink.Core
  alias Polianka.EventStore

  @moduletag :tmp_dir
  @topic "tp_life"
  @root "s_root"

  setup %{tmp_dir: dir} do
    {:ok, store} = EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil, lock_wait: 2_000)
    core = :"edge_core_#{System.unique_integer([:positive])}"
    {:ok, _} = Core.start_link(name: core, store: store)
    Application.put_env(:polianka, :test_edge_core, core)
    # the fake edge never answers a resume: don't wait the 40 s host-answer window (as hub_send_test does)
    Application.put_env(:polianka, :resume_ack_ms, 300)
    on_exit(fn ->
      Application.delete_env(:polianka, :test_edge_core)
      Application.delete_env(:polianka, :resume_ack_ms)
    end)
    at = "2024-11-20T00:00:00Z"
    hello = %{"id" => "hello", "seq" => 0, "rowid" => 0, "type" => "topic.hello", "topic" => @topic, "ts" => at, "received_at" => at,
              "payload" => %{"topic" => %{"id" => @topic, "name" => "send", "root_session" => @root, "host" => "h", "folder" => "/w", "settings" => %{}}}}
    {:ok, h} = ToolHandler.start_link(name: nil, store: store, topic: @topic, projection: Polianka.Projection.apply(Polianka.Projection.new(), hello))
    me = self()
    pid = spawn(fn -> fwd(me) end)
    {:ok, _} = Core.register("ws1", pid, core)
    %{h: h}
  end

  defp fwd(me) do
    receive do
      {:edge_push, f} -> for g <- (case f do %{"t" => "cmds", "items" => is} -> Enum.map(is, &Map.put(&1, "t", "cmd")); g -> [g] end), do: send(me, {:pushed, g}); fwd(me)
      _ -> fwd(me)
    end
  end

  defp req(n), do: "01JD5Z8K7Q" <> String.pad_leading(Integer.to_string(n), 16, "0")

  defp call(h, n, tool, args, from, extra \\ %{}) do
    f = Map.merge(%{"t" => "tool_req", "req_id" => req(n), "tool" => tool, "args" => args, "session_id" => from, "cwd" => "/w", "edge" => "ws1"}, extra)
    ToolHandler.handle(f, server: h)
  end

  defp text(r), do: r["text"] || get_in(r, ["result", "text"]) || inspect(r)

  defp inject(h, type, payload, node) do
    at = "2024-11-21T00:00:00Z"
    ev = %{"id" => "ev_#{System.unique_integer([:positive])}", "seq" => 1, "type" => type, "topic" => @topic, "node" => node, "ts" => at, "received_at" => at, "payload" => payload}
    send(h, {:appended, @topic, [ev]})
    _ = ToolHandler.projection(h)
  end

  defp status(h, sid), do: Polianka.Projection.Db.get(ToolHandler.projection(h), "sessions", sid)["status"]

  defp child(h) do
    assert call(h, 1, "hub_spawn", %{"task" => "x", "name" => "kid"}, @root)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    "s_" <> String.downcase(req(1))
  end


  @human %{"actor" => "human"}

  test "hub_kill stops a descendant through its edge and records it", %{h: h} do
    kid = child(h)
    r = call(h, 2, "hub_kill", %{"id" => "kid"}, @root)
    assert r["ok"], inspect(r)
    assert text(r) =~ "Stopped kid."
    assert_receive {:pushed, %{"t" => "cmd", "cmd" => %{"op" => "kill", "session" => ^kid, "quiet" => true}}}
    assert status(h, kid) in ["stopped", "killed"]
    r2 = call(h, 3, "hub_kill", %{"id" => "kid"}, @root)
    refute r2["ok"]
    assert text(r2) =~ "already_stopped"
  end

  test "hub_kill withdraws the killed session's open access card (G29)", %{h: h} do
    kid = child(h)
    inject(h, "ask.created", %{"id" => "a_acc", "session" => @root, "node" => @root, "kind" => "question", "takeaway" => "start kid?",
      "status" => "open", "irreversible_class" => "access", "access" => %{"op" => "start", "session" => kid}, "options" => []}, @root)
    assert call(h, 2, "hub_kill", %{"id" => "kid"}, @root)["ok"]
    assert Polianka.Projection.Db.get(ToolHandler.projection(h), "asks", "a_acc")["status"] == "cancelled"
  end

  test "hub_kill refuses a non-descendant and unknown targets", %{h: h} do
    kid = child(h)
    refute call(h, 2, "hub_kill", %{"id" => @root}, kid)["ok"]
    refute call(h, 3, "hub_kill", %{"id" => "ghost"}, @root)["ok"]
    refute_receive {:pushed, %{"cmd" => %{"op" => "kill"}}}, 100
  end

  test "hub_session complete needs Lili's words; then completes and reopens", %{h: h} do
    kid = child(h)
    r = call(h, 2, "hub_session", %{"op" => "complete", "name" => "kid"}, @root)
    refute r["ok"]
    assert text(r) =~ "only Lili marks sessions complete"
    r = call(h, 3, "hub_session", %{"op" => "complete", "name" => "kid", "outcome" => "shipped"}, @root,
             %{"last_human" => %{"text" => "ok mark it done", "at" => "2024-11-20T00:00:01Z"}})
    assert r["ok"], inspect(r)
    assert text(r) =~ "✔ kid marked complete: shipped"
    assert_receive {:pushed, %{"cmd" => %{"op" => "complete_session", "session" => ^kid, "quiet" => true}}}
    assert status(h, kid) == "complete"
    assert text(call(h, 4, "hub_kill", %{"id" => "kid"}, @root)) =~ "already_complete"
    r = call(h, 5, "hub_session", %{"op" => "reopen", "name" => "kid"}, @root, @human)
    assert r["ok"], inspect(r)
    assert text(r) =~ "kid reopened"
    assert status(h, kid) != "complete"
    # C46: the stopped process is relaunched (edge resume) before the follow-up
    assert_receive {:pushed, %{"cmd" => %{"op" => "resume", "session" => ^kid, "reason" => "reopened"}}}
  end

  defp complete!(h, kid, n) do
    r = call(h, n, "hub_session", %{"op" => "complete", "name" => "kid"}, @root,
             %{"last_human" => %{"text" => "ok mark it done", "at" => "2024-11-20T00:00:01Z"}})
    assert r["ok"], inspect(r)
    assert status(h, kid) == "complete"
  end

  test "hub_send to a complete session reopens it and runs the message (Lili 11-24)", %{h: h} do
    kid = child(h)
    complete!(h, kid, 2)
    r = call(h, 3, "hub_send", %{"to" => "kid", "text" => "one more thing"}, @root)
    assert r["ok"], inspect(r)
    assert status(h, kid) != "complete"
    assert_receive {:pushed, %{"cmd" => %{"op" => "resume", "session" => ^kid, "reason" => "reopened"}}}
    assert_receive {:pushed, %{"cmd" => %{"op" => "rpc", "session" => ^kid, "rpc" => %{"message" => m}}}}
    assert m =~ "one more thing"
  end

  test "an empty hub_send (no message) leaves a complete session complete", %{h: h} do
    kid = child(h)
    complete!(h, kid, 2)
    refute call(h, 3, "hub_send", %{"to" => "kid", "text" => ""}, @root)["ok"]
    assert status(h, kid) == "complete"
    refute_receive {:pushed, %{"cmd" => %{"op" => "resume", "session" => ^kid}}}, 100
  end

  test "complete gate compares epoch-ms timestamps numerically", %{h: h} do
    child(h)
    r = call(h, 2, "hub_session", %{"op" => "complete", "name" => "kid"}, @root,
             %{"last_human" => %{"text" => "mark stuff done", "at" => 10_000}, "last_settled_at" => 9_999})
    assert r["ok"], inspect(r)
  end

  test "hub_session archive is manager only and validates op", %{h: h} do
    kid = child(h)
    refute call(h, 2, "hub_session", %{"op" => "archive", "name" => "kid"}, kid, @human)["ok"]
    refute call(h, 3, "hub_session", %{"op" => "explode", "name" => "kid"}, @root, @human)["ok"]
    r = call(h, 4, "hub_session", %{"op" => "archive", "name" => "kid"}, @root, @human)
    assert r["ok"], inspect(r)
    assert text(r) =~ "kid archived."
    assert Polianka.Projection.Db.get(ToolHandler.projection(h), "sessions", kid)["archived_at"]
  end

  test "hub_handoff requires the note headings", %{h: h} do
    r = call(h, 2, "hub_handoff", %{"note" => "## Takeaway\nx"}, @root)
    refute r["ok"]
    assert text(r) =~ "## State"
    note = "## Takeaway\nall good\n## State\ns\n## Next steps\nn\n## Open loops\nnone"
    r = call(h, 3, "hub_handoff", %{"note" => note}, @root)
    assert r["ok"], inspect(r)
    assert text(r) =~ "Handoff note kept."
  end

  test "hub_delegate only in Lili's turn; hub_approve answers an in-bounds card", %{h: h} do
    kid = child(h)
    args = %{"sessions" => ["kid"], "quote" => "let the manager handle kid's uploads", "hours" => 2}
    assert text(call(h, 2, "hub_delegate", args, @root)) =~ "only created in a turn Lili started"
    r = call(h, 3, "hub_delegate", args, @root, @human)
    assert r["ok"], inspect(r)
    assert text(r) =~ "Delegation D"
    gate = %{"fingerprint" => "fp1", "classes" => ["upload"], "hosts" => ["example.org"], "allows" => "upload to example.org"}
    inject(h, "ask.created", %{"id" => "ask_g", "node" => kid, "session" => kid, "irreversible_class" => "upload", "gate" => gate,
                                "options" => [%{"id" => "approve"}, %{"id" => "reject"}], "takeaway" => "upload?"}, kid)
    # grant_ options are never delegated
    r = call(h, 4, "hub_approve", %{"ask" => "ask_g", "option" => "grant_always"}, @root)
    refute r["ok"]
    assert text(r) =~ "not delegated"
    r = call(h, 5, "hub_approve", %{"for" => "kid", "option" => "reject"}, @root)
    assert r["ok"], inspect(r)
    assert text(r) =~ "Declined"
    assert_receive {:pushed, %{"cmd" => %{"op" => "answer_ask", "ask" => "ask_g", "option" => "reject"}}}
  end

  test "hub_delegate refuses home, shallow, relative and too many extra_paths (delegation.ts:61-64)", %{h: h} do
    _kid = child(h)
    home = System.get_env("HOME")
    d = fn n, paths, quote -> text(call(h, n, "hub_delegate", %{"sessions" => ["kid"], "extra_paths" => paths, "quote" => quote}, @root, @human)) end
    for {p, n} <- Enum.with_index(["/", "/data", "/a/b", home, "rel/x/y", "/a/b/../c", "/a/b/*"], 2) do
      assert d.(n, [p], "use #{p}") =~ "must be an absolute folder at least 3 levels deep", p
    end
    many = for i <- 1..11, do: "/a/b/c#{i}"
    assert d.(20, many, Enum.join(many, " ")) =~ "up to 10 absolute folders"
    names = for i <- 1..21, do: "k#{i}"
    assert text(call(h, 21, "hub_delegate", %{"sessions" => names, "quote" => "x"}, @root, @human)) =~ "up to 20 session names"
    assert d.(22, ["/a/b/proj/"], "also /a/b/proj") =~ "Delegation D"
  end

  test "hub_approve without a delegation stays Lili's", %{h: h} do
    kid = child(h)
    inject(h, "ask.created", %{"id" => "ask_x", "node" => kid, "session" => kid, "irreversible_class" => "upload", "gate" => %{"fingerprint" => "f"}}, kid)
    r = call(h, 2, "hub_approve", %{"ask" => "ask_x", "option" => "reject"}, @root)
    refute r["ok"]
    assert text(r) =~ "no delegation is active"
    refute call(h, 3, "hub_approve", %{"ask" => "nope", "option" => "reject"}, @root)["ok"]
  end

  test "B30: scoped delegation accepts deletes inside the session's access globs; dynamic only when sandboxed", %{h: h} do
    kid = child(h)
    proj = ToolHandler.projection(h)
    assert Polianka.Projection.Db.get(proj, "sessions", kid)
    inject(h, "session.access_changed", %{"node" => kid, "access" => %{"write" => ["./out/**"]}}, kid)
    assert text(call(h, 2, "hub_delegate", %{"sessions" => ["kid"], "classes" => ["data_delete"], "quote" => "manager handles kid", "hours" => 2}, @root, @human)) =~ "Delegation D"
    mk = fn id, targets ->
      inject(h, "ask.created", %{"id" => id, "node" => kid, "session" => kid, "irreversible_class" => "data_delete",
        "gate" => %{"fingerprint" => "f" <> id, "classes" => ["data_delete"], "targets" => targets},
        "options" => [%{"id" => "approve"}, %{"id" => "reject"}], "takeaway" => "rm?"}, kid)
    end
    mk.("ask_a", ["/w/out/x.txt"])
    r = call(h, 3, "hub_approve", %{"ask" => "ask_a", "option" => "approve"}, @root)
    assert r["ok"], inspect(r)
    mk.("ask_b", ["/w/src/x.txt"])
    refute call(h, 4, "hub_approve", %{"ask" => "ask_b", "option" => "approve"}, @root)["ok"]
    mk.("ask_c", ["(unknown)"])
    refute call(h, 5, "hub_approve", %{"ask" => "ask_c", "option" => "approve"}, @root)["ok"]
    inject(h, "sandbox.changed", %{"node" => kid, "state" => "on"}, kid)
    assert call(h, 6, "hub_approve", %{"ask" => "ask_c", "option" => "approve"}, @root)["ok"]
  end
end
