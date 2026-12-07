defmodule Polianka.Records.ActionTest do
  # one named fake world: not async
  use ExUnit.Case, async: false
  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit

  alias Polianka.Records.{Monitors, Requests, Runner, Switch}
  alias Polianka.Records.Requests.Action

  @t "t1"

  defmodule W do
    @moduledoc "Fake run host: children by run id, alive or gone, with an optional last output time."
    def start do
      {:ok, _} = Agent.start(fn -> %{alive: MapSet.new(), done: %{}, starts: [], out: %{}} end, name: __MODULE__)
      ExUnit.Callbacks.on_exit(fn -> if Process.whereis(__MODULE__), do: Agent.stop(__MODULE__) end)
    end

    def starts(id), do: Agent.get(__MODULE__, &Enum.count(&1.starts, fn s -> s == id end))
    def kill(id), do: Agent.update(__MODULE__, &%{&1 | alive: MapSet.delete(&1.alive, id)})
    def finish(id, ok), do: Agent.update(__MODULE__, &%{&1 | done: Map.put(&1.done, id, ok)})
    def output(id, ms), do: Agent.update(__MODULE__, &%{&1 | out: Map.put(&1.out, id, ms)})

    def start(id, _d) do
      Agent.update(__MODULE__, &%{&1 | alive: MapSet.put(&1.alive, id), starts: [id | &1.starts]})
      {:ok, %{"os_pid" => 4242, "boot_id" => "b0", "start_ticks" => 1, "run" => id}}
    end

    def status(d) do
      Agent.get(__MODULE__, fn s ->
        cond do
          Map.has_key?(s.done, d["run"]) -> {:done, s.done[d["run"]], "#{d["name"]} ended"}
          MapSet.member?(s.alive, d["run"]) -> :running
          true -> {:gone, "pid 4242 is not running"}
        end
      end)
    end

    def last_output_ms(d), do: Agent.get(__MODULE__, & &1.out[d["run"]])
  end

  setup do
    W.start()
    %{store: start_store(:event_store)}
  end

  defp runner(s, extra \\ []),
    do: start_runner(s, [reconciler: Action, kinds: ["action"], state: %{store: s, fx: W}] ++ extra)

  defp mode!(s, m), do: {:ok, _} = Switch.set(s, "lili", "action", @t, m)

  defp ask!(s, id, name \\ "deploy", opts \\ []),
    do: {:ok, _} = Action.submit(s, "manager", @t, id, %{"name" => name}, opts)

  defp get(s, id), do: Requests.get(s, "action", id)

  for m <- ~w(old shadow) do
    test "#{m}: the reconciler does not act (the actions server runs the action)", %{store: s} do
      mode!(s, unquote(m))
      %{runner: run} = runner(s)
      ask!(s, "a1")
      Runner.sweep(run)
      Process.sleep(200)
      assert get(s, "a1").state == "new" and W.starts("a1") == 0
    end
  end

  test "new: starts the head, queues the next of the same name, then runs it", %{store: s} do
    mode!(s, "new")
    %{runner: run} = runner(s)
    ask!(s, "a1")
    assert await_request_state(s, "action", "a1", "running").data["os_pid"] == 4242
    ask!(s, "a2")
    assert await_request_state(s, "action", "a2", "accepted").reason == "queued behind a1"
    # another name is never queued behind deploy
    ask!(s, "h1", "hot-reload")
    await_request_state(s, "action", "h1", "running")

    W.finish("a1", true)
    Runner.sweep(run)
    assert await_request_state(s, "action", "a1", "done").reason == "deploy ended"
    Runner.sweep(run)
    await_request_state(s, "action", "a2", "running")
    assert W.starts("a1") == 1 and W.starts("a2") == 1
  end

  test "new: a ghost head fails on the owner's restart and the queued one starts", %{store: s} do
    mode!(s, "new")
    runner(s, id: :first)
    ask!(s, "a1")
    await_request_state(s, "action", "a1", "running")
    ask!(s, "a2")
    await_request_state(s, "action", "a2", "accepted")

    # the run host goes down with its child; a new runner sweeps on start
    stop_supervised!(:first)
    W.kill("a1")
    %{runner: run2} = runner(s, sweep_on_start: true, id: :second)
    failed = await_request_state(s, "action", "a1", "failed", 5_000)
    assert failed.reason == "child gone (pid 4242 is not running)"
    Runner.sweep(run2)
    await_request_state(s, "action", "a2", "running")
    # one verdict: more sweeps change nothing
    Runner.sweep(run2)
    Process.sleep(100)
    assert get(s, "a1").state == "failed" and get(s, "a1").version == failed.version
    assert W.starts("a1") == 1
  end

  test "new: a queued request past its deadline fails with a reason", %{store: s} do
    mode!(s, "new")
    runner(s)
    ask!(s, "a1", "deploy", deadline_ms: System.system_time(:millisecond) - 1)
    assert await_request_state(s, "action", "a1", "failed").reason =~ "deadline passed"
    assert W.starts("a1") == 0
  end

  test "new: a silent run gets one 'no output since' step (NoSilentRun)", %{store: s} do
    mode!(s, "new")
    %{runner: run} = runner(s)
    ask!(s, "a1")
    await_request_state(s, "action", "a1", "running")
    old = System.system_time(:millisecond) - Action.silent_ms() - 60_000

    assert [%{prop: "NoSilentRun"}] =
             Monitors.check("NoSilentRun", [%{get(s, "a1") | data: Map.put(get(s, "a1").data, "last_output_ms", old)}])

    W.output("a1", old)
    Runner.sweep(run)
    r = eventually(fn -> (r = get(s, "a1")) && r.reason =~ "no output since" && r end)
    assert r.state == "running" and r.data["silent_since"] == old
    assert Monitors.check("NoSilentRun", [r]) == []
    v = r.version
    Runner.sweep(run)
    Process.sleep(100)
    assert get(s, "a1").version == v
  end

  test "the real world: a detached child, its exit code and a ghost after kill", %{store: _} do
    dir = Path.join(System.tmp_dir!(), "action-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    log = Path.join(dir, "a.log")
    {:ok, id} = Action.World.start("a", %{"argv" => ["sh", "-c", "echo hi; exit 3"], "log" => log})
    d = Map.merge(%{"name" => "x"}, id)
    assert eventually(fn -> match?({:done, false, _}, Action.World.status(d)) end)
    assert File.read!(log) =~ "hi"

    {:ok, id2} = Action.World.start("b", %{"argv" => ["sleep", "30"], "log" => log <> "2"})
    assert Action.World.status(id2) == :running
    System.cmd("kill", ["-9", to_string(id2["os_pid"])], env: [])
    assert eventually(fn -> match?({:gone, _}, Action.World.status(id2)) end)
  end

  describe "the actions server mirror" do
    alias Polianka.Actions.Mirror
    alias Polianka.Records.Shadow

    setup %{store: s} do
      Shadow.reset("action", @t)
      on_exit(fn -> Shadow.reset("action", @t) end)
      %{st: %{topic: @t, deps: %{records_store: s}}}
    end

    defp run(id, extra \\ %{}),
      do:
        Map.merge(
          %{"id" => id, "name" => "deploy", "host" => %{"os_pid" => 7, "boot_id" => "b", "start_ticks" => 3}},
          extra
        )

    test "old (and no store) writes nothing", %{store: s, st: st} do
      mode!(s, "old")
      Mirror.started(st, run("m1"))
      Mirror.ended(st, run("m1", %{"outcome" => "ok"}))
      Mirror.started(%{topic: @t, deps: %{}}, run("m2"))
      assert get(s, "m1") == nil and get(s, "m2") == nil
    end

    test "shadow mirrors start and end, and the record tracked the run as open", %{store: s, st: st} do
      mode!(s, "shadow")
      Mirror.started(st, run("m1"))
      r = get(s, "m1")
      assert r.state == "running" and r.data["os_pid"] == 7 and r.data["host"] == "server"
      Mirror.ended(st, run("m1", %{"outcome" => "ok", "line" => "deploy ok"}))
      assert get(s, "m1").state == "done"
      assert %{same: 1, differ: 0} = Shadow.report("action", @t)
    end

    test "shadow: an end with no open record is a diff", %{store: s, st: st} do
      mode!(s, "shadow")
      Mirror.ended(st, run("m9", %{"outcome" => "failed"}))
      assert %{differ: 1} = Shadow.report("action", @t)
    end

    test "new: the first verdict wins, the server's later one is a no-op", %{store: s, st: st} do
      mode!(s, "new")
      Mirror.started(st, run("m1"))
      {:ok, _} = Requests.result(s, Action.owner(@t, "deploy"), {"action", "m1"}, "failed", %{}, "child gone")
      Mirror.ended(st, run("m1", %{"outcome" => "ok"}))
      assert get(s, "m1").state == "failed"
    end

    test "verdict maps run outcomes to end states" do
      assert Mirror.verdict(%{"outcome" => "ok"}) == "done"
      assert Mirror.verdict(%{"outcome" => "cancelled"}) == "cancelled"
      assert Mirror.verdict(%{"outcome" => "timeout"}) == "failed"
    end
  end

  defp eventually(f, n \\ 100) do
    case f.() do
      x when x in [nil, false] and n > 0 ->
        Process.sleep(50)
        eventually(f, n - 1)

      x ->
        x
    end
  end
end
