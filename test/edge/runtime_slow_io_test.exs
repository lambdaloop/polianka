defmodule Polianka.Edge.Runtime.SlowIoTest do
  use ExUnit.Case, async: false
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Slow

  @moduletag :tmp_dir

  defmodule FakeSession do
    @moduledoc false
    def info(_id, _t \\ 5_000), do: %{status: :idle}
    def request(_, _), do: :ok
    def send_message(_, _), do: :ok
    def send_message(_, _, _), do: :ok
    def note_human(_, _), do: :ok
  end

  setup do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    :ok
  end

  defp st, do: %{io: %{}, server: self()}

  describe "Slow.run_io" do
    test "reports the result as io_done and tracks the key meanwhile" do
      {:started, s} = Slow.run_io(st(), :k, fn -> :v end, 1_000)
      assert Slow.running?(s, :k)
      assert_receive {:io_done, :k, :v}, 1_000
      {e, s} = Slow.take(s, :k)
      assert e.deadline == 1_000
      refute Slow.running?(s, :k)
    end

    test "a second job on a key in flight is busy" do
      {:started, s} = Slow.run_io(st(), :k, fn -> Process.sleep(200) end, 1_000)
      assert {:busy, ^s} = Slow.run_io(s, :k, fn -> :other end, 1_000)
    end

    test "a raising fun comes back as an error result" do
      {:started, _} = Slow.run_io(st(), :k, fn -> raise "boom" end, 1_000)
      assert_receive {:io_done, :k, {:error, {:error, %RuntimeError{message: "boom"}}}}, 1_000
    end

    test "a killed task is reported by its monitor and clears the key" do
      {:started, s} = Slow.run_io(st(), :k, fn -> Process.sleep(5_000) end, 10_000)
      Process.exit(s.io[:k].pid, :kill)
      assert_receive {:DOWN, ref, :process, _, :killed}, 1_000
      assert {:k, _e, s} = Slow.down(s, ref)
      refute Slow.running?(s, :k)
    end

    test "past its deadline the job is killed and the key is free again" do
      {:started, s} = Slow.run_io(st(), :k, fn -> Process.sleep(5_000) end, 50)
      assert_receive {:io_deadline, :k}, 1_000
      {e, s} = Slow.expire(s, :k)
      refute Process.alive?(e.pid)
      refute Slow.running?(s, :k)
    end

    test "async: false runs inline" do
      assert {:inline, 3} = Slow.run_io(st(), :k, fn -> 3 end, 1_000, async: false)
    end
  end

  describe "root start off the runtime process" do
    test "a 2 s root start does not stall presence_ping or sessions/0, hosts callers wait for it", %{tmp_dir: dir} do
      :persistent_term.put({Polianka.Flags, :runtime_async_io}, %{default: true, topics: MapSet.new()})
      on_exit(fn -> :persistent_term.erase({Polianka.Flags, :runtime_async_io}) end)
      me = self()
      root_start = fn _opts -> Process.sleep(2_000); Agent.start(fn -> :root end) end
      # credo:disable-for-next-line
      name = :"rt_io_#{System.unique_integer([:positive])}"

      {:ok, rt} =
        Runtime.start_link(root: Path.join(dir, "rt"), name: name, edge: "e", link: nil, session: FakeSession, root_start: root_start, hosts: false,
          start: fn o -> send(me, {:start, o}); {:ok, self()} end, stop: fn _ -> :ok end)

      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager", "name" => "m1", "spawn" => %{"task" => "do", "done_when" => "d"}})
      Process.sleep(100)
      assert Slow.running?(Runtime.topic_state(rt, "t1"), {:root, "t1"})

      for f <- [fn -> Runtime.handle(rt, %{"op" => "presence_ping", "topic" => "t1"}) end, fn -> Runtime.sessions(rt) end] do
        t0 = System.monotonic_time(:millisecond)
        f.()
        assert System.monotonic_time(:millisecond) - t0 < 100
      end

      waiter = Task.async(fn -> Polianka.Edge.Router.call(rt, {:topic, "t1"}, {:hosts, "t1"}, 10_000) end)
      Process.sleep(50)
      assert Task.yield(waiter, 100) == nil
      assert Task.await(waiter, 10_000) == nil
      assert is_pid(Runtime.topic_state(rt, "t1").roots["t1"])
      refute Slow.running?(Runtime.topic_state(rt, "t1"), {:root, "t1"})
    end
  end

  describe "ordering behind a starting root" do
    test "a child spawned while the root starts is launched only after the root is up", %{tmp_dir: dir} do
      :persistent_term.put({Polianka.Flags, :runtime_async_io}, %{default: true, topics: MapSet.new()})
      on_exit(fn -> :persistent_term.erase({Polianka.Flags, :runtime_async_io}) end)
      me = self()
      root_start = fn _opts -> Process.sleep(600); send(me, :root_up); Agent.start(fn -> :root end) end
      # credo:disable-for-next-line
      name = :"rt_ord_#{System.unique_integer([:positive])}"

      {:ok, rt} =
        Runtime.start_link(root: Path.join(dir, "rt"), name: name, edge: "e", link: nil, session: FakeSession, root_start: root_start, hosts: false,
          start: fn o -> send(me, {:start, o[:id] || o}); {:ok, self()} end, stop: fn _ -> :ok end)

      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager", "name" => "m1", "spawn" => %{"task" => "do", "done_when" => "d"}})
      Runtime.handle(rt, %{"op" => "spawn", "session" => "c1", "topic" => "t1", "role" => "child", "name" => "c1", "parent" => "m1", "spawn" => %{"task" => "x", "done_when" => "d"}})
      refute_received :root_up
      refute_received {:start, _}
      assert_receive :root_up, 3_000
      assert Enum.any?(1..50, fn _ -> Process.sleep(20); is_pid(Runtime.topic_state(rt, "t1").roots["t1"]) end)
      assert Map.has_key?(Runtime.sessions(rt), "c1")
    end
  end
end
