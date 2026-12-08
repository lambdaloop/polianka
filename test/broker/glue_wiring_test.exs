defmodule Polianka.Broker.GlueWiringTest do
  # real broker_opts defaults: grants from the grant.changed projection, publish + wake hooks
  use ExUnit.Case, async: false
  alias Polianka.Broker
  alias Polianka.Broker.{Glue, Grants}

  @moduletag :tmp_dir

  setup ctx do
    me = self()
    gpath = Path.join(ctx.tmp_dir, "broker_grants.json")
    Application.put_env(:polianka, :test_broker_publish, fn sid, topic, ev -> send(me, {:pub, sid, topic, ev}) end)
    Application.put_env(:polianka, :test_broker_wake, fn sid, text -> send(me, {:wake, sid, text}) end)

    on_exit(fn ->
      Application.delete_env(:polianka, :test_broker_publish)
      Application.delete_env(:polianka, :test_broker_wake)
    end)

    name = :"wiring_broker_#{System.unique_integer([:positive])}"

    opts =
      Glue.broker_opts(
        name: name,
        data_dir: Path.join(ctx.tmp_dir, "data"),
        writable_roots: fn
          "s1" -> [ctx.tmp_dir]
          _ -> []
        end,
        grants: fn sid, topic -> Glue.broker_grants(Grants.list(gpath), sid, topic) end,
        create_grant: fn sid, gr -> Glue.create_grant(Glue.grant_attrs(sid, gr), gpath) end,
        emit: fn type, m ->
          Glue.publish(m[:session], m[:topic], type, Map.new(m, fn {k, v} -> {to_string(k), v} end))
        end,
        exec: fn argv, _ ->
          send(me, {:exec, argv})
          %{code: 0}
        end
      )

    {:ok, pid} = Broker.start_link(opts)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)

    tctx = %{
      session_id: "s1",
      topic: "t1",
      outbox: fn _ -> :ok end,
      broker: name,
      emit: fn type, sid, payload, take -> send(me, {:card, type, sid, payload, take}) end
    }

    {:ok, b: name, t: tctx, gpath: gpath}
  end

  defp args(ctx, extra \\ %{}),
    do:
      Map.merge(%{"argv" => ["sbatch", "job.sh"], "cwd" => ctx.tmp_dir, "class" => "jobs", "reason" => "run it"}, extra)

  test "request → card → once → run → wake with result + result event", ctx do
    {:ok, %{"details" => %{"id" => id}}} = Polianka.Tools.call(ctx.t, "hub_run_approved", args(ctx))
    assert_receive {:card, "ask.created", "s1", %{"id" => ^id, "topic" => "t1", "node" => "s1"}, _}, 2000
    assert {:ok, :running} = Glue.answer(ctx.b, id, "lili", "once")
    assert_receive {:exec, _}, 2000
    assert_receive {:wake, "s1", "hub_run_approved " <> started}, 2000
    assert started =~ "started at"
    assert_receive {:wake, "s1", "hub_run_approved " <> result}, 2000
    assert result =~ "exit 0"
    assert_receive {:pub, "s1", "t1", %{"type" => "broker.approved", "payload" => %{"id" => ^id}}}, 2000
    assert_receive {:pub, "s1", "t1", %{"type" => "broker." <> _, "payload" => %{"id" => ^id, "exit" => 0}}}, 2000
    refute_receive {:wake, _, _}, 100
  end

  test "topic24 → grant.changed published + projected; second request in topic skips the card; revoke", ctx do
    {:ok, %{"details" => %{"id" => id}}} = Polianka.Tools.call(ctx.t, "hub_run_approved", args(ctx))
    assert_receive {:card, "ask.created", _, _, _}, 2000
    assert {:ok, :running} = Glue.answer(ctx.b, id, "lili", "topic24")

    assert_receive {:pub, "s1", "t1", %{"type" => "grant.changed", "payload" => %{"op" => "created", "grant" => gid}}},
                   2000

    assert [%{"topic" => "t1", "class" => "jobs", "session" => "s1"}] = Grants.list(ctx.gpath)
    assert_receive {:wake, "s1", _}, 2000

    assert {:ok, %{"details" => %{"state" => "running"}}} =
             Polianka.Tools.call(ctx.t, "hub_run_approved", args(ctx, %{"argv" => ["sbatch", "b.sh"]}))

    refute_received {:card, _, _, _, _}

    assert :ok = Glue.revoke_grant(gid, nil, nil, ctx.gpath)

    assert_receive {:pub, "s1", "t1", %{"type" => "grant.changed", "payload" => %{"op" => "revoked", "grant" => ^gid}}},
                   2000

    assert Grants.list(ctx.gpath) == []

    assert {:ok, %{"details" => %{"state" => "asked"}}} =
             Polianka.Tools.call(ctx.t, "hub_run_approved", args(ctx, %{"argv" => ["sbatch", "c.sh"]}))
  end

  test "a retry that attaches to an ask whose card was never emitted emits the card", ctx do
    # the first request's caller timed out before it could emit the card: only the broker has the record
    req = %{
      "argv" => ["sbatch", "job.sh"],
      "cwd" => ctx.tmp_dir,
      "class" => "jobs",
      "paths" => [],
      "reason" => "run it",
      "topic" => "t1"
    }

    assert {:ask, %{"id" => id}} = Broker.request(ctx.b, "s1", req)
    refute_received {:card, _, _, _, _}

    assert {:ok, %{"details" => %{"state" => "attached", "id" => ^id}}} =
             Polianka.Tools.call(ctx.t, "hub_run_approved", args(ctx))

    assert_receive {:card, "ask.created", "s1", %{"id" => ^id, "topic" => "t1"}, _}, 2000
  end

  test "deny → one wake with the refusal, nothing runs", ctx do
    {:ok, %{"details" => %{"id" => id}}} = Polianka.Tools.call(ctx.t, "hub_run_approved", args(ctx))
    assert :ok = Glue.answer(ctx.b, id, "lili", "deny")
    assert_receive {:wake, "s1", text}, 2000
    assert text =~ "denied"
    assert_receive {:pub, "s1", "t1", %{"type" => "broker.denied"}}, 2000
    refute_receive {:exec, _}, 100
  end

  test "writable_roots: declared access without a sandbox; unknown session → []", ctx do
    info = fn
      "s1" -> %{"cwd" => ctx.tmp_dir, "access" => %{"write" => [ctx.tmp_dir], "data_write" => ["/data/d"]}}
      _ -> nil
    end

    none = fn _ -> nil end
    assert Glue.writable_roots("s1", info, none) == [ctx.tmp_dir, "/data/d"]
    assert Glue.writable_roots("nope", info, none) == []
  end

  test "Grants.reduce: created/revoked/expired over hub events" do
    p = Grants.created_payload(Glue.grant_attrs("s1", %{class: "jobs", pattern: "*", topic: "t1"}))
    g = Grants.reduce(%{}, %{"type" => "grant.changed", "topic" => "t1", "payload" => p})
    assert %{"state" => "open", "topic" => "t1"} = g[p["grant"]]
    g2 = Grants.reduce(g, %{"op" => "expired", "grant" => p["grant"]})
    refute g2[p["grant"]]["state"] == "open"
  end

  test "writable_roots: the daemon's sandbox record (legacy rw), minus its run dir and home, plus private tmp", ctx do
    run = Path.join(ctx.tmp_dir, "run")
    File.mkdir_p!(run)

    File.write!(
      Path.join(run, "sandbox.json"),
      JSON.encode!(%{
        "rw" => [run, "/repo/a", "/h/home", "/data/x"],
        "tmp" => %{"host" => "/p/tmp", "inside" => "/tmp"}
      })
    )

    sinfo = fn
      "s1" -> %{run: run, home: "/h/home"}
      _ -> exit(:noproc)
    end

    assert Glue.writable_roots("s1", fn _ -> nil end, sinfo) == ["/repo/a", "/data/x", "/p/tmp"]
    assert Glue.private_tmp("s1", sinfo) == "/p/tmp"
    assert Glue.private_tmp("nope", sinfo) == nil
  end
end
