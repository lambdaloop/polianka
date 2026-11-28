defmodule Polianka.Edge.RuntimeLatencyTest do
  # Message acks must not wait for the edge runtime process when it is busy (a slow call, a stalled
  # topic view or a stalled edge link). Each test prints its timing as "latency <label>: <ms> ms".
  use ExUnit.Case, async: false
  alias Polianka.Edge.{Router, SessionTable, TopicEdge}
  import ExUnit.CaptureLog
  alias Polianka.Edge.Runtime

  @moduletag :tmp_dir

  defmodule FakeSession do
    @moduledoc false
    def send_message(id, text) do
      send(:persistent_term.get({__MODULE__, :test}), {:fake, {:send_message, id, text}})
      :ok
    end

    def send_message(id, text, _opts), do: send_message(id, text)
    def note_human(_id, _text), do: :ok
    def info(id), do: info(id, 5_000)

    def info(_id, timeout) do
      if :persistent_term.get({__MODULE__, :slow}, false) do
        Process.sleep(min(timeout, 3_000))
        if timeout < 3_000, do: exit({:timeout, {GenServer, :call, [self(), :info, timeout]}})
      end

      %{status: :idle}
    end

    def request(_, _), do: :ok
  end

  defmodule StallLink do
    @moduledoc "Stands in for the edge link client: every durable publish call takes 2 s."
    use GenServer
    def start_link, do: GenServer.start_link(__MODULE__, nil)
    def init(_), do: {:ok, nil}

    def handle_call({:pub, _sid, _topic, ev}, _from, s) do
      Process.sleep(2_000)
      {:reply, {:ok, ev["id"]}, s}
    end

    def handle_cast(_msg, s), do: {:noreply, s}
  end

  defmodule SlowRoot do
    @moduledoc "A topic root whose view call takes 750 ms, as the real one did under load."
    use GenServer
    def start_link, do: GenServer.start_link(__MODULE__, nil)
    def init(_), do: {:ok, nil}

    def handle_call({:root_view, _children}, _from, s) do
      Process.sleep(750)
      {:reply, %{}, s}
    end
  end

  setup do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    :persistent_term.put({FakeSession, :test}, self())
    on_exit(fn -> :persistent_term.erase({FakeSession, :slow}) end)
    :ok
  end

  test "a message is acked at once while the runtime process is stuck in a slow call", %{tmp_dir: dir} do
    Polianka.Config.put_test(:runtime_call_ms, 300)
    on_exit(fn -> Polianka.Config.delete_test(:runtime_call_ms) end)
    rt = start_rt(dir, unique(), [])
    Runtime.handle(rt, spawn_op("h1", "t1", "worker"))
    assert_receive {:fake, {:send_message, "h1", _}}, 2_000
    wait_live(rt, "h1")

    edge = TopicEdge.whereis(rt, "t1")
    :sys.suspend(edge)
    {dt, r} = timed("message ack while runtime busy", fn -> Runtime.handle(rt, prompt("h1", "hello", "m-1")) end)
    :sys.resume(edge)

    assert r["accepted"] == true
    refute r["queued"]
    assert dt < 150
    assert_receive {:fake, {:send_message, "h1", "hello"}}, 2_000
  end

  test "a manager message is not held up by the topic view call", %{tmp_dir: dir} do
    rt = start_rt(dir, unique(), [])
    Runtime.handle(rt, spawn_op("m1", "t1", "manager"))
    wait_live(rt, "m1")
    {:ok, root} = SlowRoot.start_link()
    Runtime.replace_topic_state(rt, "t1", fn st -> %{st | roots: Map.put(st.roots, "t1", root)} end)

    {dt, r} =
      timed("manager message ack with 750 ms view", fn -> Runtime.handle(rt, prompt("m1", "status?", "mg-1")) end)

    assert r["accepted"] == true
    assert dt < 200
    assert_receive {:fake, {:send_message, "m1", _}}, 2_000
  end

  test "a runtime call over 1 s is logged with its op and caller", %{tmp_dir: dir} do
    rt = start_rt(dir, unique(), [])
    Runtime.handle(rt, spawn_op("h1", "t1", "worker"))
    assert_receive {:fake, {:send_message, "h1", _}}, 2_000
    wait_live(rt, "h1")
    :persistent_term.put({FakeSession, :slow}, true)

    log =
      capture_log(fn ->
        Runtime.handle(rt, %{
          "op" => "rpc",
          "session" => "h1",
          "actor" => "human",
          "via" => "web",
          "id" => "ab-1",
          "rpc" => %{"type" => "abort"}
        })
      end)

    assert log =~ "slow call: rpc/abort"
  end

  test "every runtime callback runs in a telemetry span tagged with its message", %{tmp_dir: dir} do
    me = self()
    id = "span-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      [:polianka, :edge, :runtime, :msg, :stop],
      fn _e, m, meta, _ -> send(me, {:span, meta.tag, m.duration}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
    rt = start_rt(dir, unique(), [])
    Runtime.handle(rt, spawn_op("h1", "t1", "worker"))
    assert_receive {:span, "call:cmd:spawn", d} when is_integer(d), 2_000
    Runtime.sessions(rt)
    assert_receive {:span, "call:sync", _}, 2_000
  end

  test "an owner scope read answers within the watch budget while its session server is slow", %{tmp_dir: dir} do
    rt = start_rt(dir, unique(), [])
    Runtime.handle(rt, spawn_op("h1", "t1", "worker"))
    assert_receive {:fake, {:send_message, "h1", _}}, 2_000
    wait_live(rt, "h1")
    # the scope needs the session's folder (cwd); the spawn in this test does not set one
    Runtime.replace_topic_state(rt, "t1", fn st ->
      SessionTable.update(st.stab_pid, st.stab, "h1", &Map.put(&1, "cwd", dir))
      st
    end)

    :persistent_term.put({FakeSession, :slow}, true)

    {dt, reply} =
      timed("owner scope read with a slow session server", fn ->
        Router.call(rt, {:sid, "h1"}, {:host_scope, "h1"}, 10_000)
      end)

    assert match?({:ok, %{roots: _}}, reply) or match?({:error, _}, reply)
    assert dt < 1_500
  end

  test "sessions survive a runtime restart", %{tmp_dir: dir} do
    name = unique()
    rt = start_rt(dir, name, [])
    Runtime.handle(rt, spawn_op("h1", "t1", "worker"))
    assert_receive {:fake, {:send_message, "h1", _}}, 2_000
    wait_live(rt, "h1")
    :ok = GenServer.stop(rt)

    rt2 = start_rt(dir, name, [])
    assert %{"h1" => %{"topic" => "t1", "status" => "live"}} = Runtime.sessions(rt2)
  end

  test "a spawn is acked fast while the edge link is slow to take publishes", %{tmp_dir: dir} do
    {:ok, link} = StallLink.start_link()
    rt = start_rt(dir, unique(), link: link)

    {dt1, _} = timed("spawn ack with 2 s publishes", fn -> Runtime.handle(rt, spawn_op("h2", "t2", "worker")) end)
    {dt2, _} = timed("runtime read after spawn", fn -> Runtime.sessions(rt) end)

    assert dt1 < 300
    assert dt2 < 300
  end

  test "turn updates on a large session table stay fast", %{tmp_dir: dir} do
    rt = start_rt(dir, unique(), [])
    Polianka.TestLease.hold(rt, for(i <- 1..12, do: "t#{i}"))
    big = String.duplicate("x", 30_000)

    for i <- 1..12 do
      Runtime.handle(rt, spawn_op("b#{i}", "t#{i}", "worker", big))
      assert_receive {:fake, {:send_message, _, _}}, 2_000
    end

    for i <- 1..12, do: wait_live(rt, "b#{i}")

    {dt, _} =
      timed("60 turn starts and ends with 12 large sessions", fn ->
        for _ <- 1..5,
            i <- 1..12,
            do:
              (
                Router.cast(rt, {:sid, "b#{i}"}, {:turn_started, "b#{i}"})
                Router.cast(rt, {:sid, "b#{i}"}, {:turn_ended, "b#{i}"})
              )

        Runtime.sessions(rt)
      end)

    assert dt < 500
  end

  test "a resume with slow session setup does not hold the runtime", %{tmp_dir: dir} do
    slow_prep = fn _s ->
      if :persistent_term.get({__MODULE__, :prep_slow}, false), do: Process.sleep(2_000), else: :ok
    end

    rt = start_rt(dir, unique(), session_prep: slow_prep)
    Runtime.handle(rt, spawn_op("h1", "t1", "worker"))
    assert_receive {:fake, {:send_message, "h1", _}}, 2_000
    wait_live(rt, "h1")
    # a stopped session with a folder: resume runs the session setup (session_opts) on its way back to live
    Runtime.replace_topic_state(rt, "t1", fn st ->
      SessionTable.update(st.stab_pid, st.stab, "h1", &(&1 |> Map.put("cwd", dir) |> Map.put("status", "stopped")))
      st
    end)

    :persistent_term.put({__MODULE__, :prep_slow}, true)
    on_exit(fn -> :persistent_term.erase({__MODULE__, :prep_slow}) end)

    resume = Task.async(fn -> Runtime.handle(rt, %{"op" => "resume", "session" => "h1", "wait" => false}) end)
    Process.sleep(200)
    {dt, _} = timed("runtime read during a resume with slow setup", fn -> Runtime.sessions(rt) end)
    Task.await(resume, 10_000)

    assert dt < 1_500
  end

  defp start_rt(dir, name, extra) do
    me = self()

    {:ok, pid} =
      Runtime.start_link(
        Keyword.merge(
          [
            name: name,
            root: Path.join(dir, "rt"),
            edge: "edgeh",
            link: nil,
            start: fn o ->
              send(me, {:start, o})
              {:ok, self()}
            end,
            stop: fn _ -> :ok end,
            session: FakeSession
          ],
          extra
        )
      )

    Polianka.TestLease.hold(name, ["t1"])

    pid
  end

  defp unique, do: :"rt_lat_#{System.unique_integer([:positive])}"

  defp spawn_op(sid, topic, role, task \\ "do") do
    %{
      "op" => "spawn",
      "session" => sid,
      "topic" => topic,
      "role" => role,
      "name" => sid,
      "spawn" => %{"task" => task, "done_when" => "d"}
    }
  end

  defp prompt(sid, text, id) do
    %{
      "op" => "rpc",
      "session" => sid,
      "actor" => "human",
      "via" => "web",
      "id" => id,
      "rpc" => %{"type" => "prompt", "message" => text}
    }
  end

  defp wait_live(rt, sid, n \\ 100) do
    case Runtime.sessions(rt)[sid] do
      %{"status" => "live"} ->
        :ok

      _ when n > 0 ->
        Process.sleep(20)
        wait_live(rt, sid, n - 1)

      other ->
        flunk("#{sid} never went live: #{inspect(other)}")
    end
  end

  defp timed(label, fun) do
    t0 = System.monotonic_time(:microsecond)
    r = fun.()
    dt = (System.monotonic_time(:microsecond) - t0) / 1000
    IO.puts("latency #{label}: #{Float.round(dt, 1)} ms")
    {dt, r}
  end
end
