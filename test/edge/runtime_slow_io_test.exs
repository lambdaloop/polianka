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
  end

  describe "root start off the runtime process" do
    test "a held root start does not stall presence_ping or sessions/0, hosts callers wait for it", %{tmp_dir: dir} do
      me = self()

      root_start = fn _opts ->
        send(me, {:root_gate, self()})

        receive do
          :go -> :ok
        end

        Agent.start(fn -> :root end)
      end

      # credo:disable-for-next-line
      name = :"rt_io_#{System.unique_integer([:positive])}"

      {:ok, rt} =
        Runtime.start_link(
          root: Path.join(dir, "rt"),
          name: name,
          edge: "e",
          link: nil,
          session: FakeSession,
          root_start: root_start,
          hosts: false,
          start: fn o ->
            send(me, {:start, o})
            {:ok, self()}
          end,
          stop: fn _ -> :ok end
        )

      Polianka.TestLease.hold(name, ["t1"])

      Runtime.handle(rt, %{
        "op" => "spawn",
        "session" => "m1",
        "topic" => "t1",
        "role" => "manager",
        "name" => "m1",
        "spawn" => %{"task" => "do", "done_when" => "d"}
      })

      assert_receive {:root_gate, gate}, 10_000
      assert Slow.running?(Runtime.topic_state(rt, "t1"), {:root, "t1"})

      assert answers_while_held?(fn -> Runtime.handle(rt, %{"op" => "presence_ping", "topic" => "t1"}) end)
      assert answers_while_held?(fn -> Runtime.sessions(rt) end)

      waiter = Task.async(fn -> Polianka.Edge.Router.call(rt, {:topic, "t1"}, {:hosts, "t1"}, 10_000) end)
      assert Task.yield(waiter, 100) == nil
      send(gate, :go)
      assert Task.await(waiter, 10_000) == nil
      assert is_pid(Runtime.topic_state(rt, "t1").roots["t1"])
      refute Slow.running?(Runtime.topic_state(rt, "t1"), {:root, "t1"})
    end
  end

  describe "slow daemon work off the runtime process" do
    defp start_rt(dir, extra) do
      me = self()
      # credo:disable-for-next-line
      name = :"rt_defer_#{System.unique_integer([:positive])}"

      {:ok, rt} =
        Runtime.start_link(
          [
            root: Path.join(dir, "rt"),
            name: name,
            edge: "e",
            link: nil,
            session: FakeSession,
            hosts: false,
            root_start: fn _ -> Agent.start(fn -> :root end) end,
            start: fn o ->
              send(me, {:start, o[:id] || o})
              {:ok, self()}
            end,
            stop: fn id ->
              send(me, {:stop, id})
              :ok
            end
          ] ++ extra
        )

      Polianka.TestLease.hold(name, ["t1"])

      Runtime.handle(rt, %{
        "op" => "spawn",
        "session" => "m1",
        "topic" => "t1",
        "role" => "manager",
        "name" => "m1",
        "spawn" => %{"task" => "do", "done_when" => "d"}
      })

      assert_receive {:start, _}, 2_000
      rt
    end

    # answers while the gated job (reap, root start) is still held:
    # a runtime blocked on that job would not answer before the release
    defp answers_while_held?(f) do
      task = Task.async(f)
      match?({:ok, _}, Task.yield(task, 10_000)) or (Task.shutdown(task, :brutal_kill) && false)
    end

    test "a relaunch whose daemon reap is held answers later and keeps presence_ping and sessions/0 fast", %{
      tmp_dir: dir
    } do
      me = self()

      reap = fn run ->
        send(me, {:reaping, run, self()})
        receive do: (:release -> :ok)
      end

      rt = start_rt(dir, stale_bin?: fn _, _ -> true end, reap: reap)

      asker = Task.async(fn -> Runtime.handle(rt, %{"op" => "relaunch_root", "topic" => "t1"}) end)
      assert_receive {:reaping, _, reaper}, 10_000
      assert Task.yield(asker, 50) == nil
      assert answers_while_held?(fn -> Runtime.handle(rt, %{"op" => "presence_ping", "topic" => "t1"}) end)
      assert answers_while_held?(fn -> Runtime.sessions(rt) end)
      assert Task.yield(asker, 0) == nil, "the relaunch is still waiting for the reap"
      send(reaper, :release)

      reply = Task.await(asker, 10_000)
      assert reply["accepted"] == true
      assert reply["applies"] == "now"
      assert_receive {:start, "m1"}, 2_000
    end

    test "write_files is answered from its job and the files are on disk", %{tmp_dir: dir} do
      rt = start_rt(dir, [])
      root = Path.join(dir, "out")

      r =
        Runtime.handle(rt, %{
          "op" => "write_files",
          "root" => root,
          "files" => [%{"path" => "a/b.md", "text" => "hi"}, %{"path" => "c.md", "text" => "yo"}]
        })

      assert r["accepted"] == true
      assert r["written"] == ["a/b.md", "c.md"]
      assert File.read!(Path.join(root, "a/b.md")) == "hi"

      bad =
        Runtime.handle(rt, %{"op" => "write_files", "root" => root, "files" => [%{"path" => "../x", "text" => "no"}]})

      assert bad["accepted"] == false

      blocked =
        Runtime.handle(rt, %{
          "op" => "write_files",
          "root" => Path.join(root, "c.md"),
          "files" => [%{"path" => "d.md", "text" => "no"}]
        })

      assert blocked["accepted"] == false
      assert blocked["error"] =~ "write_files"
    end

    test "topic_settings answers at once and the caches are written once, in order", %{tmp_dir: dir} do
      rt = start_rt(dir, [])

      for n <- 1..5,
          do:
            Runtime.handle(rt, %{
              "op" => "topic_settings",
              "topic" => "t1",
              "args" => %{"patch" => %{"llm_ranking" => rem(n, 2) == 1}}
            })

      st = Runtime.topic_state(rt, "t1")
      assert st.topic_settings["t1"]["llm_ranking"] == true

      Enum.each(1..100, fn _ ->
        if Slow.running?(Runtime.topic_state(rt, "t1"), {:cont, {:settings_flush, "t1"}}), do: Process.sleep(20)
      end)

      assert Polianka.EdgeStore.kv_get(Runtime.topic_state(rt, "t1").db, "topic_settings:t1")["llm_ranking"] == true
    end
  end

  describe "Defer" do
    alias Polianka.Edge.Runtime.Defer

    def answer(st, res, tag), do: {%{"accepted" => true, "res" => res, "tag" => tag}, st}

    test "the continuation runs on the result and its reply goes to the caller attached to the job" do
      {{:defer, key}, s} = Defer.start(st(), fn -> {:done, 42} end, {__MODULE__, :answer, [:t]})
      s = Defer.attach(s, key, {self(), make_ref()})
      assert_receive {:io_done, ^key, {:done, 42}}, 1_000
      {e, s} = Slow.take(s, key)
      assert {pid, _} = e.from
      assert pid == self()
      Defer.finished(s, key, e, {:done, 42})
      assert_receive {_ref, %{"accepted" => true, "res" => {:done, 42}, "tag" => :t}}
    end

    test "a raising job reaches the continuation as an error, a late result is dropped" do
      {{:defer, key}, s} = Defer.start(st(), fn -> raise "boom" end, {__MODULE__, :answer, [:t]})
      assert_receive {:io_done, ^key, {:error, {:error, %RuntimeError{}}} = res}, 1_000
      {e, s} = Slow.take(s, key)
      me = self()
      Defer.finished(s, key, %{e | from: {me, make_ref()}}, res)
      assert_receive {_ref, %{"accepted" => true, "res" => {:error, _}, "tag" => :t}}
      assert Defer.finished(s, key, nil, :late) == s
      assert Defer.failure(res)["accepted"] == false
      assert Defer.failure({:error, :timeout})["error"] == "timed out"
    end

    test "without the _defer mark a command runs its job inline" do
      assert {%{"res" => {:done, 7}, "tag" => :i}, %{}} =
               Defer.run(%{}, %{}, fn -> {:done, 7} end, {__MODULE__, :answer, [:i]}, 1_000)

      assert {%{"res" => {:error, _}}, _} = Defer.run(%{}, %{}, fn -> raise "x" end, {__MODULE__, :answer, [:i]}, 1_000)
    end

    test "settle answers a plain reply at once and defers a {:defer, key}" do
      assert {:reply, %{"a" => 1}, %{x: 1}} = Defer.settle(%{"a" => 1}, %{x: 1}, :from)
      {{:defer, key}, s} = Defer.start(st(), fn -> {:done, 1} end, {__MODULE__, :answer, [:t]})
      assert {:noreply, s} = Defer.settle({:defer, key}, s, {self(), :ref})
      assert s.io[key].from == {self(), :ref}
    end
  end

  describe "ordering behind a starting root" do
    test "a child spawned while the root starts is launched only after the root is up", %{tmp_dir: dir} do
      me = self()
      # the root start blocks until the test lets it go: "still starting" holds however slow the handles are
      root_start = fn _opts ->
        send(me, {:root_gate, self()})

        receive do
          :go -> :ok
        end

        send(me, :root_up)
        Agent.start(fn -> :root end)
      end

      # credo:disable-for-next-line
      name = :"rt_ord_#{System.unique_integer([:positive])}"

      {:ok, rt} =
        Runtime.start_link(
          root: Path.join(dir, "rt"),
          name: name,
          edge: "e",
          link: nil,
          session: FakeSession,
          root_start: root_start,
          hosts: false,
          start: fn o ->
            send(me, {:start, o[:id] || o})
            {:ok, self()}
          end,
          stop: fn _ -> :ok end
        )

      Polianka.TestLease.hold(name, ["t1"])

      Runtime.handle(rt, %{
        "op" => "spawn",
        "session" => "m1",
        "topic" => "t1",
        "role" => "manager",
        "name" => "m1",
        "spawn" => %{"task" => "do", "done_when" => "d"}
      })

      Runtime.handle(rt, %{
        "op" => "spawn",
        "session" => "c1",
        "topic" => "t1",
        "role" => "child",
        "name" => "c1",
        "parent" => "m1",
        "spawn" => %{"task" => "x", "done_when" => "d"}
      })

      assert_receive {:root_gate, gate}, 10_000
      refute_received :root_up
      # the manager may launch at once (its own start is not behind the root), the child must not
      refute_received {:start, "c1"}
      send(gate, :go)
      assert_receive :root_up, 10_000
      assert_receive {:start, "c1"}, 10_000

      assert Enum.any?(1..500, fn _ ->
               Process.sleep(20)
               is_pid(Runtime.topic_state(rt, "t1").roots["t1"])
             end)

      assert Map.has_key?(Runtime.sessions(rt), "c1")
    end
  end
end
