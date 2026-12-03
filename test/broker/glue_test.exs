defmodule Polianka.Broker.GlueTest do
  use ExUnit.Case, async: true
  alias Polianka.Broker
  alias Polianka.ApprovalMode
  alias Polianka.Broker.Glue

  @moduletag :tmp_dir

  # broker with the Glue deps shape: a grant store (Defaults create_grant/grants), emit, deliver
  defp start(ctx) do
    me = self()
    {:ok, store} = Agent.start_link(fn -> [] end)
    name = :"glue_broker_#{System.unique_integer([:positive])}"

    opts =
      Glue.broker_opts(
        name: name,
        data_dir: Path.join(ctx.tmp_dir, "data"),
        writable_roots: [ctx.tmp_dir],
        grants: fn sid, topic -> Glue.broker_grants(Agent.get(store, & &1), sid, topic) end,
        create_grant: fn sid, gr -> Agent.update(store, &[Glue.grant_attrs(sid, gr) | &1]) end,
        emit: fn type, m -> send(me, {:event, type, m}) end,
        deliver: fn sid, r -> send(me, {:delivered, sid, Glue.result_text(r)}) end,
        exec: fn argv, _ ->
          send(me, {:exec, argv})
          %{code: 0}
        end
      )

    {:ok, pid} = Broker.start_link(opts)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)

    tctx = %{
      session_id: "s1",
      topic: "t_glue_lili",
      outbox: fn _ -> :ok end,
      broker: name,
      emit: fn type, sid, payload, take -> send(me, {:card, type, sid, payload, take}) end
    }

    {name, tctx}
  end

  defp args(ctx, extra \\ %{}),
    do:
      Map.merge(%{"argv" => ["sbatch", "job.sh"], "cwd" => ctx.tmp_dir, "class" => "jobs", "reason" => "run it"}, extra)

  test "request → card → answer once → runs once (idempotent on ask id)", ctx do
    # even a topic in human_all mode sends the card to its manager (Lili 2026-12-03)
    ApprovalMode.record("t_glue_lili", "human_all")
    {b, t} = start(ctx)

    assert {:ok,
            %{"text" => "Waiting for your manager's approval" <> _, "details" => %{"id" => id, "state" => "asked"}}} =
             Polianka.Tools.call(t, "hub_run_approved", args(ctx))

    assert_receive {:card, "ask.created", "s1", card, _take}, 2000
    assert card["id"] == id and card["irreversible_class"] == "jobs" and card["topic"] == "t_glue_lili"
    assert card["route"] == "manager"
    assert Enum.map(card["options"], & &1["id"]) == ["once", "deny"]
    refute_received {:exec, _}

    assert {:ok, :running} = Glue.answer(b, id, "lili", "once")
    assert_receive {:exec, argv}, 2000
    assert List.last(argv) == "job.sh"
    assert_receive {:delivered, "s1", "hub_run_approved " <> _}, 2000

    # a second answer (retry, double tap) never runs it again
    assert {:ok, %{state: "done"}} = Glue.answer(b, id, "lili", "once")
    assert {:error, _} = Glue.answer(b, id, "lili", "deny")
    refute_receive {:exec, _}, 100
    assert Broker.get(b, id)["approver"] == "lili"
  end

  test "a request without a class arg (as real calls) still routes to the manager", ctx do
    # topic with no approval-mode row and no grant: the universal case
    {_b, t} = start(ctx)
    t = %{t | topic: "t_no_row_no_grant"}
    a = ctx |> args() |> Map.delete("class")

    assert {:ok, %{"details" => %{"state" => "asked"}}} = Polianka.Tools.call(t, "hub_run_approved", a)
    assert_receive {:card, "ask.created", "s1", card, _take}, 2000
    assert card["irreversible_class"] == "jobs"
    assert card["route"] == "manager"
    assert Enum.map(card["options"], & &1["id"]) == ["once", "deny"]
  end

  test "identical pending request attaches", ctx do
    {_b, t} = start(ctx)
    {:ok, %{"details" => %{"id" => id}}} = Polianka.Tools.call(t, "hub_run_approved", args(ctx))

    assert {:ok, %{"text" => "Same request already waiting" <> _, "details" => %{"id" => ^id}}} =
             Polianka.Tools.call(t, "hub_run_approved", args(ctx))
  end

  test "topic24 grant → second request runs without a card", ctx do
    {b, t} = start(ctx)
    {:ok, %{"details" => %{"id" => id}}} = Polianka.Tools.call(t, "hub_run_approved", args(ctx))
    assert_receive {:card, "ask.created", _, _, _}, 2000
    assert {:ok, :running} = Glue.answer(b, id, "lili", "topic24")
    assert_receive {:exec, _}, 2000
    assert_receive {:delivered, _, _}, 2000

    assert {:ok, %{"text" => "Covered by a standing grant" <> _, "details" => %{"state" => "running"}}} =
             Polianka.Tools.call(t, "hub_run_approved", args(ctx, %{"argv" => ["sbatch", "other.sh"]}))

    refute_received {:card, _, _, _, _}
    assert_receive {:exec, argv}, 2000
    assert List.last(argv) == "other.sh"

    # the grant is per topic: the same request from another topic asks again
    assert {:ok, %{"details" => %{"state" => "asked"}}} =
             Polianka.Tools.call(%{t | topic: "t2"}, "hub_run_approved", args(ctx, %{"argv" => ["sbatch", "third.sh"]}))

    assert_receive {:card, "ask.created", _, %{"topic" => "t2"}, _}, 2000
  end

  test "a regenerable delete runs at once with its own wording and no card", ctx do
    {b, t} = start(ctx)
    modules = Path.join(Polianka.TestPaths.real(ctx.tmp_dir), "node_modules")
    File.mkdir_p!(modules)

    assert {:ok, %{"text" => "Regenerable data" <> _, "details" => %{"id" => id, "state" => "running"}}} =
             Polianka.Tools.call(t, "hub_run_approved", %{
               "argv" => ["rm", "-rf", "--", modules],
               "class" => "data_delete",
               "paths" => [modules],
               "cwd" => Path.dirname(modules),
               "reason" => "clean"
             })

    assert_receive {:exec, _}, 2000
    refute_received {:card, _, _, _, _}
    assert Broker.get(b, id)["approver"] == "auto: regenerable"
  end

  test "deny → nothing runs", ctx do
    {b, t} = start(ctx)
    {:ok, %{"details" => %{"id" => id}}} = Polianka.Tools.call(t, "hub_run_approved", args(ctx))
    assert :ok = Glue.answer(b, id, "lili", "deny")
    assert {:error, :denied} = Glue.answer(b, id, "lili", "once")
    assert_receive {:event, "broker.denied", %{id: ^id}}, 2000
    refute_receive {:exec, _}, 100
  end

  test "refusal and missing broker are errors", ctx do
    {_b, t} = start(ctx)

    assert {:error, "refused: " <> _} =
             Polianka.Tools.call(t, "hub_run_approved", args(ctx, %{"cwd" => Polianka.Config.get(:data_dir)}))

    # past the hard floor no card is made at all, for Lili or for the manager
    refute_received {:card, _, _, _, _}

    assert {:error, "hub_run_approved: broker not running" <> _} =
             Polianka.Tools.call(%{t | broker: :no_such_broker}, "hub_run_approved", args(ctx))
  end

  test "broker_ask? and grant filtering" do
    assert Glue.broker_ask?(%{"id" => "brabc", "irreversible_class" => "publish"})
    refute Glue.broker_ask?(%{"id" => "a1", "irreversible_class" => "access"})
    now = 1_000_000

    gs = [
      Glue.grant_attrs("s1", %{class: "jobs", pattern: "*", ttl_ms: 10}, now),
      %{"cls" => "action", "scope" => %{}},
      Glue.grant_attrs("s2", %{class: "jobs", pattern: "*"}, now)
    ]

    assert Glue.broker_grants(gs, "s1", now) == [%{class: "jobs", pattern: "*"}]
    # grants never expire: a ttl on an old grant is ignored
    assert Glue.broker_grants(gs, "s1", now + 10) == [%{class: "jobs", pattern: "*"}]
  end
end
