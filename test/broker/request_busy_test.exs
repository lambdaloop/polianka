defmodule Polianka.Broker.RequestBusyTest do
  # A request whose path checks are slow (NFS under load) must not hold up the broker, and a
  # caller that gives up waiting is told the broker is busy, not that it is not running.
  use ExUnit.Case, async: true
  alias Polianka.Broker
  alias Polianka.Broker.Glue

  @moduletag :tmp_dir

  # writable roots that block until the test sends :go, like a realpath stuck on a loaded NFS
  defp start(ctx, roots \\ nil) do
    me = self()

    gate =
      roots ||
        fn session ->
          send(me, {:checking, self(), session})

          receive do
            :go -> [ctx.tmp_dir]
          end
        end

    opts =
      Glue.broker_opts(
        name: nil,
        data_dir: Path.join(ctx.tmp_dir, "data"),
        writable_roots: gate,
        grants: fn _sid, _topic -> [] end,
        create_grant: fn _sid, _gr -> :ok end,
        emit: fn type, m -> send(me, {:event, type, m}) end,
        deliver: fn sid, r -> send(me, {:delivered, sid, r}) end,
        exec: fn _argv, _ -> %{code: 0} end
      )

    {:ok, pid} = Broker.start_link(opts)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    pid
  end

  defp req(ctx),
    do: %{
      "argv" => ["sbatch", "job.sh"],
      "cwd" => ctx.tmp_dir,
      "class" => "jobs",
      "paths" => [],
      "reason" => "r",
      "topic" => "t1"
    }

  defp tctx(b, extra),
    do:
      Map.merge(
        %{
          session_id: "s1",
          topic: "t1",
          outbox: fn _ -> :ok end,
          broker: b,
          emit: fn type, sid, payload, take -> send(self(), {:card, type, sid, payload, take}) end
        },
        extra
      )

  defp args(ctx), do: %{"argv" => ["sbatch", "job.sh"], "cwd" => ctx.tmp_dir, "class" => "jobs", "reason" => "run it"}

  test "a slow path check does not hold up other broker calls", ctx do
    b = start(ctx)
    task = Task.async(fn -> Broker.request(b, "s1", req(ctx)) end)
    assert_receive {:checking, checker, "s1"}, 2000

    # the broker answers while the check is still pending (it used to block inside the check)
    assert GenServer.call(b, {:get, "nope"}, 1000) == nil

    send(checker, :go)
    assert {:ask, %{"id" => id}} = Task.await(task)
    assert %{"state" => "asked"} = Broker.get(b, id)
  end

  test "a broker that does not answer in time is reported busy, not 'not running'", ctx do
    b = start(ctx)

    assert {:error, msg} = Polianka.Tools.call(tctx(b, %{broker_timeout: 200}), "hub_run_approved", args(ctx))
    assert msg =~ "hub_run_approved: the broker is running but busy and did not answer within 200 ms"
    refute msg =~ "not running"

    # the request still goes ahead once the check is done, and a repeat attaches to it
    assert_receive {:checking, checker, "s1"}, 2000
    send(checker, :go)
    assert_receive {:event, "broker.requested", %{id: id}}, 5000

    retry = Task.async(fn -> Polianka.Tools.call(tctx(b, %{}), "hub_run_approved", args(ctx)) end)
    assert_receive {:checking, checker2, "s1"}, 2000
    send(checker2, :go)
    assert {:ok, %{"details" => %{"id" => ^id, "state" => "attached"}}} = Task.await(retry)
  end

  test "a missing broker is still 'not running'; other exits say what happened", ctx do
    assert {:error, "hub_run_approved: broker not running on this edge"} =
             Polianka.Tools.call(tctx(:no_such_busy_broker, %{}), "hub_run_approved", args(ctx))

    assert Glue.broker_exit_text({:killed, {GenServer, :call, [:b, :x, 5000]}}, :b) =~
             "the broker stopped while answering (:killed)"

    assert Glue.broker_exit_text({:timeout, {GenServer, :call, [:other, :x, 15_000]}}, :b) =~
             "failed after the broker answered"
  end

  test "a crash in the path check is a refusal and the broker stays up", ctx do
    b = start(ctx, fn _session -> raise "nfs gone" end)
    assert {:error, "request check failed: nfs gone"} = Broker.request(b, "s1", req(ctx))
    assert Broker.get(b, "nope") == nil
  end
end
