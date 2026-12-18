defmodule Polianka.Broker.RunHonestTest do
  use ExUnit.Case, async: true
  alias Polianka.ApprovalMode
  alias Polianka.Broker
  alias Polianka.Broker.Glue

  @moduletag :tmp_dir

  # Broker whose exec runs the real run argv (the part after bwrap's last "--") on the host, so a
  # failing inner step reaches the run's exit code. Starts `started` as a message to the test.
  defp start(ctx, exec) do
    me = self()
    {:ok, store} = Agent.start_link(fn -> [] end)
    name = {:global, {:honest_broker, System.unique_integer([:positive])}}

    opts =
      Glue.broker_opts(
        name: name,
        data_dir: Path.join(ctx.tmp_dir, "data"),
        writable_roots: [ctx.tmp_dir],
        grants: fn sid, topic -> Glue.broker_grants(Agent.get(store, & &1), sid, topic) end,
        create_grant: fn sid, gr -> Agent.update(store, &[Glue.grant_attrs(sid, gr) | &1]) end,
        emit: fn _type, _m -> :ok end,
        deliver: fn sid, r -> send(me, {:msg, "delivered", {sid, Glue.result_text(r)}}) end,
        started: fn sid, info -> send(me, {:msg, "started", {sid, info}}) end,
        exec: exec
      )

    {:ok, pid} = Broker.start_link(opts)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)

    tctx = %{
      session_id: "s1",
      topic: "t_honest_lili",
      outbox: fn _ -> :ok end,
      broker: name,
      emit: fn type, sid, payload, take -> send(me, {:card, type, sid, payload, take}) end
    }

    {name, tctx}
  end

  defp host_exec(me) do
    fn argv, opts ->
      send(me, {:exec, argv})
      inner = argv |> Enum.reverse() |> Enum.take_while(&(&1 != "--")) |> Enum.reverse()
      [prog | rest] = inner
      {out, code} = System.cmd(prog, rest, cd: opts.cwd, stderr_to_stdout: true, env: [])
      opts.on_output.(out)
      %{code: code}
    end
  end

  defp args(ctx, argv) do
    %{"argv" => argv, "cwd" => ctx.tmp_dir, "class" => "jobs", "reason" => "run it"}
  end

  test "a failing inner step fails the run with its exit code and names the step", ctx do
    ApprovalMode.record("t_honest_lili", "human_all")
    {b, t} = start(ctx, host_exec(self()))

    assert {:ok, %{"details" => %{"id" => id, "state" => "asked"}}} =
             Polianka.Tools.call(t, "hub_run_approved", args(ctx, ["sh", "-c", "false; echo after"]))

    assert_receive {:card, "ask.created", "s1", _card, _take}, 2000
    assert {:ok, :running} = Glue.answer(b, id, "lili", "once")

    assert_receive {:exec, _}, 2000
    assert_receive {:msg, "delivered", {"s1", text}}, 5000
    assert text =~ "exit 1"
    refute text =~ "exit 0"
    assert text =~ "stopped at its first failing step (exit 1)"
    refute text =~ "after"
  end

  test "a detached launch is refused at request time and never runs", ctx do
    {_b, t} = start(ctx, host_exec(self()))
    log = Path.join(ctx.tmp_dir, "gate.log")
    argv = ["sh", "-c", "setsid nohup sh gate.sh > #{log} 2>&1 & echo started $!"]

    assert {:error, "refused: " <> why} = Polianka.Tools.call(t, "hub_run_approved", args(ctx, argv))
    assert why =~ "detached"
    refute_received {:exec, _}
    refute_received {:card, _, _, _, _}
  end

  test "an approved run sends a started notice before its one result", ctx do
    ApprovalMode.record("t_honest_lili", "human_all")
    {b, t} = start(ctx, host_exec(self()))

    assert {:ok, %{"details" => %{"id" => id}}} =
             Polianka.Tools.call(t, "hub_run_approved", args(ctx, ["sh", "-c", "echo hi"]))

    assert_receive {:card, "ask.created", "s1", _card, _take}, 2000
    assert {:ok, :running} = Glue.answer(b, id, "lili", "once")

    assert_receive {:msg, first, {"s1", info}}, 5000
    assert first == "started"
    assert %{"id" => ^id, "started_at" => started_at, "approver" => "lili"} = info
    assert is_binary(started_at)

    assert_receive {:msg, "delivered", {"s1", text}}, 5000
    assert text =~ "exit 0"
    assert text =~ "hi"
  end

  test "the started notice names the run, its time and approver" do
    info = %{"id" => "brx1", "started_at" => "2026-12-08T22:27:28Z", "approver" => "lili"}
    text = Glue.started_text(info)
    assert text =~ "hub_run_approved brx1: started at 2026-12-08T22:27:28Z"
    assert text =~ "approved by lili"
    assert text =~ "one result message follows"
  end

  test "a read-only write error points the caller at the worktree tmp folder" do
    text =
      Glue.result_text(%{
        "id" => "brx2",
        "exit" => 1,
        "output_tail" => "mkdir: cannot create directory '/tmp/x': Read-only file system",
        "ms" => 3
      })

    assert text =~ "Read-only file system"
    assert text =~ "tmp/"
    assert text =~ "worktree"
  end

  test "a long run output is clipped in the middle, short output is kept whole" do
    long = String.duplicate("a", 2_000) <> String.duplicate("m", 20_000) <> String.duplicate("z", 5_000)
    text = Glue.result_text(%{"id" => "brx3", "exit" => 0, "output_tail" => long, "ms" => 1})
    assert text =~ "chars of output cut"
    assert String.length(text) < 6_200
    assert String.ends_with?(text, String.duplicate("z", 4_500))
    assert Glue.result_text(%{"id" => "brx4", "exit" => 0, "output_tail" => "ok", "ms" => 1}) =~ ~r/\nok$/
  end

  test "the start of a run does not wake the session" do
    assert Glue.cb_started("s1", %{"id" => "brx5"}) == :ok
  end
end
