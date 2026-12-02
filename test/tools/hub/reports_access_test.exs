defmodule Polianka.Tools.Hub.ReportsAccessTest do
  # global :edge_core app env: not async
  use ExUnit.Case, async: false
  # the commit-already-allowed tests log the manager-facing sandbox warning on purpose
  @moduletag :capture_log
  alias Polianka.EventStore
  alias Polianka.Projection.Db
  alias Polianka.Test.ToolHost
  alias Polianka.Tools.Hub

  @moduletag :tmp_dir
  @topic "tp_rep"
  @root "s_root"

  setup %{tmp_dir: dir} do
    ToolHost.boot(dir)
    folder = Path.join(dir, "repo")
    File.mkdir_p!(folder)
    ToolHost.topic(@topic, @root, name: "rep", host: "ws1", folder: folder)
    %{h: @topic, folder: folder}
  end

  defp req(n), do: "01JD5Z8K7Q" <> String.pad_leading(Integer.to_string(n), 16, "0")
  defp sid(n), do: "s_" <> String.downcase(req(n))

  defp call(h, n, tool, args, from, extra \\ %{}) do
    ToolHost.call(h, n, tool, args, from, extra)
  end

  defp spawn_kid(h, n, args) do
    assert call(h, n, "hub_spawn", Map.merge(%{"task" => "x"}, args), @root)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    sid(n)
  end

  defp events, do: ToolHost.events(@topic)
  defp proj(h), do: ToolHost.projection(h)

  test "spawn seeds the report (v1: Now + done-when) and records the spawn's waiting_on (C9, C10)", %{h: h} do
    kid = spawn_kid(h, 1, %{"name" => "kid", "task" => "# T\n- fix the parser\n- more", "done_when" => ["tests green"]})
    sib = spawn_kid(h, 2, %{"name" => "sib", "waiting_on" => ["kid"]})
    rep = Db.get(proj(h), "reports", kid)
    assert rep["rev"] == 1
    now = Enum.find(rep["report"]["blocks"], &(&1["kind"] == "now"))
    assert now["doing"] == "Starting: fix the parser"
    assert now["done_when"] == [["tests green", false]]
    assert [%{"session" => "kid"}] = Db.get(proj(h), "sessions", sib)["waiting_on"]
    assert Enum.map(Hub.dependents(proj(h), @topic, Db.get(proj(h), "sessions", kid)), & &1["id"]) == [sib]
  end

  test "B180: a scratch folder that is a symlink out of the topic folder gets no report.json", %{h: h, folder: folder} do
    outside = Path.join(Path.dirname(folder), "outside")
    File.mkdir_p!(outside)
    File.mkdir_p!(Path.join(folder, "dev/sessions"))
    File.ln_s!(outside, Path.join(folder, "dev/sessions/kid"))
    kid = spawn_kid(h, 1, %{"name" => "kid"})
    assert call(h, 3, "report_update", %{"result" => "r"}, kid)["ok"]
    assert call(h, 4, "contact_parent", %{"reason" => "done", "message" => "built it"}, kid)["ok"]
    refute File.exists?(Path.join(outside, "report.json"))
  end

  test "B180: a report.json that is itself a symlink is not followed", %{h: h, folder: folder} do
    target = Path.join(Path.dirname(folder), "elsewhere.json")
    File.write!(target, ~s({"schema":"mine"}))
    File.mkdir_p!(Path.join(folder, "dev/sessions/kid"))
    File.ln_s!(target, Path.join(folder, "dev/sessions/kid/report.json"))
    kid = spawn_kid(h, 1, %{"name" => "kid"})
    assert call(h, 3, "report_update", %{"result" => "r"}, kid)["ok"]
    assert call(h, 4, "contact_parent", %{"reason" => "done", "message" => "built it"}, kid)["ok"]
    assert File.read!(target) == ~s({"schema":"mine"})
  end

  test "contact_parent done: session.reported, report.json + report.snapshot, waiting siblings told (X5, C33, C34, C36)",
       %{h: h, folder: folder} do
    kid = spawn_kid(h, 1, %{"name" => "kid", "done_when" => ["it works"]})
    sib = spawn_kid(h, 2, %{"name" => "sib", "waiting_on" => ["kid"]})
    assert call(h, 3, "report_update", %{"result" => "parser fixed"}, kid)["ok"]
    r = call(h, 4, "contact_parent", %{"reason" => "done", "message" => "built it"}, kid)
    assert r["ok"], inspect(r)
    assert r["text"] =~ "Delivered to"
    msgs = drain([])
    assert Enum.any?(msgs, &(&1["session"] == @root and &1["rpc"]["message"] =~ "report from kid (done)"))
    assert Enum.any?(msgs, &(&1["session"] == sib and &1["rpc"]["message"] =~ "[polianka] kid finished: parser fixed"))
    path = Path.join([folder, "dev/sessions/kid", "report.json"])
    rj = JSON.decode!(File.read!(path))
    assert rj["schema"] == "polianka.report/thread/1"
    assert rj["takeaway"] == "parser fixed"
    assert rj["derived_from"] == "report v2"
    assert rj["done_when"] == [%{"text" => "it works", "done" => false}]
    for k <- ~w(found ruled_out next result_ids outputs), do: assert(Map.has_key?(rj, k), k)
    evs = events()
    types = Enum.map(evs, & &1["type"])
    assert "session.reported" in types
    assert "report.snapshot" in types
    rep = Enum.find(evs, &(&1["type"] == "session.reported"))
    assert rep["node"] == kid
    assert rep["payload"]["reason"] == "done"
    assert rep["payload"]["report_path"] == "dev/sessions/kid/report.json"
    assert rep["payload"]["parent"] == @root
    # a resent call (same req id) delivers nothing again
    assert call(h, 4, "contact_parent", %{"reason" => "done", "message" => "built it"}, kid)["ok"]
    refute_receive {:pushed, %{"cmd" => %{"op" => "rpc"}}}, 100
  end

  test "contact_parent done derives report.json from map and string done_when items without crashing", %{
    h: h,
    folder: folder
  } do
    kid = spawn_kid(h, 1, %{"name" => "kid", "done_when" => ["plain string goal"]})

    items = [
      %{"text" => "string goal ticked later", "need" => "land", "state" => "done", "evidence" => "abc1234"},
      %{"text" => "map goal still open", "need" => "answer", "state" => "open"},
      %{"text" => "map goal dropped", "need" => "run", "state" => "dropped", "note" => "not needed"}
    ]

    u =
      call(
        h,
        2,
        "report_update",
        %{
          "ops" => [%{"op" => "set", "id" => "now", "done_when" => items}],
          "result" => "wrapped up",
          "next" => "manager"
        },
        kid
      )

    assert u["ok"], inspect(u)
    r = call(h, 3, "contact_parent", %{"reason" => "done", "message" => "finished"}, kid)
    assert r["ok"], inspect(r)
    rj = JSON.decode!(File.read!(Path.join([folder, "dev/sessions/kid", "report.json"])))
    assert [done, open, dropped] = rj["done_when"]
    assert %{"text" => "string goal ticked later", "done" => true, "state" => "done", "need" => "land"} = done
    assert %{"text" => "map goal still open", "done" => false, "state" => "open"} = open
    assert %{"text" => "map goal dropped", "done" => false, "state" => "dropped", "note" => "not needed"} = dropped
  end

  test "derive_report reads strings, legacy pairs and maps in done_when and notdone", %{h: h} do
    kid = spawn_kid(h, 1, %{"name" => "kid"})
    ctx = %{proj: proj(h), topic: @topic}

    now = %{
      "id" => "now",
      "kind" => "now",
      "done_when" => ["a string", ["a pair", true], %{"text" => "a map", "state" => "open"}]
    }

    notdone = %{"id" => "nd", "kind" => "notdone", "items" => ["str item", %{"text" => "map item"}]}

    rj =
      Hub.derive_report(
        %{ctx | proj: Db.update(proj(h), "reports", kid, %{"report" => %{"blocks" => [now, notdone]}})},
        kid,
        "builder",
        "t"
      )

    assert [
             %{"text" => "a string", "done" => false},
             %{"text" => "a pair", "done" => true},
             %{"text" => "a map", "done" => false, "state" => "open"}
           ] = rj["done_when"]

    assert rj["not_done"] == ["str item", "map item"]
  end

  test "report.json outputs: result heads with supersede chains, posts, asks (reports.ts outputsOf)", %{
    h: h,
    folder: folder
  } do
    kid = spawn_kid(h, 1, %{"name" => "kid"})
    r1 = call(h, 2, "hub_result", %{"claim" => "first take"}, kid)
    assert r1["ok"], inspect(r1)
    id1 = Db.first(proj(h), "results", &(&1["node"] == kid))["id"]
    assert call(h, 3, "hub_result", %{"claim" => "better take", "supersedes" => id1}, kid)["ok"]
    assert call(h, 4, "hub_post", %{"takeaway" => "a side note"}, kid)["ok"]

    a =
      call(
        h,
        5,
        "hub_ask",
        %{
          "takeaway" => "which way?",
          "options" => [%{"id" => "a", "label" => "a"}, %{"id" => "b", "label" => "b"}],
          "recommended" => "a"
        },
        kid
      )

    assert a["ok"], inspect(a)
    assert call(h, 6, "report_update", %{"result" => "done"}, kid)["ok"]
    assert call(h, 7, "contact_parent", %{"reason" => "done", "message" => "x"}, kid)["ok"]
    out = JSON.decode!(File.read!(Path.join([folder, "dev/sessions/kid", "report.json"])))["outputs"]
    assert [%{"claim" => "better take", "older" => [^id1]}] = out["results"]
    assert [%{"takeaway" => "a side note", "level" => "fyi", "attachments" => 0}] = out["posts"]
    assert [%{"takeaway" => "which way?", "status" => "open"}] = out["asks"]
    assert out["actions"] == [] and out["commits"] == []
  end

  test "a hand-written report.json wins and is not overwritten", %{h: h, folder: folder} do
    kid = spawn_kid(h, 1, %{"name" => "kid", "role" => "builder"})
    path = Path.join([folder, "dev/sessions/kid", "report.json"])
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      JSON.encode!(%{"schema" => "polianka.report/builder/1", "takeaway" => "mine", "commits" => [], "not_done" => []})
    )

    assert call(h, 2, "contact_parent", %{"reason" => "done", "message" => "x"}, kid)["ok"]

    assert JSON.decode!(File.read!(path)) == %{
             "schema" => "polianka.report/builder/1",
             "takeaway" => "mine",
             "commits" => [],
             "not_done" => []
           }

    snap = Enum.find(events(), &(&1["type"] == "report.snapshot"))
    assert snap["payload"]["report_json"]["takeaway"] == "mine"
    assert Map.has_key?(snap["payload"]["report_json"], "outputs")
  end

  test "session_report at settle builds the same report events", %{h: h, folder: folder} do
    kid = spawn_kid(h, 1, %{"name" => "kid"})
    {:ok, evs} = Hub.session_report(proj(h), @topic, kid, "done", "finished the sweep", "2024-11-20T01:00:00Z", "turn1")
    assert Enum.map(evs, & &1["type"]) == ["session.reported", "report.snapshot", "session.status"]
    assert File.exists?(Path.join([folder, "dev/sessions/kid", "report.json"]))
    {:ok, [e]} = Hub.session_report(proj(h), @topic, kid, "errored", "boom", "2024-11-20T01:00:00Z", "turn2")
    assert e["payload"]["reason"] == "errored" and e["payload"]["report_path"] == nil
  end

  test "a settle report without contact_parent is enriched to the full report", %{h: h, folder: folder} do
    kid = spawn_kid(h, 1, %{"name" => "kid"})

    bare = %{
      "node" => kid,
      "ts" => "2024-11-20T01:00:00Z",
      "type" => "session.reported",
      "id" => "session.reported:t9",
      "payload" => %{"session" => kid, "reason" => "done", "takeaway" => "swept", "stopped_by" => "x"}
    }

    evs = Polianka.EdgeLink.Native.enrich_reports([bare], @topic, fn -> proj(h) end)
    assert Enum.map(evs, & &1["type"]) == ["session.reported", "report.snapshot", "session.status"]
    assert hd(evs)["payload"]["stopped_by"] == "x"
    assert File.exists?(Path.join([folder, "dev/sessions/kid", "report.json"]))
    assert Polianka.EdgeLink.Native.enrich_reports([bare], @topic, fn -> nil end) == [bare]
    w = put_in(bare, ["payload", "reason"], "waiting")
    assert Polianka.EdgeLink.Native.enrich_reports([w], @topic, fn -> proj(h) end) == [w]
  end

  test "a hand report.json taken by an earlier done is stale the next time", %{h: h, folder: folder} do
    kid = spawn_kid(h, 1, %{"name" => "kid"})
    path = Path.join([folder, "dev/sessions/kid", "report.json"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, JSON.encode!(%{"takeaway" => "old hand"}))
    File.touch!(path, System.os_time(:second) - 3600)
    {:ok, [_, s1 | _]} = Hub.session_report(proj(h), @topic, kid, "done", "first", "2024-11-20T01:00:00Z", "t1")
    assert s1["payload"]["report_json"]["takeaway"] == "old hand"
    # once a snapshot exists past the file's mtime, the hand file is not reused
    p2 =
      Db.replace(
        proj(h),
        "report_snapshots",
        Map.merge(%{"rev" => 1}, %{
          "session" => kid,
          "at" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "report_json" => %{}
        })
      )

    {:ok, [_, s2 | _]} = Hub.session_report(p2, @topic, kid, "done", "second", "2024-11-20T02:00:00Z", "t2")
    refute s2["payload"]["report_json"]["takeaway"] == "old hand"
  end

  test "after a compaction the session gets its report outline back", %{h: h} do
    kid = spawn_kid(h, 1, %{"name" => "kid"})
    assert Hub.ledger_refresh_text(proj(h), kid) =~ "no result line yet"
    assert call(h, 2, "report_update", %{"result" => "sweep done"}, kid)["ok"]
    t = Hub.ledger_refresh_text(proj(h), kid)
    assert t =~ "[polianka ledger_refresh] Context was compacted."
    assert t =~ "Your report (outline; update it with report_update):"
    assert t =~ "sweep done"
    assert Hub.ledger_refresh_text(proj(h), "s_nope") == nil
  end

  describe "hub_access_request (still-open #1)" do
    test "opens an access card routed to the manager and session.access_proposed", %{h: h} do
      kid = spawn_kid(h, 1, %{"name" => "kid"})

      r =
        call(
          h,
          2,
          "hub_access_request",
          %{"add" => %{"write" => ["/elsewhere/src/**"], "commit" => true}, "why" => "the fix needs edits"},
          kid
        )

      assert r["ok"], inspect(r)

      assert r["text"] =~
               "is with your manager (Lili sees no card). Continue other work. The outcome arrives as a message"

      ask = Db.get(proj(h), "asks", "a_" <> String.downcase(req(2)))
      assert ask["status"] == "open"
      assert ask["irreversible_class"] == "access"
      assert ask["access"]["op"] == "request"
      assert ask["access"]["route"] == "manager"
      assert ask["access"]["lines_add"] == ["+ writes /elsewhere/src/**", "+ commits"]
      assert Enum.map(ask["options"], & &1["id"]) == ~w(allow deny edit)
      assert ask["takeaway"] == "kid asks for more access: + writes /elsewhere/src/**, + commits"
      assert "session.access_proposed" in Enum.map(events(), & &1["type"])
      # the same request again: already with the manager
      r2 =
        call(
          h,
          3,
          "hub_access_request",
          %{"access" => %{"write" => ["/elsewhere/src/**"], "commit" => true}, "why" => "again"},
          kid
        )

      assert r2["text"] =~ "already covers this and is with your manager"
      # a wider one merges into a new card and cancels the old
      r3 = call(h, 4, "hub_access_request", %{"network" => "on", "jobs" => true, "why" => "and jobs"}, kid)
      assert r3["ok"]
      assert Db.get(proj(h), "asks", ask["id"])["status"] == "cancelled"
      assert r3["text"] =~ "is with your manager"

      assert Db.get(proj(h), "asks", "a_" <> String.downcase(req(4)))["access"]["lines_add"] == [
               "+ writes /elsewhere/src/**",
               "+ commits",
               "+ jobs"
             ]

      # a narrower one attaches to the open card: no new card
      n = length(Db.all(proj(h), "asks"))
      r5 = call(h, 5, "hub_access_request", %{"write" => ["/elsewhere/src/**"], "why" => "subset"}, kid)
      assert r5["text"] =~ "already covers this"
      assert inspect(r5) =~ "a_" <> String.downcase(req(4))
      assert length(Db.all(proj(h), "asks")) == n
    end

    test "refusals: manager, missing why, nothing new", %{h: h} do
      kid = spawn_kid(h, 1, %{"name" => "kid"})
      refute call(h, 2, "hub_access_request", %{"write" => ["a"], "why" => "w"}, @root)["ok"]
      r = call(h, 3, "hub_access_request", %{"write" => ["a"]}, kid)
      refute r["ok"]
      assert inspect(r) =~ "why"

      refute call(h, 5, "hub_access_request", %{"add" => %{"upload" => %{"hosts" => ["x.org"]}}, "why" => "w"}, kid)[
               "ok"
             ]

      r = call(h, 4, "hub_access_request", %{"network" => "on", "why" => "w"}, kid)
      assert r["text"] =~ "Already allowed, nothing to request"
    end

    test "access-v2-fix: a request with parts no sandbox dimension expresses is never 'Already allowed'", %{h: h} do
      kid = spawn_kid(h, 1, %{"name" => "kid"})
      r = call(h, 2, "hub_access_request", %{"add" => %{"network" => "on", "ssh" => ["login1"]}, "why" => "bjobs"}, kid)
      refute r["ok"]
      refute inspect(r) =~ "Already allowed"
      assert inspect(r) =~ "ssh" and inspect(r) =~ "class jobs"
      r = call(h, 3, "hub_access_request", %{"delete" => ["out/**"], "why" => "cleanup"}, kid)
      refute r["ok"]
      assert inspect(r) =~ "data_delete"
      r = call(h, 4, "hub_access_request", %{"add" => %{"data_delete" => %{"paths" => ["/x"]}}, "why" => "w"}, kid)
      refute inspect(r) =~ "not available on this host yet"
      assert inspect(r) =~ "hub_run_approved"
    end

    test "S6: access declared but not yet applied to the running sandbox is not 'sandbox bug' territory", %{
      h: h,
      folder: folder
    } do
      kid = spawn_kid(h, 1, %{"name" => "kid", "mode" => "build"})
      drain([])
      # the sandbox record (what the running daemon enforces) has no commit; the declared access has it
      running = Polianka.Access.from_declared(%{"write" => [folder], "commit" => false}, folder)
      assert running["commit"] == false

      {:ok, _} =
        Polianka.Topic.append(h, [
          %{
            "id" => "ev_s6_#{System.unique_integer([:positive])}",
            "type" => "sandbox.changed",
            "node" => kid,
            "ts" => "2024-11-21T00:00:00Z",
            "payload" => %{"node" => kid, "state" => "on", "effective_access" => running}
          }
        ])

      assert Db.get(proj(h), "sessions", kid)["effective_access"]["commit"] == false

      r = call(h, 2, "hub_access_request", %{"commit" => true, "why" => "git commit failed"}, kid)
      assert r["ok"], inspect(r)
      assert r["text"] =~ "not picked it up yet"
      refute r["text"] =~ "polianka bug"
      assert r["details"]["pending_restart"] == true
      refute Enum.any?(drain_all([]), &(is_map(&1["rpc"]) and &1["rpc"]["message"] =~ "asked for commits"))
    end

    test "repair: true re-sends the recorded access to the host, with no card and nothing widened", %{h: h} do
      kid = spawn_kid(h, 1, %{"name" => "kid", "mode" => "build"})
      drain([])
      before = Db.get(proj(h), "sessions", kid)["access"]

      r = call(h, 2, "hub_access_request", %{"repair" => true, "why" => "write fails although listed"}, kid)
      assert r["ok"], inspect(r)
      assert r["text"] =~ "Access repair sent"
      assert r["text"] =~ "contact_parent blocked"
      assert r["details"]["repair"] == true
      assert Db.get(proj(h), "asks", "a_" <> String.downcase(req(2))) == nil
      assert Db.get(proj(h), "sessions", kid)["access"] == before

      sent = drain_all([])
      cmd = Enum.find(sent, &(&1["op"] == "set_access"))
      assert cmd, "no set_access command was sent: #{inspect(sent)}"
      assert cmd["internal"] == true
      assert cmd["args"]["node"] == kid
      assert is_map(cmd["args"]["access"])
      # the same call again is not blocked as a repeat: each repair is its own command
      assert call(h, 3, "hub_access_request", %{"repair" => true, "why" => "still failing"}, kid)["ok"]
    end

    test "TS 03b5f97: asking for commits it already has tells the manager once and stops the session on repeat", %{h: h} do
      kid = spawn_kid(h, 1, %{"name" => "kid", "mode" => "build"})
      drain([])
      r = call(h, 2, "hub_access_request", %{"commit" => true, "why" => "git commit: Read-only file system"}, kid)
      assert r["text"] =~ "Already allowed, nothing to request: commits: allowed"
      assert r["text"] =~ "call hub_access_request again once with repair: true"
      refute r["text"] =~ "polianka bug"
      msgs = drain_all([])

      assert Enum.count(
               msgs,
               &(&1["session"] == @root and is_map(&1["rpc"]) and &1["rpc"]["message"] =~ "kid asked for commits")
             ) == 1

      refute Enum.any?(msgs, &(&1["op"] == "pause"))
      r2 = call(h, 3, "hub_access_request", %{"commit" => true, "why" => "again"}, kid)
      assert inspect(r2) =~ "repeated"
      msgs = drain_all([])
      refute Enum.any?(msgs, &(is_map(&1["rpc"]) and &1["rpc"]["message"] =~ "kid asked for commits"))
      assert Enum.any?(msgs, &(&1["op"] == "pause" and &1["session"] == kid))
    end

    test "answers: deny is delivered to the session, allow is returned for the edge to apply", %{h: h} do
      kid = spawn_kid(h, 1, %{"name" => "kid"})
      assert call(h, 2, "hub_access_request", %{"write" => ["/elsewhere/src/**"], "why" => "edits"}, kid)["ok"]
      ask = Db.get(proj(h), "asks", "a_" <> String.downcase(req(2)))

      assert {:deny, text} =
               Hub.access_answered(
                 proj(h),
                 @topic,
                 ask,
                 %{"option" => "deny", "text" => "not now"},
                 "2024-11-20T02:00:00Z"
               )

      assert text ==
               "[polianka access] The manager denied your access request #{ask["id"]} (+ writes /elsewhere/src/**): \"not now\". Don't retry it or work around it; continue without it or report what you can't do."

      msgs = drain([])
      assert Enum.any?(msgs, &(&1["session"] == kid and &1["rpc"]["message"] == text))
      assert Enum.any?(msgs, &(&1["session"] == @root and &1["rpc"]["message"] =~ "You denied kid's access request"))

      assert {:allow, next, stext} =
               Hub.access_answered(proj(h), @topic, ask, %{"option" => "allow"}, "2024-11-20T02:00:00Z")

      assert next["write"] == ["/elsewhere/src/**"]
      assert stext =~ "[polianka] access granted: writes: /elsewhere/src/**"
      assert stext =~ "(applies now). The manager allowed request #{ask["id"]}"
      answer = %{"option" => "edit", "access" => %{"write" => ["x"]}}
      assert {:allow, %{"write" => ["x"]}, _} = Hub.access_answered(proj(h), @topic, ask, answer, "t")
    end
  end

  test "the egress deny text points at the working hub_access_request call", %{h: h} do
    body = Polianka.Egress.Conn.deny_body("example.org")
    assert body =~ ~s|hub_access_request {add:{network:"on"}, why:|
    kid = spawn_kid(h, 1, %{"name" => "kid", "role" => "reviewer"})
    r = call(h, 2, "hub_access_request", %{"add" => %{"network" => "on"}, "why" => "needs example.org"}, kid)
    assert r["ok"] and r["text"] =~ "is with your manager"
  end

  test "a figure under a folder the session may write in is uploaded, one elsewhere is not", %{h: h, folder: folder} do
    kid = spawn_kid(h, 1, %{"name" => "kid"})
    Application.put_env(:polianka, :test_blob_store, ToolHost.store())
    on_exit(fn -> Application.delete_env(:polianka, :test_blob_store) end)
    # outside the checkout: a cwd under dev/worktrees/<name> makes its whole repo readable (attachments.ex repo_of)
    base = Path.join(System.tmp_dir!(), "reports-access-#{System.unique_integer([:positive])}")
    data = Path.join(base, "granted-data")
    elsewhere = Path.join(base, "elsewhere")
    File.mkdir_p!(data)
    File.mkdir_p!(elsewhere)
    on_exit(fn -> File.rm_rf!(base) end)
    File.write!(Path.join(data, "g.png"), "GRANTED")
    File.write!(Path.join(elsewhere, "e.png"), "ELSE")

    {:ok, _} =
      Polianka.Topic.append(h, [
        %{
          "id" => "ev_fig_#{System.unique_integer([:positive])}",
          "type" => "sandbox.changed",
          "node" => kid,
          "ts" => "2024-11-21T00:00:00Z",
          "payload" => %{
            "node" => kid,
            "state" => "on",
            "effective_access" => Polianka.Access.from_declared(%{"write" => [data]}, folder)
          }
        }
      ])

    figure = fn n, path ->
      op = %{"op" => "add", "kind" => "figure", "attachment" => path, "caption" => "c", "made_by" => "p.py"}
      call(h, n, "report_update", %{"ops" => [op]}, kid, %{"cwd" => folder})
    end

    figs = fn -> Enum.filter(Db.get(proj(h), "reports", kid)["report"]["blocks"], &(&1["kind"] == "figure")) end

    figure.(2, Path.join(data, "g.png"))
    assert [%{"blob" => blob}] = figs.()
    assert blob == :crypto.hash(:sha256, "GRANTED") |> Base.encode16(case: :lower)

    figure.(3, Path.join(elsewhere, "e.png"))
    refute Enum.any?(figs.(), &(&1["blob"] == :crypto.hash(:sha256, "ELSE") |> Base.encode16(case: :lower)))
  end

  test "report_update ports reports.ts: add without id, body block, move/after, pin in doc, errors change nothing, hub_status → Now",
       %{h: h, folder: folder} do
    kid = spawn_kid(h, 1, %{"name" => "kid", "task" => "# T\n- fix it"})

    r =
      call(
        h,
        2,
        "report_update",
        %{"ops" => [%{"op" => "add", "kind" => "list", "title" => "todo", "items" => ["a"]}], "body" => "**notes**"},
        kid
      )

    assert r["ok"], inspect(r)
    assert r["text"] =~ "report v2 · +1 list · +1 text"
    assert r["text"] =~ "- list-1 [list] todo: 1 item(s)"
    assert r["text"] =~ "- text-1 [text] **notes**"
    doc = Db.get(proj(h), "reports", kid)["report"]
    assert Enum.map(doc["blocks"], & &1["id"]) == ~w(now list-1 text-1)

    r =
      call(
        h,
        3,
        "report_update",
        %{"ops" => [%{"op" => "move", "id" => "text-1", "after" => nil}], "pin" => ["p_abc"]},
        kid
      )

    assert r["ok"], inspect(r)
    assert r["text"] =~ "reordered · pinned 1"
    doc = Db.get(proj(h), "reports", kid)["report"]
    assert Enum.map(doc["blocks"], & &1["id"]) == ~w(now text-1 list-1)
    assert doc["pin"] == ["p_abc"]

    # an op without id or kind refuses, never "updated"; nothing changes
    r = call(h, 4, "report_update", %{"ops" => [%{"op" => "add", "md" => "x"}]}, kid)
    refute r["ok"]
    assert r["text"] =~ "report_update refused, nothing changed"
    assert r["text"] =~ "add needs a kind"
    r = call(h, 5, "report_update", %{"ops" => [%{"op" => "add", "kind" => "claim", "text" => "x"}]}, kid)
    refute r["ok"]
    assert r["text"] =~ "a claim needs a label"
    refute call(h, 6, "report_update", %{}, kid)["ok"]
    assert Db.get(proj(h), "reports", kid)["rev"] == 3

    # figure attachment is uploaded to a blob
    Application.put_env(:polianka, :test_blob_store, ToolHost.store())
    on_exit(fn -> Application.delete_env(:polianka, :test_blob_store) end)
    File.write!(Path.join(folder, "fig.png"), "PNGDATA")

    r =
      call(
        h,
        7,
        "report_update",
        %{
          "ops" => [
            %{
              "op" => "add",
              "kind" => "figure",
              "attachment" => Path.join(folder, "fig.png"),
              "caption" => "c",
              "made_by" => "plot.py"
            }
          ]
        },
        kid,
        %{"cwd" => folder}
      )

    assert r["ok"], inspect(r)
    fig = Enum.find(Db.get(proj(h), "reports", kid)["report"]["blocks"], &(&1["kind"] == "figure"))
    assert fig["blob"] == :crypto.hash(:sha256, "PNGDATA") |> Base.encode16(case: :lower)

    assert call(h, 8, "hub_status", %{"status_detail" => "plotting", "next_step" => "write up"}, kid)["ok"]
    rep = Db.get(proj(h), "reports", kid)
    now = Enum.find(rep["report"]["blocks"], &(&1["id"] == "now"))
    assert {now["doing"], now["next"], rep["rev"]} == {"plotting", "write up", 4}

    # hub_status done: true declares the whole task finished; done: false takes it back
    refute Db.get(proj(h), "sessions", kid)["declared_done_at"]
    assert call(h, 9, "hub_status", %{"status_detail" => "all done", "done" => true}, kid)["ok"]
    assert Db.get(proj(h), "sessions", kid)["declared_done_at"]
    assert call(h, 10, "hub_status", %{"done" => false}, kid)["ok"]
    refute Db.get(proj(h), "sessions", kid)["declared_done_at"]
  end

  test "contact_parent to the topic manager goes through Root.Server.report (wake policy), fyi included, no raw follow_up",
       %{h: h} do
    me = self()

    fake =
      spawn(fn ->
        loop = fn loop ->
          receive do
            {:"$gen_call", from, {:report, r}} ->
              send(me, {:root_report, r})
              GenServer.reply(from, :ok)
              loop.(loop)
          end
        end

        loop.(loop)
      end)

    :persistent_term.put({Polianka.Root.Server, @topic}, fake)
    on_exit(fn -> :persistent_term.erase({Polianka.Root.Server, @topic}) end)
    kid = spawn_kid(h, 1, %{"name" => "kid"})
    _ = drain([])
    assert call(h, 2, "contact_parent", %{"reason" => "fyi", "message" => "halfway"}, kid)["ok"]
    assert_receive {:root_report, %{"reason" => "fyi", "fyi" => true, "takeaway" => "halfway", "name" => "kid"}}

    assert call(h, 3, "contact_parent", %{"reason" => "blocked", "message" => "need creds", "next" => "manager"}, kid)[
             "ok"
           ]

    assert_receive {:root_report, %{"reason" => "blocked", "fyi" => false, "next" => "manager"}}

    refute Enum.any?(
             drain([]),
             &(&1["session"] == @root and is_map(&1["rpc"]) and &1["rpc"]["message"] =~ "report from kid")
           )

    assert Enum.count(events(), &(&1["type"] == "session.reported")) >= 2
  end

  # every rpc pushed until 200 ms of quiet
  defp drain_all(acc) do
    receive do
      {:pushed, %{"cmd" => c}} -> drain_all([c | acc])
    after
      200 -> Enum.reverse(acc)
    end
  end

  defp drain(acc) do
    receive do
      {:pushed, %{"cmd" => %{"op" => "rpc"} = c}} -> drain([c | acc])
      {:pushed, _} -> drain(acc)
    after
      200 -> Enum.reverse(acc)
    end
  end

  test "a session's git commit joins its report's commits block, minor and deduped (C35)", %{h: h} do
    kid = spawn_kid(h, 1, %{"name" => "kid", "mode" => "build"})
    assert call(h, 3, "report_update", %{"commit" => %{"sha" => "abcdef1234567", "msg" => "fix parser"}}, kid)["ok"]
    rep = Db.get(proj(h), "reports", kid)
    assert rep["rev"] == 1
    blk = Enum.find(rep["report"]["blocks"], &(&1["kind"] == "commits"))
    assert blk["items"] == [%{"sha" => "abcdef1", "msg" => "fix parser"}]
    r = call(h, 4, "report_update", %{"commit" => %{"sha" => "abcdef1999999", "msg" => "again"}}, kid)
    assert r["details"]["noted"] == false

    assert Polianka.Session.Server.commit_call?(%{
             "name" => "bash",
             "input" => %{"command" => "git add -A && git commit -m x"}
           })

    refute Polianka.Session.Server.commit_call?(%{"name" => "bash", "input" => %{"command" => "git log"}})

    refute Polianka.Session.Server.commit_call?(%{
             "name" => "bash",
             "input" => %{"command" => "git commit"},
             "error" => "boom"
           })
  end

  test "hub_propose_roots: the card goes to the manager, which may approve it in bounds; children can't use it", %{
    h: h,
    folder: folder
  } do
    p = Path.join(folder, "sub/repo")
    kid = spawn_kid(h, 1, %{"name" => "kid"})
    r1 = call(h, 2, "hub_propose_roots", %{"paths" => [p], "why" => "x"}, kid)
    refute r1["ok"]
    assert inspect(r1) =~ "manager"
    r2 = call(h, 3, "hub_propose_roots", %{"paths" => ["relative/x"], "why" => "x"}, @root)
    refute r2["ok"]
    assert inspect(r2) =~ "absolute"
    r = call(h, 4, "hub_propose_roots", %{"paths" => [p, p], "why" => "sibling repos"}, @root)
    assert r["ok"], inspect(r)
    [id] = Regex.run(~r/a_[0-9a-z]+/i, r["text"])
    ask = Db.get(proj(h), "asks", id)
    assert ask["irreversible_class"] == "access" and ask["access"]["op"] == "project_roots"
    assert ask["access"]["paths"] == [p]
    assert Enum.map(ask["options"], & &1["id"]) == ["approve", "reject"]
    assert ask["body"] =~ p
    assert ask["access"]["route"] == "manager"
    assert call(h, 5, "hub_approve", %{"ask" => id, "option" => "approve"}, @root)["ok"]
  end

  test "hub_request_topic_access: manager-only, one card, irreversible classes and relative paths refused", %{
    h: h,
    folder: folder
  } do
    kid = spawn_kid(h, 1, %{"name" => "kid"})
    add = %{"jobs" => true, "network" => "on"}
    r1 = call(h, 2, "hub_request_topic_access", %{"add" => add, "why" => "x"}, kid)
    refute r1["ok"]
    assert inspect(r1) =~ "manager"

    for k <- ~w(upload publish data_delete) do
      rk = call(h, 3, "hub_request_topic_access", %{"add" => %{k => %{"hosts" => ["h"]}}, "why" => "x"}, @root)
      refute rk["ok"], k
      assert inspect(rk) =~ "one card per action"
    end

    r2 = call(h, 4, "hub_request_topic_access", %{"add" => add, "why" => ""}, @root)
    refute r2["ok"]
    r3 = call(h, 5, "hub_request_topic_access", %{"add" => %{"write" => ["rel/x"]}, "why" => "x"}, @root)
    refute r3["ok"]
    assert inspect(r3) =~ "absolute"
    r4 = call(h, 6, "hub_request_topic_access", %{"add" => %{}, "why" => "x"}, @root)
    refute r4["ok"]
    r5 = call(h, 7, "hub_request_topic_access", %{"add" => %{"read" => ["/etc"]}, "why" => "x"}, @root)
    assert r5["ok"] and r5["details"]["noop"]

    w = Path.join(folder, "other/**")
    r = call(h, 8, "hub_request_topic_access", %{"add" => Map.put(add, "write", [w]), "why" => "cluster runs"}, @root)
    assert r["ok"], inspect(r)
    [id] = Regex.run(~r/a_[0-9a-z]+/i, r["text"])
    ask = Db.get(proj(h), "asks", id)
    assert ask["irreversible_class"] == "access" and ask["access"]["op"] == "topic_grant"
    assert ask["access"]["proposed"]["jobs"] == true and ask["access"]["proposed"]["write"] == [w]
    assert ask["access"]["proposed"]["network"] == "on"
    assert Enum.map(ask["options"], & &1["id"]) == ["allow", "deny"]
    assert ask["blocking"] in [false, 0]

    # same ask again: no second card
    dup = call(h, 9, "hub_request_topic_access", %{"add" => add, "why" => "again"}, @root)
    assert dup["ok"] and dup["details"]["duplicate"]
    # a wider ask replaces the open card with one covering everything
    wide = call(h, 10, "hub_request_topic_access", %{"add" => %{"commit" => true}, "why" => "commits"}, @root)
    assert wide["ok"], inspect(wide)
    [id2] = Regex.run(~r/a_[0-9a-z]+/i, wide["text"])
    assert id2 != id
    ask2 = Db.get(proj(h), "asks", id2)
    assert ask2["access"]["proposed"]["commit"] == true and ask2["access"]["proposed"]["jobs"] == true
    assert Db.get(proj(h), "asks", id)["status"] != "open"

    # no broad write, so the wide card is inside the manager's bounds and it may allow it
    assert ask2["access"]["route"] == "manager"
    assert call(h, 11, "hub_approve", %{"ask" => id2, "option" => "allow"}, @root)["ok"]
  end

  test "a session's access request goes to the manager with no topic grant; one naming the hard floor is refused at once",
       %{
         h: h
       } do
    kid = spawn_kid(h, 31, %{"name" => "kid"})
    r = call(h, 32, "hub_access_request", %{"add" => %{"write" => ["/elsewhere/x/**"]}, "why" => "more"}, kid)
    assert r["ok"], inspect(r)
    id = r["details"]["ask"]
    assert Db.get(proj(h), "asks", id)["access"]["route"] == "manager"
    assert r["text"] =~ "is with your manager"
    # the manager's card is a muted line for Lili, not a card she must answer
    assert inbox_floor(h, id) == "fyi"

    # the hard floor is refused at request time: no card for the manager, none for Lili
    broad = call(h, 33, "hub_access_request", %{"add" => %{"write" => ["/**"]}, "why" => "everything"}, kid)
    refute broad["ok"]
    assert inspect(broad) =~ "hard floor"
  end

  test "the manager allows a routed session request with hub_approve; a hard-floor write is refused; no topic grant appears",
       %{
         h: h
       } do
    kid = spawn_kid(h, 41, %{"name" => "kid"})
    grants = length(Db.where(proj(h), "grants", fn _ -> true end))
    r = call(h, 42, "hub_access_request", %{"add" => %{"write" => ["/elsewhere/x/**"]}, "why" => "more"}, kid)
    id = r["details"]["ask"]

    ok = call(h, 43, "hub_approve", %{"ask" => id, "option" => "allow"}, @root)
    assert ok["ok"], inspect(ok)
    assert length(Db.where(proj(h), "grants", fn _ -> true end)) == grants

    broad = call(h, 44, "hub_access_request", %{"add" => %{"write" => ["/**"]}, "why" => "everything"}, kid)
    refute broad["ok"]
  end

  defp inbox_floor(h, ask_id) do
    rows = Polianka.Projection.rows(proj(h), "inbox_items")
    [row] = Enum.filter(rows, &(&1["source_id"] == ask_id))
    row["floor_priority"]
  end

  describe "slow file work parks the call instead of holding the handler" do
    # blobs go to their own store, which a test can freeze: the handler's store stays free
    setup %{tmp_dir: dir} do
      {:ok, blobs} =
        EventStore.start_link(
          path: Path.join(dir, "blobs.db"),
          name: nil,
          segment_ms: nil,
          disk_ms: nil,
          backup_hour: nil,
          lock_wait: 2_000
        )

      Application.put_env(:polianka, :test_blob_store, blobs)
      on_exit(fn -> Application.delete_env(:polianka, :test_blob_store) end)
      %{blobs: blobs}
    end

    test "a figure upload stuck on the blob store does not stall other sessions' calls", %{
      h: h,
      folder: folder,
      blobs: blobs
    } do
      kid = spawn_kid(h, 1, %{"name" => "kid"})
      png = Path.join(folder, "slow.png")
      File.write!(png, "PNGDATA")
      :ok = :sys.suspend(blobs)
      args = %{"ops" => [%{"op" => "add", "kind" => "figure", "attachment" => png, "caption" => "c", "made_by" => "x"}]}
      slow = Task.async(fn -> call(h, 2, "report_update", args, kid, %{"cwd" => folder}) end)
      # a retry of the same call joins it
      Process.sleep(100)
      dup = Task.async(fn -> call(h, 2, "report_update", args, kid, %{"cwd" => folder}) end)
      Process.sleep(100)
      refute Task.yield(slow, 0)

      # the handler is free: another call answers at once while the upload still waits on the blob store
      t0 = System.monotonic_time(:millisecond)
      assert call(h, 3, "hub_status", %{"status_detail" => "other work"}, @root)["ok"]
      assert System.monotonic_time(:millisecond) - t0 < 1_000
      refute Task.yield(slow, 0)

      :ok = :sys.resume(blobs)
      r = Task.await(slow, 10_000)
      assert r["ok"], inspect(r)
      assert Task.await(dup, 10_000) == r
      fig = Enum.find(Db.get(proj(h), "reports", kid)["report"]["blocks"], &(&1["kind"] == "figure"))
      assert fig["blob"] == :crypto.hash(:sha256, "PNGDATA") |> Base.encode16(case: :lower)
      # exactly one report revision for the retried call
      assert Db.get(proj(h), "reports", kid)["rev"] == 2
    end

    test "an attachment that cannot be read still updates the report without a blob", %{h: h, folder: folder} do
      kid = spawn_kid(h, 1, %{"name" => "kid"})

      args = %{
        "ops" => [
          %{
            "op" => "add",
            "kind" => "figure",
            "attachment" => Path.join(folder, "missing.png"),
            "caption" => "c",
            "made_by" => "x"
          }
        ]
      }

      r = call(h, 2, "report_update", args, kid)
      assert r["ok"], inspect(r)
      fig = Enum.find(Db.get(proj(h), "reports", kid)["report"]["blocks"], &(&1["kind"] == "figure"))
      assert is_nil(fig["blob"]) or fig["blob"] == ""
    end
  end
end
