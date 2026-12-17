defmodule Polianka.ToolsTest do
  use ExUnit.Case, async: true
  alias Polianka.Tools
  alias Polianka.Tools.{Defs, Id}

  defp ctx(extra \\ %{}) do
    me = self()

    Map.merge(
      %{
        session_id: "s_1",
        topic: "t",
        cwd: "/w",
        outbox: fn f ->
          send(me, {:outbox, f})
          :ok
        end
      },
      extra
    )
  end

  describe "defs" do
    test "§4.1 order first, pruned tools absent, everything has a schema" do
      assert Enum.take(Defs.names(), 10) ==
               ~w(hub_status hub_send hub_watch hub_note contact_parent hub_worktree hub_spawn report_update hub_spec hub_claim)

      for p <- Defs.pruned(), do: refute(p in Defs.names())
      assert length(Defs.names()) == 48 - length(Defs.pruned())

      for s <- Tools.specs() do
        assert s["parameters"]["type"] == "object"
        assert is_binary(s["description"])
      end
    end

    test "hub_action_cancel: defined for the manager exactly as it is routed (still-open #13)" do
      refute "hub_action_cancel" in Defs.pruned()
      assert Defs.get("hub_action_cancel")["name"] == "hub_action_cancel"
      assert "hub_action_cancel" in Defs.names_for("manager")
      assert Enum.any?(Tools.specs("manager"), &(&1["name"] == "hub_action_cancel"))
    end

    test "one list for every role: no role filtering, pruned tools stay out" do
      worker = Defs.names_for("worker")
      assert "hub_worktree" in worker
      assert "hub_spawn" in worker
      assert worker == Defs.names_for("manager")
      refute "hub_rule" in Defs.names_for("manager")
    end
  end

  describe "hub_claim / hub_note" do
    test "hub_note is one line and becomes a fyi post" do
      assert {:ok, "hub_post", %{"takeaway" => "plan: run it", "level" => "fyi"}, nil} =
               Tools.canonical("hub_note", %{"text" => "  plan:  run it "})

      assert {:error, "hub_note: text is" <> _} = Tools.canonical("hub_note", %{"text" => String.duplicate("x", 201)})
      assert {:error, _} = Tools.canonical("hub_note", %{})
    end

    test "a claim with no evidence is stored as a note and says so" do
      assert {:ok, "hub_post", %{"takeaway" => "k=6 wins"}, hint} =
               Tools.canonical("hub_claim", %{"text" => "k=6 wins"})

      assert hint =~ "stored as a note"
    end

    test "a claim with evidence becomes hub_result; revises and ruled_out map to the claim fields" do
      assert {:ok, "hub_result", a, nil} =
               Tools.canonical("hub_claim", %{
                 "text" => "k=6 wins",
                 "media" => [%{"path" => "a.png"}],
                 "revises" => "r_1",
                 "change" => "narrowed",
                 "reason" => "only 3D",
                 "refs" => ["r_9"]
               })

      assert a["claim_id"] == "r_1" and a["version_kind"] == "narrowed" and a["reason"] == "only 3D"
      assert a["title"] == "k=6 wins" and a["attachments"] == [%{"path" => "a.png"}]
      assert a["evidence"] == [%{"type" => "result", "ref" => "r_9"}]

      assert {:ok, "hub_result", b, nil} =
               Tools.canonical("hub_claim", %{
                 "text" => "PCA fails",
                 "markdown" => "# why",
                 "ruled_out" => true,
                 "reason" => "no separation"
               })

      assert b["state"] == "ruled_out" and b["reason"] == "no separation"
    end

    test "a ruled-out claim without media is still a claim, and refs without evidence are called out" do
      assert {:ok, "hub_result", a, nil} =
               Tools.canonical("hub_claim", %{"text" => "PCA fails", "ruled_out" => true, "reason" => "no separation"})

      assert a["state"] == "ruled_out" and a["reason"] == "no separation"

      assert {:ok, "hub_post", _, hint} = Tools.canonical("hub_claim", %{"text" => "k=6", "refs" => ["r_9"]})
      assert hint =~ "stored as a note" and hint =~ "refs were not recorded"
    end

    test "revises needs a reason; text is required" do
      assert {:error, "hub_claim: reason is required" <> _} =
               Tools.canonical("hub_claim", %{"text" => "x", "revises" => "r_1", "media" => [1]})

      assert {:error, "hub_claim: text is required"} = Tools.canonical("hub_claim", %{})
    end

    test "old names pass through unchanged" do
      assert {:ok, "hub_post", %{"x" => 1}, nil} = Tools.canonical("hub_post", %{"x" => 1})
    end
  end

  describe "writes" do
    test "return at once with the ULID; the outbox gets a valid ToolReqFrame" do
      assert {:ok, %{"details" => %{"id" => id, "queued" => true}}} =
               Tools.call(ctx(), "hub_post", %{"takeaway" => "x", "level" => "milestone"})

      assert_received {:outbox, frame}
      assert frame["req_id"] == id
      assert String.length(id) == 26
      assert frame["tool"] == "hub_post" and frame["session_id"] == "s_1" and frame["cwd"] == "/w"
      assert :ok = Polianka.Protocol.validate("ToolReqFrame", frame)
    end

    @tag :tmp_dir
    test "local-path attachments: resolved, stat'd, uploaded as blobs; config dir and missing refused", %{tmp_dir: d} do
      d = Polianka.TestPaths.real(d)
      File.write!(Path.join(d, "plot.png"), "PNG")
      cfg = Path.join(d, "cfg")
      File.mkdir_p!(cfg)
      File.write!(Path.join(cfg, "token"), "secret")
      File.ln_s!(Path.join(cfg, "token"), Path.join(d, "sneaky.txt"))
      me = self()

      put = fn b ->
        send(me, {:blob, b})
        {:ok, %{"sha256" => "abc", "size" => byte_size(b)}}
      end

      c = ctx(%{cwd: d, config_dir: cfg, put_blob: put})

      assert {:ok, _} =
               Tools.call(c, "hub_post", %{
                 "takeaway" => "x",
                 "level" => "fyi",
                 "attachments" => [%{"path" => "@plot.png", "caption" => "c"}, %{"url" => "https://e.x"}]
               })

      assert_received {:blob, "PNG"}
      assert_received {:outbox, f}

      assert [
               %{
                 "blob" => "sha256:abc",
                 "kind" => "image",
                 "mime" => "image/png",
                 "bytes" => 3,
                 "name" => "plot.png",
                 "local_path" => lp
               },
               %{"kind" => "link"}
             ] = f["args"]["attachments"]

      assert lp == Path.join(d, "plot.png")

      assert {:error, "attachment_refused:" <> _} =
               Tools.call(c, "hub_post", %{
                 "takeaway" => "x",
                 "level" => "fyi",
                 "attachments" => [%{"path" => "sneaky.txt"}]
               })

      assert {:error, "attachment_refused:" <> _} =
               Tools.call(c, "hub_post", %{
                 "takeaway" => "x",
                 "level" => "fyi",
                 "attachments" => [%{"path" => Path.join(cfg, "token")}]
               })

      assert {:error, "attachment_missing:nope.png"} =
               Tools.call(c, "hub_post", %{
                 "takeaway" => "x",
                 "level" => "fyi",
                 "attachments" => [%{"path" => "nope.png"}]
               })

      refute_received {:outbox, _}
    end

    test "invalid args are refused before the outbox" do
      assert {:error, "hub_post: $: missing takeaway"} = Tools.call(ctx(), "hub_post", %{})

      assert {:error, "hub_status: $.quiet: expected boolean"} =
               Tools.call(ctx(), "hub_status", %{"quiet" => "y"})

      refute_received {:outbox, _}
    end

    test "unknown and pruned tools" do
      assert {:error, "unknown tool nope"} = Tools.call(ctx(), "nope", %{})

      assert {:error, "unknown tool hub_treevee"} =
               Tools.call(ctx(), "hub_treevee", %{"op" => "x"})
    end

    test "outbox failure or crash is an error, never a raise" do
      assert {:error, "outbox: " <> _} =
               Tools.call(ctx(%{outbox: fn _ -> {:error, :disk} end}), "hub_status", %{})

      assert {:error, "outbox: boom"} =
               Tools.call(ctx(%{outbox: fn _ -> raise "boom" end}), "hub_status", %{})
    end

    test "ctx contract checked" do
      assert {:error, "ctx: outbox missing"} =
               Tools.call(Map.delete(ctx(), :outbox), "hub_status", %{})

      assert {:error, "ctx: session_id missing"} =
               Tools.call(Map.delete(ctx(), :session_id), "hub_status", %{})
    end
  end

  describe "reads" do
    test "cache hit carries its age" do
      c = ctx(%{cache: fn "hub_list", %{} -> {:ok, [%{"name" => "a"}], 1234} end})

      assert {:ok, %{"details" => %{"age_ms" => 1234, "source" => "cache", "data" => [_]}}} =
               Tools.call(c, "hub_list", %{})

      refute_received {:outbox, _}
    end

    test "miss goes to core; no core is an error" do
      c =
        ctx(%{
          cache: fn _, _ -> :miss end,
          core: fn %{"tool" => "ledger_query"}, 12_000 -> {:ok, %{"n" => 0}} end
        })

      assert {:ok, %{"details" => %{"source" => "core", "data" => %{"n" => 0}}}} =
               Tools.call(c, "ledger_query", %{})

      assert {:error, "hub_results: core unavailable"} = Tools.call(ctx(), "hub_results", %{})
    end

    test "B229: the core call gets a longer timeout than the reply budget" do
      me = self()

      c =
        ctx(%{
          cache: fn _, _ -> :miss end,
          budget_ms: 700,
          core: fn _, timeout ->
            send(me, {:core_timeout, timeout})
            {:ok, %{"n" => 0}}
          end
        })

      assert {:ok, _} = Tools.call(c, "ledger_query", %{})
      assert_received {:core_timeout, t}
      assert t > 700
    end

    test "hub_spec runs on the edge (Tools.Files), never queued" do
      c = ctx(%{})
      r = Tools.call(c, "hub_spec", %{"op" => "status"})
      refute match?({:ok, %{"details" => %{"queued" => true}}}, r)
      r = Tools.call(c, "hub_spec", %{"op" => "draft", "title" => "x"})
      refute match?({:ok, %{"details" => %{"queued" => true}}}, r)
    end
  end

  describe "routed tools" do
    test "hub_worktree and hub_git go to the worktree callback" do
      me = self()

      c =
        ctx(%{
          worktree: fn a ->
            send(me, {:wt, a})
            {:ok, %{"path" => "dev/worktrees/x"}}
          end
        })

      assert {:ok, %{"details" => %{"data" => %{"path" => _}}}} =
               Tools.call(c, "hub_worktree", %{"op" => "create", "name" => "x"})

      assert_received {:wt, %{"op" => "create"}}
      assert {:ok, _} = Tools.call(c, "hub_git", %{"op" => "read", "args" => ["log"]})
      assert_received {:wt, %{"git" => true, "op" => "read"}}

      assert {:error, "hub_worktree: not available on this edge"} =
               Tools.call(ctx(), "hub_worktree", %{"op" => "list"})
    end

    test "hub_spawn: spawn callback, else core" do
      c = ctx(%{spawn: fn %{"name" => "kid"} -> {:ok, %{"session" => "s_2"}} end})

      assert {:ok, %{"details" => %{"data" => %{"session" => "s_2"}}}} =
               Tools.call(c, "hub_spawn", %{"name" => "kid", "task" => "t"})

      c2 = ctx(%{core: fn %{"tool" => "hub_spawn"}, _ -> {:error, "remote down"} end})
      assert {:error, "hub_spawn: remote down"} = Tools.call(c2, "hub_spawn", %{"name" => "kid"})
    end

    test "hub_spawn and hub_send check a named model against jcode's list before anything starts" do
      me = self()
      list = [%{"provider" => "anthropic", "id" => "claude-sonnet-5-5"}]

      c =
        ctx(%{
          catalog: fn -> {:ok, list} end,
          core: fn req, _ ->
            send(me, {:core, req})
            {:ok, %{}}
          end
        })

      assert {:ok, _} = Tools.call(c, "hub_spawn", %{"name" => "kid", "task" => "t", "model" => "sonnet"})
      assert_received {:core, %{"models" => ^list}}

      c2 =
        ctx(%{
          catalog: fn -> {:error, "jcode did not list its models"} end,
          core: fn _, _ ->
            send(me, :core_called)
            {:ok, %{}}
          end
        })

      assert {:error, "hub_spawn: cannot check model \"sonnet\": jcode did not list its models; nothing was started"} =
               Tools.call(c2, "hub_spawn", %{"name" => "kid", "task" => "t", "model" => "sonnet"})

      assert {:error, "hub_send: cannot check model \"sonnet\": jcode did not list its models; nothing was sent"} =
               Tools.call(c2, "hub_send", %{"to" => "kid", "text" => "hi", "model" => "sonnet"})

      refute_received :core_called

      # no model named: jcode is not asked, the default applies as before
      c3 =
        ctx(%{
          catalog: fn ->
            send(me, :catalog_called)
            {:ok, list}
          end,
          core: fn _, _ -> {:ok, %{}} end
        })

      assert {:ok, _} = Tools.call(c3, "hub_spawn", %{"name" => "kid", "task" => "t"})
      refute_received :catalog_called
    end

    test "blocking and non-blocking asks both answer from core; only without core is the ask queued" do
      c = ctx(%{core: fn %{"tool" => "hub_ask"}, _ -> {:ok, %{"ask" => "a_1"}} end})

      assert {:ok, %{"details" => %{"data" => %{"ask" => "a_1"}}}} =
               Tools.call(c, "hub_ask", %{"takeaway" => "q", "blocking" => true})

      assert {:ok, %{"details" => %{"data" => %{"ask" => "a_1"}}}} =
               Tools.call(c, "hub_ask", %{"takeaway" => "q"})

      refute_received {:outbox, _}

      assert {:ok, %{"details" => %{"queued" => true}}} =
               Tools.call(ctx(), "hub_ask", %{"takeaway" => "q"})
    end

    test "a refused non-blocking ask or cancel tells the agent why, it is not 'queued'" do
      c = ctx(%{core: fn _, _ -> {:error, "hub_ask: questions[1].options: give 2-5 options"} end})

      assert {:error, "hub_ask: questions[1].options: give 2-5 options"} =
               Tools.call(c, "hub_ask", %{"takeaway" => "q"})

      c2 = ctx(%{core: fn _, _ -> {:error, "no open ask"} end})

      assert {:error, "hub_ask_cancel: no open ask"} =
               Tools.call(c2, "hub_ask_cancel", %{"id" => "a_x", "reason" => "r"})

      refute_received {:outbox, _}
    end

    test "hub_watch uses local Watches when present" do
      c = ctx(%{watch: fn _ -> {:ok, %{"first_check" => "running"}} end})

      args = %{
        "name" => "w",
        "check" => "true",
        "done_when" => %{"exit_code" => 0},
        "wake" => "go"
      }

      assert {:ok, %{"details" => %{"data" => %{"first_check" => "running"}}}} =
               Tools.call(c, "hub_watch", args)

      assert {:ok, %{"details" => %{"queued" => true}}} = Tools.call(ctx(), "hub_watch", args)
    end

    test "hub_send and contact_parent go through core synchronously; queued only without core" do
      me = self()

      c =
        ctx(%{
          core: fn %{"tool" => t} = f, _ ->
            send(me, {:core, f})
            {:ok, %{"text" => "Delivered to kid.", "to" => t}}
          end
        })

      assert {:ok, %{"text" => "Delivered to kid."}} = Tools.call(c, "hub_send", %{"to" => "kid", "text" => "hi"})
      assert_received {:core, %{"tool" => "hub_send"}}
      refute_received {:outbox, _}
      c2 = ctx(%{core: fn _, _ -> {:error, "unknown target nobody"} end})

      assert {:error, "hub_send: unknown target nobody"} =
               Tools.call(c2, "hub_send", %{"to" => "nobody", "text" => "hi"})

      assert {:ok, %{"text" => "Delivered to kid."}} =
               Tools.call(c, "contact_parent", %{"reason" => "done", "message" => "x"})

      assert {:ok, %{"details" => %{"queued" => true}}} =
               Tools.call(ctx(), "hub_send", %{"to" => "kid", "text" => "hi"})

      c3 = ctx(%{core: fn _, _ -> {:error, :offline} end})
      assert {:ok, %{"details" => %{"queued" => true}}} = Tools.call(c3, "hub_send", %{"to" => "kid", "text" => "hi"})
    end

    test "lifecycle tools are answered by core with the turn's actor and Lili's words" do
      me = self()

      c =
        ctx(%{
          actor: "human",
          last_human: %{"text" => "done"},
          core: fn f, _ ->
            send(me, {:core, f})
            {:ok, %{"text" => "Stopped kid."}}
          end
        })

      for {t, a} <- [{"hub_kill", %{"id" => "kid"}}, {"hub_session", %{"op" => "complete", "name" => "kid"}}] do
        assert {:ok, %{"text" => "Stopped kid."}} = Tools.call(c, t, a)
        assert_received {:core, %{"tool" => ^t, "actor" => "human", "last_human" => %{"text" => "done"}}}
      end

      refute_received {:outbox, _}
      assert {:error, "hub_kill: core unavailable" <> _} = Tools.call(ctx(), "hub_kill", %{"id" => "kid"})
      refute_received {:outbox, _}
    end

    test "edge-only tools with no route here are refused, not queued" do
      assert {:error, "hub_action_cancel: not available on this host yet" <> _} =
               Tools.call(ctx(), "hub_action_cancel", %{"id" => "x", "reason" => "x"})

      refute_received {:outbox, _}
    end
  end

  describe "10 s budget (§13a)" do
    test "slow work returns a handle, then wakes exactly once" do
      me = self()

      c =
        ctx(%{
          budget_ms: 50,
          worktree: fn _ ->
            Process.sleep(150)
            {:ok, "landed"}
          end,
          wake: fn h, r -> send(me, {:wake, h, r}) end
        })

      assert {:ok, %{"details" => %{"pending" => "h_" <> _ = h}}} =
               Tools.call(c, "hub_worktree", %{"op" => "land"})

      assert_receive {:wake, ^h, {:ok, %{"text" => "landed"}}}, 1000
      refute_receive _, 200
    end

    test "fast work never wakes and leaves no stray messages" do
      me = self()

      c =
        ctx(%{
          budget_ms: 1000,
          worktree: fn _ -> {:ok, "x"} end,
          wake: fn h, r -> send(me, {:wake, h, r}) end
        })

      for _ <- 1..50,
          do: assert({:ok, %{"text" => "x"}} = Tools.call(c, "hub_worktree", %{"op" => "list"}))

      refute_receive _, 100
    end

    test "race at the budget edge: exactly one of reply or wake" do
      me = self()

      for i <- 1..60 do
        c =
          ctx(%{
            budget_ms: 5,
            worktree: fn _ ->
              Process.sleep(rem(i, 10))
              {:ok, "r"}
            end,
            wake: fn h, _ -> send(me, {:wake, h}) end
          })

        case Tools.call(c, "hub_worktree", %{"op" => "list"}) do
          {:ok, %{"text" => "r"}} -> refute_receive {:wake, _}, 20
          {:ok, %{"details" => %{"pending" => h}}} -> assert_receive {:wake, ^h}, 500
        end
      end

      refute_receive _, 50
    end

    test "a crashing callback is an error" do
      c = ctx(%{worktree: fn _ -> exit(:kaboom) end})

      assert {:error, "hub_worktree: exit: :kaboom"} =
               Tools.call(c, "hub_worktree", %{"op" => "list"})
    end
  end

  test "to_res_frame produces valid ToolResFrames" do
    ok = Tools.to_res_frame("r1", {:ok, %{"text" => "t", "details" => %{"a" => 1}}})
    er = Tools.to_res_frame("r1", {:error, "bad"})
    assert :ok = Polianka.Protocol.validate("ToolResFrame", ok)
    assert :ok = Polianka.Protocol.validate("ToolResFrame", er)
    assert er["is_error"]
  end

  test "ulids are sortable by time" do
    a = Id.ulid(1_000)
    b = Id.ulid(2_000)
    assert a < b and String.length(a) == 26
  end
end
