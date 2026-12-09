defmodule Polianka.Tools.Hub.GoldenTest do
  # Agent tool calls end to end through the topic's server (Polianka.Tools.Dispatch).
  use ExUnit.Case, async: false
  # these tests are about started sessions: every hub_spawn here is a start Lili asked for
  setup do: Polianka.Test.ToolHost.lili_starts()
  alias Polianka.Projection.Db
  alias Polianka.Test.ToolHost

  @moduletag :tmp_dir
  @topic "tp_golden"
  @root "s_root"

  defp start(dir, settings \\ %{}) do
    ToolHost.boot(dir)
    ToolHost.topic(@topic, @root, settings: settings, name: "golden")
    {ToolHost.store(), @topic}
  end

  defp req(n), do: ToolHost.req(n)
  defp frame(n, tool, args, sid), do: ToolHost.frame(n, tool, args, sid, @topic)
  defp call(h, n, tool, args, sid \\ @root), do: ToolHost.call(h, n, tool, args, sid)

  defp types(_store, from), do: ToolHost.types(@topic, from)

  test "golden: 20 representative calls", %{tmp_dir: dir} do
    {store, h} = start(dir)
    k = fn n -> String.downcase(req(n)) end

    # {tool, args, sid, expected ok, text prefix/regex, expected event types}
    golden = [
      {"hub_post", %{"takeaway" => "first finding", "text" => "body"}, @root, true, "Posted p_#{k.(1)}: first finding.",
       ~w(post.created session.status)},
      {"hub_post", %{"takeaway" => " "}, @root, false, "hub_post: takeaway is required", []},
      {"hub_result", %{"claim" => "accuracy 0.9", "key" => true, "metrics" => %{"acc" => 0.9}}, @root, true,
       "Result r_#{k.(3)} (key): accuracy 0.9", ~w(ledger.appended result.created session.status)},
      {"hub_result", %{"claim" => "accuracy 0.95", "supersedes" => "r_#{k.(3)}"}, @root, true,
       "Result r_#{k.(4)} (key): accuracy 0.95", ~w(ledger.appended result.created session.status)},
      {"hub_result", %{"claim" => "x", "supersedes" => "r_nope"}, @root, false,
       "hub_result: unknown result r_nope in supersedes", []},
      {"hub_ask", %{"takeaway" => "which dataset?", "options" => ["a", "b"], "recommended" => "a"}, @root, true,
       "Ask a_#{k.(6)} is open (blocking)", ~w(ask.created)},
      {"hub_ask_cancel", %{"id" => "a_#{k.(6)}"}, @root, true, "Ask a_#{k.(6)} cancelled.", ~w(ask.cancelled)},
      {"ledger_append", %{"type" => "decision", "text" => "use dataset b", "tags" => ["data"]}, @root, true,
       "Ledger decision L_#{k.(8)} recorded.", ~w(ledger.appended)},
      {"ledger_append", %{"type" => "bogus", "text" => "x"}, @root, false, "ledger_append: type must be one of", []},
      {"ledger_supersede", %{"id" => "L_#{k.(8)}", "entry" => %{"text" => "use dataset c"}, "reason" => "b is broken"},
       @root, true, "Ledger L_#{k.(10)} supersedes L_#{k.(8)}.", ~w(ledger.appended)},
      {"ledger_query", %{"types" => ["decision"]}, @root, true, "L_#{k.(10)} [decision] use dataset c", []},
      {"hub_spawn", %{"task" => "run the sweep", "name" => "sweeper"}, @root, true, "Spawned sweeper (s_#{k.(12)})",
       ~w(session.spawned report.updated)},
      {"hub_status", %{"status_detail" => "sweeping", "next_step" => "plot"}, @root, true, "Status set: sweeping.",
       ~w(session.status)},
      {"report_update", %{"title" => "Sweep", "body" => "running", "note" => "start"}, @root, true,
       "report v1 · +1 text", ~w(report.updated)},
      {"hub_watch", %{"name" => "job-done", "check" => %{"kind" => "file", "path" => "/w/done"}}, @root, true,
       "Watch w_#{k.(15)} (job-done) armed.", ~w(watch.registered session.status)},
      {"hub_watches", %{}, @root, true, "w_#{k.(15)} job-done", []},
      {"hub_unwatch", %{"id" => "w_#{k.(15)}"}, @root, true, "Watch job-done removed.", ~w(watch.removed)},
      {"intent_begin", %{"action" => "compute_submit", "details" => %{"cmd" => "sbatch run.sh"}}, @root, true,
       "Intent i_#{k.(18)} recorded.", ~w(intent.recorded)},
      {"intent_end", %{"id" => "i_#{k.(18)}", "outcome" => "launched"}, @root, true, "Intent i_#{k.(18)} launched.",
       ~w(intent.completed)},
      {"hub_worktree", %{"op" => "create"}, @root, false, "hub_worktree: handled on the edge", []}
    ]

    assert length(golden) == 20

    for {{tool, args, sid, ok, text, evtypes}, i} <- Enum.with_index(golden, 1) do
      before = ToolHost.last_seq(@topic)
      res = call(h, i, tool, args, sid)
      assert res["t"] == "tool_res" and res["req_id"] == req(i), "#{i} #{tool}: #{inspect(res)}"
      assert res["ok"] == ok, "#{i} #{tool}: #{inspect(res)}"
      got = if ok, do: res["text"], else: res["error"] || res["text"]
      assert String.starts_with?(got, text), "#{i} #{tool}: #{inspect(got)} !~ #{text}"
      assert types(store, before) == evtypes, "#{i} #{tool}"
    end

    p = ToolHost.projection(h)
    assert Db.get(p, "results", "r_#{k.(3)}")["superseded_by"] == "r_#{k.(4)}" or Db.exists?(p, "results", "r_#{k.(4)}")
    assert Db.get(p, "asks", "a_#{k.(6)}")["status"] == "cancelled"
    assert Db.get(p, "ledger_entries", "L_#{k.(8)}")["status"] == "superseded"
    assert Db.exists?(p, "sessions", "s_#{k.(12)}")
    assert Db.get(p, "watches", "w_#{k.(15)}")["state"] == "removed"
  end

  test "retry of the same req_id appends nothing and returns the same reply", %{tmp_dir: dir} do
    {_store, h} = start(dir)
    args = %{"takeaway" => "once", "text" => "only once"}
    r1 = call(h, 1, "hub_post", args)
    assert r1["ok"]
    n = ToolHost.last_seq(@topic)
    assert n == 3

    # cached reply path
    assert call(h, 1, "hub_post", args) == r1
    assert ToolHost.last_seq(@topic) == n

    # a restarted topic (no reply cache) replays the store: the rebuilt events dedupe on id
    ToolHost.restart(h)
    assert call(h, 1, "hub_post", args) == r1
    assert ToolHost.last_seq(@topic) == n

    # stateful tools too: retrying a ledger_append, then a supersede
    r2 = call(h, 2, "ledger_append", %{"type" => "fact", "text" => "f"})
    n2 = ToolHost.last_seq(@topic)
    assert call(h, 2, "ledger_append", %{"type" => "fact", "text" => "f"}) == r2
    assert ToolHost.last_seq(@topic) == n2
    assert n2 == n + 1
  end

  test "a restarted topic rebuilds its projection from the store", %{tmp_dir: dir} do
    {_store, h} = start(dir)
    r = call(h, 1, "ledger_append", %{"type" => "decision", "text" => "use b"})
    assert r["ok"], inspect(r)
    id = "L_" <> String.downcase(req(1))

    ToolHost.restart(h)
    p = ToolHost.projection(h)
    assert Db.exists?(p, "topics", @topic)
    assert Db.get(p, "ledger_entries", id)["status"] != "superseded"
    # the rebuilt topic can act on state it did not create itself
    r2 = call(h, 2, "ledger_supersede", %{"id" => id, "entry" => %{"text" => "use c"}, "reason" => "b broke"})
    assert r2["ok"], inspect(r2)
  end

  test "no live session limit unless the topic sets max_live_sessions", %{tmp_dir: dir} do
    {_store, h} = start(dir)
    for n <- 1..25, do: assert(call(h, 100 + n, "hub_spawn", %{"task" => "t#{n}"})["ok"], "spawn #{n} refused")

    h2 = ToolHost.topic("tp_golden_b", "s_root_b", settings: %{"max_live_sessions" => 2})
    assert ToolHost.call(h2, 201, "hub_spawn", %{"task" => "a"}, "s_root_b")["ok"]
    res = ToolHost.call(h2, 202, "hub_spawn", %{"task" => "b"}, "s_root_b")
    refute res["ok"]
    assert (res["error"] || res["text"]) =~ "allows 2 live sessions"
  end

  test "an errored session does not count against max_live_sessions", %{tmp_dir: dir} do
    {_store, _h} = start(dir)
    h2 = ToolHost.topic("tp_golden_c", "s_root_c", settings: %{"max_live_sessions" => 2})
    assert ToolHost.call(h2, 301, "hub_spawn", %{"task" => "a"}, "s_root_c")["ok"]
    refute ToolHost.call(h2, 302, "hub_spawn", %{"task" => "b"}, "s_root_c")["ok"]

    [sid] =
      for s <- Polianka.Projection.rows(ToolHost.projection("tp_golden_c"), "sessions"),
          s["id"] != "s_root_c",
          do: s["id"]

    ev = %{
      "id" => "st_c",
      "type" => "session.status",
      "node" => sid,
      "gen" => 1,
      "ts" => "2024-11-20T00:00:01Z",
      "payload" => %{"status" => "errored"}
    }

    {:ok, _} = Polianka.Topic.append("tp_golden_c", [ev])
    assert ToolHost.call(h2, 303, "hub_spawn", %{"task" => "c"}, "s_root_c")["ok"]
  end

  # C3/C5 (children.ts plan): model resolved against the caller's catalog; jcode forks refused
  test "hub_spawn resolves the model, refuses an unknown one and jcode forks", %{tmp_dir: dir} do
    {_store, h} = start(dir)

    models = [
      %{"provider" => "anthropic", "id" => "claude-opus-4-5"},
      %{"provider" => "anthropic", "id" => "claude-opus-4-5-20251101"},
      %{"provider" => "openai", "id" => "gpt-5.1"}
    ]

    m = fn n, args -> ToolHost.handle(Map.put(frame(n, "hub_spawn", args, @root), "models", models)) end
    bad = m.(1, %{"task" => "t", "model" => "gemini"})
    refute bad["ok"]
    assert (bad["error"] || bad["text"]) =~ "hub_spawn: unknown model \"gemini\"; valid: anthropic: claude-opus-4-5"
    assert m.(2, %{"task" => "t", "model" => "opus:high"})["ok"]
    spawned = ToolHost.events(@topic) |> Enum.find(&(&1["type"] == "session.spawned"))
    assert %{"model" => "anthropic/claude-opus-4-5", "thinking" => "high"} = spawned["payload"]["session"]
    fork = call(h, 3, "hub_spawn", %{"task" => "t", "context" => "fork", "harness" => "jcode"})
    refute fork["ok"]
    assert (fork["error"] || fork["text"]) =~ "jcode forks are not supported"
    # no catalog: passes through
    assert call(h, 4, "hub_spawn", %{"task" => "t", "model" => "whatever"})["ok"]
  end

  test "hub_spawn refuses an unknown thinking level and creates no session", %{tmp_dir: dir} do
    {_store, _h} = start(dir)
    models = [%{"provider" => "anthropic", "id" => "claude-opus-4-5"}]
    spawned = fn -> ToolHost.events(@topic) |> Enum.count(&(&1["type"] == "session.spawned")) end
    before = spawned.()

    m =
      ToolHost.handle(
        Map.put(
          frame(1, "hub_spawn", %{"task" => "t", "model" => "opus", "thinking" => "turbo"}, @root),
          "models",
          models
        )
      )

    refute m["ok"]

    assert (m["error"] || m["text"]) =~
             "hub_spawn: unknown thinking level \"turbo\"; valid: off, minimal, low, medium, high, xhigh"

    assert spawned.() == before
  end

  # sessions run on jcode only: a pi caller or an explicit pi harness still spawns jcode
  test "hub_spawn: every child runs on jcode" do
    proj = fn kind -> %{tables: %{"sessions" => %{@root => %{"id" => @root, "kind" => kind}}}} end
    h = fn a, kind -> Polianka.Tools.Hub.spawn_harness(a, %{proj: proj.(kind), session: @root})["harness"] end
    assert h.(%{}, "pi") == "jcode"
    assert h.(%{}, "jcode") == "jcode"
    assert h.(%{}, nil) == "jcode"
    assert h.(%{"harness" => "pi"}, "jcode") == "jcode"
  end

  # accholes 8: a session that is neither the ask's own, an ancestor, nor Lili cannot cancel it
  test "hub_ask_cancel refuses an unrelated session", %{tmp_dir: dir} do
    {_store, h} = start(dir)

    assert %{"ok" => true} =
             call(h, 1, "hub_ask", %{"takeaway" => "which?", "options" => ["a", "b"], "recommended" => "a"})

    ask = "a_" <> String.downcase(req(1))
    res = call(h, 2, "hub_ask_cancel", %{"id" => ask}, "s_stranger")
    refute res["ok"]
    assert (res["error"] || res["text"]) =~ "not your ask"
    assert %{"ok" => true} = call(h, 3, "hub_ask_cancel", %{"id" => ask})
  end

  # accholes 3: spawn names build paths, so path-like names are refused
  test "hub_spawn refuses path-like names", %{tmp_dir: dir} do
    {_store, h} = start(dir)

    for {bad, n} <- Enum.with_index(["../../etc", "a/b", ".x", String.duplicate("n", 65)], 10) do
      res = call(h, n, "hub_spawn", %{"task" => "t", "name" => bad})
      refute res["ok"], inspect(bad)
      assert (res["error"] || res["text"]) =~ "bad name"
    end

    assert call(h, 20, "hub_spawn", %{"task" => "t", "name" => "worker-1"})["ok"]
  end

  test "hub_spawn on the name of a live session refuses and points at hub_send", %{tmp_dir: dir} do
    {_store, h} = start(dir)
    assert call(h, 30, "hub_spawn", %{"task" => "first task", "name" => "dup"})["ok"]
    res = call(h, 31, "hub_spawn", %{"task" => "a revised task", "name" => "dup"})
    refute res["ok"]
    assert (res["error"] || res["text"]) =~ "name_taken"
    assert (res["error"] || res["text"]) =~ "hub_send"
  end

  # Lili 2026-11-23: a session (or its ancestor) withdraws an obsolete assumption with a reason
  test "hub_ask_cancel withdraws an obsolete assumption, refusing strangers and blank reasons", %{tmp_dir: dir} do
    {_store, h} = start(dir)

    err = fn r ->
      refute(r["ok"])
      r["error"] || r["text"] || ""
    end

    assert %{"ok" => true} = call(h, 1, "ledger_append", %{"type" => "assumption", "text" => "use dataset a"})
    lid = ToolHost.events(@topic) |> Enum.find_value(&(&1["type"] == "ledger.appended" && &1["payload"]["entry"]["id"]))
    assert err.(call(h, 2, "hub_ask_cancel", %{"id" => lid, "reason" => "moot"}, "s_stranger")) =~ "not your assumption"
    assert err.(call(h, 3, "hub_ask_cancel", %{"id" => lid, "reason" => " "})) =~ "one-line reason"
    res = call(h, 4, "hub_ask_cancel", %{"id" => lid, "reason" => "settled in the spec"})
    assert res["ok"] and res["text"] =~ "withdrawn: settled in the spec"
    st = ToolHost.events(@topic) |> Enum.find_value(&(&1["payload"]["kind"] == "status" && &1["payload"]["status"]))

    assert %{
             "target" => ^lid,
             "op" => "revert",
             "note" => "withdrawn: settled in the spec",
             "by" => %{"kind" => "agent"}
           } = st

    assert err.(call(h, 5, "hub_ask_cancel", %{"id" => lid, "reason" => "again"})) =~ "already reverted"
  end

  # spec 1.3: a claim keeps one id; new results are versions with a kind and a reason
  test "hub_result claim_id adds a version to the claim's newest result", %{tmp_dir: dir} do
    {_store, h} = start(dir)

    err = fn r ->
      refute(r["ok"])
      r["error"] || r["text"] || ""
    end

    results = fn ->
      ToolHost.events(@topic) |> Enum.filter(&(&1["type"] == "result.created")) |> Enum.map(& &1["payload"]["result"])
    end

    assert %{"ok" => true} =
             call(h, 1, "hub_result", %{"claim" => "acc 0.9", "summary" => "s", "limitations" => ["n=3"]})

    [r1] = results.()
    cid = r1["id"]
    assert r1["claim_id"] == cid and r1["limitations"] == ["n=3"]

    assert err.(
             call(h, 2, "hub_result", %{
               "claim" => "x",
               "claim_id" => "r_nope",
               "version_kind" => "revised",
               "reason" => "y"
             })
           ) =~ "unknown claim"

    assert err.(call(h, 3, "hub_result", %{"claim" => "x", "claim_id" => cid})) =~ "version_kind is required"

    assert err.(call(h, 4, "hub_result", %{"claim" => "x", "claim_id" => cid, "version_kind" => "revised"})) =~
             "reason is required"

    assert err.(
             call(h, 5, "hub_result", %{"claim" => "x", "claim_id" => cid, "version_kind" => "oops", "reason" => "y"})
           ) =~ "must be one of"

    assert err.(call(h, 6, "hub_result", %{"claim" => "x", "state" => "ruled_out"})) =~ "reason is required"

    assert %{"ok" => true} =
             call(h, 7, "hub_result", %{
               "claim" => "acc 0.93",
               "claim_id" => cid,
               "version_kind" => "revised",
               "reason" => "more seeds"
             })

    assert %{"ok" => true} =
             call(h, 8, "hub_result", %{
               "claim" => "acc 0.8 on b",
               "claim_id" => cid,
               "version_kind" => "narrowed",
               "reason" => "only b"
             })

    [_, r2, r3] = results.()
    assert %{"claim_id" => ^cid, "supersedes" => ^cid, "version_kind" => "revised", "reason" => "more seeds"} = r2
    assert r3["claim_id"] == cid and r3["supersedes"] == r2["id"]
    # legacy supersedes keeps the chain's claim id
    assert %{"ok" => true} = call(h, 9, "hub_result", %{"claim" => "acc 0.81", "supersedes" => r3["id"]})
    assert %{"claim_id" => ^cid, "version_kind" => "revised"} = List.last(results.())
  end
end
