defmodule Polianka.Records.ActionTest do
  # one named fake world: not async
  use ExUnit.Case, async: false
  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit

  alias Polianka.Records.{Monitors, Requests, Runner}
  alias Polianka.Records.Requests.Action
  alias Polianka.TestWait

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

  defp ask!(s, id, name \\ "deploy", opts \\ []),
    do: {:ok, _} = Action.submit(s, "manager", @t, id, %{"name" => name}, opts)

  defp get(s, id), do: Requests.get(s, "action", id)

  test "starts the head, queues the next of the same name, then runs it", %{store: s} do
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

  test "a ghost head fails on the owner's restart and the queued one starts", %{store: s} do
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

  test "a queued request past its deadline fails with a reason", %{store: s} do
    runner(s)
    ask!(s, "a1", "deploy", deadline_ms: System.system_time(:millisecond) - 1)
    assert await_request_state(s, "action", "a1", "failed").reason =~ "deadline passed"
    assert W.starts("a1") == 0
  end

  test "a silent run gets one 'no output since' step (NoSilentRun)", %{store: s} do
    %{runner: run} = runner(s)
    ask!(s, "a1")
    await_request_state(s, "action", "a1", "running")
    old = System.system_time(:millisecond) - Action.silent_ms() - 60_000

    assert [%{prop: "NoSilentRun"}] =
             Monitors.check("NoSilentRun", [%{get(s, "a1") | data: Map.put(get(s, "a1").data, "last_output_ms", old)}])

    W.output("a1", old)
    Runner.sweep(run)
    :ok = TestWait.until(fn -> get(s, "a1").reason =~ "no output since" end)
    r = get(s, "a1")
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
    assert :ok == TestWait.until(fn -> match?({:done, false, _}, Action.World.status(d)) end)
    assert File.read!(log) =~ "hi"

    {:ok, id2} = Action.World.start("b", %{"argv" => ["sleep", "30"], "log" => log <> "2"})
    assert Action.World.status(id2) == :running
    System.cmd("kill", ["-9", to_string(id2["os_pid"])], env: [])
    assert :ok == TestWait.until(fn -> match?({:gone, _}, Action.World.status(id2)) end)
  end

  test "the real world starts a run once: a second start or a find returns the first child" do
    dir = Path.join(System.tmp_dir!(), "action-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    d = %{"argv" => ["sh", "-c", "echo once >>#{dir}/count; sleep 30"], "log" => Path.join(dir, "a.log")}
    assert Action.World.find("a", d) == :none
    {:ok, first} = Action.World.start("a", d)
    # a retry comes a pass later: by then the child has written its pid
    assert :ok == TestWait.until(fn -> File.exists?(d["log"] <> ".pid") end)
    assert {:ok, again} = Action.World.start("a", d)
    assert {:ok, found} = Action.World.find("a", d)
    assert again["os_pid"] == first["os_pid"] and found["os_pid"] == first["os_pid"]
    assert Action.World.status(first) == :running
    assert :ok == TestWait.until(fn -> File.read(Path.join(dir, "count")) == {:ok, "once\n"} end)
    System.cmd("kill", ["-9", to_string(first["os_pid"])], env: [])
  end

  describe "the actions server mirror" do
    alias Polianka.Actions.Mirror

    setup %{store: s}, do: %{st: %{topic: @t, deps: %{records_store: s}}}

    defp run(id, extra \\ %{}),
      do:
        Map.merge(
          %{"id" => id, "name" => "deploy", "host" => %{"os_pid" => 7, "boot_id" => "b", "start_ticks" => 3}},
          extra
        )

    test "no store writes nothing", %{store: s} do
      Mirror.started(%{topic: @t, deps: %{}}, run("m2"))
      Mirror.ended(%{topic: @t, deps: %{}}, run("m2", %{"outcome" => "ok"}))
      assert get(s, "m2") == nil
    end

    test "mirrors start and end", %{store: s, st: st} do
      Mirror.started(st, run("m1"))
      r = get(s, "m1")
      assert r.state == "running" and r.data["os_pid"] == 7 and r.data["host"] == "server"
      Mirror.ended(st, run("m1", %{"outcome" => "ok", "line" => "deploy ok"}))
      assert get(s, "m1").state == "done"
    end

    test "the first verdict wins, the server's later one is a no-op", %{store: s, st: st} do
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
end
