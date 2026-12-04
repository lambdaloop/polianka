defmodule Polianka.Tools.Hub.LifecycleTest do
  # global :edge_core app env: not async
  use ExUnit.Case, async: false
  alias Polianka.Projection.Db
  alias Polianka.Projection.Inbox
  alias Polianka.Test.ToolHost
  alias PoliankaWeb.SidebarPrefs

  @moduletag :tmp_dir
  @topic "tp_life"
  @root "s_root"

  setup %{tmp_dir: dir} do
    # the fake edge never answers a resume: ToolHost shortens the 40 s host-answer window
    ToolHost.boot(dir)
    ToolHost.topic(@topic, @root, name: "send", folder: "/w")
    # stars are the real sidebar prefs in this topic's event store; the cache is per VM, so start clean
    SidebarPrefs.reset_cache()
    on_exit(&SidebarPrefs.reset_cache/0)
    %{h: @topic}
  end

  defp call(h, n, tool, args, from, extra \\ %{}), do: ToolHost.call(h, n, tool, args, from, extra)

  defp req(n), do: ToolHost.req(n)

  defp text(r), do: r["text"] || get_in(r, ["result", "text"]) || inspect(r)

  defp inject(h, type, payload, node) do
    ev = %{
      "id" => "ev_#{System.unique_integer([:positive])}",
      "type" => type,
      "node" => node,
      "ts" => "2024-11-21T00:00:00Z",
      "payload" => payload
    }

    {:ok, _} = Polianka.Topic.append(h, [ev])
  end

  defp status(h, sid), do: Db.get(ToolHost.projection(h), "sessions", sid)["status"]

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

    inject(
      h,
      "ask.created",
      %{
        "id" => "a_acc",
        "session" => @root,
        "node" => @root,
        "kind" => "question",
        "takeaway" => "start kid?",
        "status" => "open",
        "irreversible_class" => "access",
        "access" => %{"op" => "start", "session" => kid},
        "options" => []
      },
      @root
    )

    assert call(h, 2, "hub_kill", %{"id" => "kid"}, @root)["ok"]
    assert Db.get(ToolHost.projection(h), "asks", "a_acc")["status"] == "cancelled"
  end

  test "hub_kill refuses a non-descendant and unknown targets", %{h: h} do
    kid = child(h)
    refute call(h, 2, "hub_kill", %{"id" => @root}, kid)["ok"]
    refute call(h, 3, "hub_kill", %{"id" => "ghost"}, @root)["ok"]
    refute_receive {:pushed, %{"cmd" => %{"op" => "kill"}}}, 100
  end

  # a star goes through the real sidebar prefs (event store meta), the same call the sidebar's star makes
  defp star!(id) do
    assert %{starred: starred} = SidebarPrefs.toggle_star(id)
    assert id in starred
  end

  @lili_words %{"last_human" => %{"text" => "ok mark it done", "at" => "2024-11-20T00:00:01Z"}}

  # kid (child of root) with a starred child grand; hub_spawn is manager-only, so the grandchild is
  # recorded the way a spawn records it (a session.spawned event with its parent link)
  defp starred_grandchild!(h) do
    parent = child(h)
    grand = "s_grand"

    {:ok, _} =
      Polianka.Topic.append(h, [
        %{
          "id" => "ev_grand",
          "type" => "session.spawned",
          "ts" => "2024-11-21T00:00:00Z",
          "node" => grand,
          "payload" => %{
            "session" => %{
              "id" => grand,
              "name" => "grand",
              "parent" => parent,
              "topic" => h,
              "depth" => 2,
              "status" => "idle",
              "created_at" => "2024-11-21T00:00:00Z"
            }
          }
        }
      ])

    star!(grand)
    {parent, grand}
  end

  test "a starred session is Lili's: the manager cannot complete or archive it, even with her words", %{h: h} do
    kid = child(h)
    star!(kid)
    r = call(h, 2, "hub_session", %{"op" => "complete", "name" => "kid"}, @root, @lili_words)
    refute r["ok"]
    assert text(r) =~ "kid is starred"
    assert text(r) =~ "only Lili can complete it"
    refute_receive {:pushed, %{"cmd" => %{"op" => "complete_session"}}}, 100
    refute status(h, kid) == "complete"

    r = call(h, 3, "hub_session", %{"op" => "archive", "name" => "kid"}, @root, @lili_words)
    refute r["ok"]
    assert text(r) =~ "only Lili can archive it"
  end

  test "Lili's own complete of a starred session still goes through", %{h: h} do
    kid = child(h)
    star!(kid)
    r = call(h, 2, "hub_session", %{"op" => "complete", "name" => "kid", "outcome" => "shipped"}, @root, @human)
    assert r["ok"], inspect(r)
    assert text(r) =~ "✔ kid marked complete: shipped"
    assert_receive {:pushed, %{"cmd" => %{"op" => "complete_session", "session" => ^kid}}}
    assert status(h, kid) == "complete"
  end

  test "hub_kill refuses a starred session", %{h: h} do
    kid = child(h)
    star!(kid)
    r = call(h, 2, "hub_kill", %{"id" => "kid"}, @root)
    refute r["ok"]
    assert text(r) =~ "kid is starred"
    refute_receive {:pushed, %{"cmd" => %{"op" => "kill"}}}, 100
    refute status(h, kid) in ["stopped", "killed"]
  end

  test "a stop cascade skips a starred child and names it as kept running", %{h: h} do
    {parent, grand} = starred_grandchild!(h)
    r = call(h, 3, "hub_kill", %{"id" => "kid"}, @root)
    assert r["ok"], inspect(r)
    assert text(r) =~ "Stopped kid. Kept running (starred): grand."
    assert_receive {:pushed, %{"cmd" => %{"op" => "kill", "session" => ^parent}}}
    refute_receive {:pushed, %{"cmd" => %{"op" => "kill", "session" => ^grand}}}, 100
    assert status(h, parent) in ["stopped", "killed"]
    refute status(h, grand) in ["stopped", "killed"]
  end

  test "a complete cascade skips a starred child and names it as kept running", %{h: h} do
    {parent, grand} = starred_grandchild!(h)
    r = call(h, 3, "hub_session", %{"op" => "complete", "name" => "kid"}, @root, @human)
    assert r["ok"], inspect(r)
    assert text(r) =~ "Kept running (starred): grand."
    assert_receive {:pushed, %{"cmd" => %{"op" => "complete_session", "session" => ^parent}}}
    refute_receive {:pushed, %{"cmd" => %{"op" => "complete_session", "session" => ^grand}}}, 100
    assert status(h, parent) == "complete"
    refute status(h, grand) == "complete"
  end

  test "hub_session complete needs Lili's words; then completes and reopens", %{h: h} do
    kid = child(h)
    r = call(h, 2, "hub_session", %{"op" => "complete", "name" => "kid"}, @root)
    refute r["ok"]
    assert text(r) =~ "only Lili marks sessions complete"

    r =
      call(h, 3, "hub_session", %{"op" => "complete", "name" => "kid", "outcome" => "shipped"}, @root, %{
        "last_human" => %{"text" => "ok mark it done", "at" => "2024-11-20T00:00:01Z"}
      })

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
    r =
      call(h, n, "hub_session", %{"op" => "complete", "name" => "kid"}, @root, %{
        "last_human" => %{"text" => "ok mark it done", "at" => "2024-11-20T00:00:01Z"}
      })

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

    r =
      call(h, 2, "hub_session", %{"op" => "complete", "name" => "kid"}, @root, %{
        "last_human" => %{"text" => "mark stuff done", "at" => 10_000},
        "last_settled_at" => 9_999
      })

    assert r["ok"], inspect(r)
  end

  test "hub_session archive is manager only and validates op", %{h: h} do
    kid = child(h)
    refute call(h, 2, "hub_session", %{"op" => "archive", "name" => "kid"}, kid, @human)["ok"]
    refute call(h, 3, "hub_session", %{"op" => "explode", "name" => "kid"}, @root, @human)["ok"]
    r = call(h, 4, "hub_session", %{"op" => "archive", "name" => "kid"}, @root, @human)
    assert r["ok"], inspect(r)
    assert text(r) =~ "kid archived."
    assert Db.get(ToolHost.projection(h), "sessions", kid)["archived_at"]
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

    gate = %{
      "fingerprint" => "fp1",
      "classes" => ["upload"],
      "hosts" => ["example.org"],
      "allows" => "upload to example.org"
    }

    inject(
      h,
      "ask.created",
      %{
        "id" => "ask_g",
        "node" => kid,
        "session" => kid,
        "irreversible_class" => "upload",
        "gate" => gate,
        "options" => [%{"id" => "approve"}, %{"id" => "reject"}],
        "takeaway" => "upload?"
      },
      kid
    )

    # grant_ options are never delegated
    r = call(h, 4, "hub_approve", %{"ask" => "ask_g", "option" => "grant_always"}, @root)
    refute r["ok"]
    assert text(r) =~ "not delegated"
    r = call(h, 5, "hub_approve", %{"for" => "kid", "option" => "reject"}, @root)
    assert r["ok"], inspect(r)
    assert text(r) =~ "Declined"
    assert_receive {:pushed, %{"cmd" => %{"op" => "answer_ask", "ask" => "ask_g", "option" => "reject"}}}
  end

  test "hub_delegate checks extra paths and jobs against Lili's own words, not the agent's quote", %{h: h} do
    _kid = child(h)
    lili = Map.put(@human, "last_human", %{"text" => "let the manager handle kid", "at" => 1})
    args = %{"sessions" => ["kid"], "extra_paths" => ["/a/b/proj"], "quote" => "she said /a/b/proj", "hours" => 2}
    r = call(h, 2, "hub_delegate", args, @root, lili)
    refute r["ok"], inspect(r)
    assert text(r) =~ "her quote must mention /a/b/proj"
    r = call(h, 3, "hub_delegate", %{args | "extra_paths" => []} |> Map.put("jobs", true), @root, lili)
    refute r["ok"], inspect(r)
    assert text(r) =~ "must mention jobs"
    said = Map.put(@human, "last_human", %{"text" => "also /a/b/proj and the cluster jobs", "at" => 1})
    r = call(h, 4, "hub_delegate", Map.put(args, "jobs", true), @root, said)
    assert r["ok"], inspect(r)
  end

  test "hub_delegate refuses home, shallow, relative and too many extra_paths (delegation.ts:61-64)", %{h: h} do
    _kid = child(h)
    home = System.get_env("HOME")

    d = fn n, paths, quote ->
      text(
        call(h, n, "hub_delegate", %{"sessions" => ["kid"], "extra_paths" => paths, "quote" => quote}, @root, @human)
      )
    end

    for {p, n} <- Enum.with_index(["/", "/data", "/a/b", home, "rel/x/y", "/a/b/../c", "/a/b/*"], 2) do
      assert d.(n, [p], "use #{p}") =~ "must be an absolute folder at least 3 levels deep", p
    end

    many = for i <- 1..11, do: "/a/b/c#{i}"
    assert d.(20, many, Enum.join(many, " ")) =~ "up to 10 absolute folders"
    names = for i <- 1..21, do: "k#{i}"

    assert text(call(h, 21, "hub_delegate", %{"sessions" => names, "quote" => "x"}, @root, @human)) =~
             "up to 20 session names"

    assert d.(22, ["/a/b/proj/"], "also /a/b/proj") =~ "Delegation D"
  end

  test "hub_approve without a delegation stays Lili's", %{h: h} do
    kid = child(h)

    inject(
      h,
      "ask.created",
      %{
        "id" => "ask_x",
        "node" => kid,
        "session" => kid,
        "irreversible_class" => "upload",
        "gate" => %{"fingerprint" => "f"}
      },
      kid
    )

    r = call(h, 2, "hub_approve", %{"ask" => "ask_x", "option" => "reject"}, @root)
    refute r["ok"]
    assert text(r) =~ "no delegation is active"
    refute call(h, 3, "hub_approve", %{"ask" => "nope", "option" => "reject"}, @root)["ok"]
  end

  # Lili 2026-12-03: every broker card goes to its topic's manager, with no delegation and no topic grant; past the
  # hard floor the manager may only decline, and a session-start card is still Lili's
  defp broker_card(h, id, kid, extra) do
    inject(
      h,
      "ask.created",
      Map.merge(
        %{
          "id" => id,
          "node" => kid,
          "session" => kid,
          "status" => "open",
          "irreversible_class" => "jobs",
          "argv" => ["sbatch", "job.sh"],
          "cwd" => "/w",
          "options" => [%{"id" => "once"}, %{"id" => "deny"}]
        },
        extra
      ),
      kid
    )
  end

  test "a broker card with no route, delegation or topic grant is the manager's to answer", %{h: h} do
    kid = child(h)
    # as an old or class-less request made it: no "route" field at all
    broker_card(h, "br_nr1", kid, %{})
    r = call(h, 2, "hub_approve", %{"ask" => "br_nr1", "option" => "once"}, @root)
    assert r["ok"], inspect(r)
    refute text(r) =~ "stays Lili"

    broker_card(h, "br_nr2", kid, %{})
    assert call(h, 3, "hub_approve", %{"ask" => "br_nr2", "option" => "deny"}, @root)["ok"]
  end

  test "a broker card past the hard floor can only be declined, and says why, not that it is Lili's", %{h: h} do
    kid = child(h)
    broker_card(h, "br_fl1", kid, %{"route" => "manager", "cwd" => Polianka.Config.get(:data_dir)})
    r = call(h, 2, "hub_approve", %{"ask" => "br_fl1", "option" => "once"}, @root)
    refute r["ok"]
    assert text(r) =~ "refused"
    refute text(r) =~ "stays Lili"
    assert call(h, 3, "hub_approve", %{"ask" => "br_fl1", "option" => "deny"}, @root)["ok"]
  end

  # a builder's non-blocking "small fix started" card is a spec decision: the manager answers it, never a card for Lili
  defp small_fix_card(h, id, kid) do
    inject(
      h,
      "ask.created",
      %{
        "id" => id,
        "node" => kid,
        "session" => kid,
        "status" => "open",
        "blocking" => false,
        "gate" => %{"module" => "spec", "fast" => true},
        "options" => [%{"id" => "approve"}, %{"id" => "reject"}]
      },
      kid
    )
  end

  test "a small-fix review card is the manager's to answer, with no delegation", %{h: h} do
    kid = child(h)
    small_fix_card(h, "a_sf1", kid)
    proj = ToolHost.projection(h)
    assert Inbox.manager_routed?(Db.get(proj, "asks", "a_sf1"))
    r = call(h, 2, "hub_approve", %{"ask" => "a_sf1", "option" => "approve"}, @root)
    assert r["ok"], inspect(r)
    refute text(r) =~ "stays Lili"
    refute text(r) =~ "no delegation is active"
  end

  test "a session-start card still reaches Lili, not the manager", %{h: h} do
    kid = child(h)

    inject(
      h,
      "ask.created",
      %{
        "id" => "a_start",
        "node" => kid,
        "session" => kid,
        "status" => "open",
        "irreversible_class" => "access",
        "access" => %{"op" => "start", "session" => kid},
        "options" => [%{"id" => "start"}, %{"id" => "cancel"}]
      },
      kid
    )

    proj = ToolHost.projection(h)
    refute Inbox.manager_routed?(Db.get(proj, "asks", "a_start"))
    r = call(h, 2, "hub_approve", %{"ask" => "a_start", "option" => "start"}, @root)
    refute r["ok"]
  end

  test "B30: scoped delegation accepts deletes inside the session's access globs; dynamic only when sandboxed", %{h: h} do
    kid = child(h)
    proj = ToolHost.projection(h)
    assert Db.get(proj, "sessions", kid)
    inject(h, "session.access_changed", %{"node" => kid, "access" => %{"write" => ["./out/**"]}}, kid)

    assert text(
             call(
               h,
               2,
               "hub_delegate",
               %{"sessions" => ["kid"], "classes" => ["data_delete"], "quote" => "manager handles kid", "hours" => 2},
               @root,
               @human
             )
           ) =~ "Delegation D"

    mk = fn id, targets ->
      inject(
        h,
        "ask.created",
        %{
          "id" => id,
          "node" => kid,
          "session" => kid,
          "irreversible_class" => "data_delete",
          "gate" => %{"fingerprint" => "f" <> id, "classes" => ["data_delete"], "targets" => targets},
          "options" => [%{"id" => "approve"}, %{"id" => "reject"}],
          "takeaway" => "rm?"
        },
        kid
      )
    end

    mk.("ask_a", ["/w/out/x.txt"])
    r = call(h, 3, "hub_approve", %{"ask" => "ask_a", "option" => "approve"}, @root)
    assert r["ok"], inspect(r)
    mk.("ask_b", ["/w/src/x.txt"])
    refute call(h, 4, "hub_approve", %{"ask" => "ask_b", "option" => "approve"}, @root)["ok"]
    mk.("ask_d", ["/w/out/../src/x.txt"])
    refute call(h, 7, "hub_approve", %{"ask" => "ask_d", "option" => "approve"}, @root)["ok"]
    mk.("ask_c", ["(unknown)"])
    refute call(h, 5, "hub_approve", %{"ask" => "ask_c", "option" => "approve"}, @root)["ok"]
    inject(h, "sandbox.changed", %{"node" => kid, "state" => "on"}, kid)
    assert call(h, 6, "hub_approve", %{"ask" => "ask_c", "option" => "approve"}, @root)["ok"]
  end

  test "the manager may approve a declared action card of its own topic, never a standing grant", %{h: h} do
    kid = child(h)

    inject(
      h,
      "ask.created",
      %{
        "id" => "ask_act",
        "node" => kid,
        "session" => kid,
        "irreversible_class" => "action",
        "route" => "manager",
        "gate" => %{"fingerprint" => "fa", "classes" => ["action"], "targets" => ["deploy"]},
        "options" => [%{"id" => "approve"}, %{"id" => "reject"}],
        "takeaway" => "run deploy"
      },
      kid
    )

    refute call(h, 8, "hub_approve", %{"ask" => "ask_act", "option" => "grant_topic"}, @root)["ok"]
    r = call(h, 9, "hub_approve", %{"ask" => "ask_act", "option" => "approve"}, @root)
    assert r["ok"], inspect(r)
    refute text(r) =~ "may only decline", inspect(r)
    refute text(r) =~ "standing grant covers", inspect(r)
  end
end
