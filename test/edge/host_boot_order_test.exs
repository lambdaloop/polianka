defmodule Polianka.Edge.HostBootOrderTest do
  @moduledoc "A topic's hosts (actions, watches, jobs) come up while its root is still starting, so hub_action has a host from boot."
  use ExUnit.Case, async: false
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.{Hosts, Slow}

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

  defp wait(f, n \\ 200) do
    cond do
      f.() -> :ok
      n == 0 -> flunk("timed out")
      true -> Process.sleep(20) && wait(f, n - 1)
    end
  end

  test "the actions host is registered before the root finishes starting", %{tmp_dir: dir} do
    repo = Path.join(dir, "repo")
    File.mkdir_p!(Path.join(repo, ".pi"))
    File.write!(Path.join([repo, ".pi", "hub.json"]), JSON.encode!(%{"actions" => %{}}))
    me = self()
    topic = "tb#{System.unique_integer([:positive])}"

    root_start = fn _opts ->
      send(me, {:root_gate, self()})

      receive do
        :go -> :ok
      end

      Agent.start(fn -> :root end)
    end

    run = fn _cmd, _cwd, _t, _env -> %{exit: 0, stdout: ["all DONE"], stderr: "", ms: 1, error: false} end
    name = :"rt_boot_#{System.unique_integer([:positive])}"

    {:ok, rt} =
      Runtime.start_link(
        root: Path.join(dir, "rt"),
        name: name,
        edge: "e",
        repo: repo,
        link: nil,
        session: FakeSession,
        root_start: root_start,
        watch_rows: {[], []},
        host_opts: [watch_cfg: %{run: run, batch_ms: 20, min_every: 1}],
        jobs_opts: [jcode_home: dir, tmpdir: dir, resync_ms: 600_000, tail_ms: 600_000],
        start: fn o ->
          send(me, {:start, o[:id]})
          {:ok, self()}
        end,
        stop: fn _ -> :ok end
      )

    Polianka.TestLease.hold(name, [topic])
    Runtime.handle(rt, %{"op" => "spawn", "session" => "m-#{topic}", "topic" => topic, "role" => "manager"})

    # the root start is held: the manager's hosts must already be up, not waiting for the root
    assert_receive {:root_gate, gate}, 10_000
    assert Slow.running?(Runtime.topic_state(rt, topic), {:root, topic})
    wait(fn -> is_pid(Hosts.actions(topic)) end)
    assert is_pid(Hosts.actions(topic))
    refute is_pid(Runtime.topic_state(rt, topic).roots[topic])

    send(gate, :go)
    wait(fn -> is_pid(Runtime.topic_state(rt, topic).roots[topic]) end)
    assert is_pid(Hosts.actions(topic))
  end

  test "a resumed manager starts its topic's root when the first start failed", %{tmp_dir: dir} do
    repo = Path.join(dir, "repo")
    File.mkdir_p!(Path.join(repo, ".pi"))
    File.write!(Path.join([repo, ".pi", "hub.json"]), JSON.encode!(%{"actions" => %{}}))
    me = self()
    topic = "tr#{System.unique_integer([:positive])}"
    m = "m-#{topic}"
    tries = :counters.new(1, [])

    # the first start fails: the manager is up with no root, as after a boot that skipped it
    root_start = fn _opts ->
      :counters.add(tries, 1, 1)

      if :counters.get(tries, 1) == 1 do
        send(me, :root_failed)
        {:error, :boom}
      else
        send(me, {:root_gate, self()})

        receive do
          :go -> :ok
        end

        Agent.start(fn -> :root end)
      end
    end

    run = fn _cmd, _cwd, _t, _env -> %{exit: 0, stdout: ["all DONE"], stderr: "", ms: 1, error: false} end
    name = :"rt_resume_#{System.unique_integer([:positive])}"

    {:ok, rt} =
      Runtime.start_link(
        root: Path.join(dir, "rt"),
        name: name,
        edge: "e",
        repo: repo,
        link: nil,
        session: FakeSession,
        root_start: root_start,
        watch_rows: {[], []},
        host_opts: [watch_cfg: %{run: run, batch_ms: 20, min_every: 1}],
        jobs_opts: [jcode_home: dir, tmpdir: dir, resync_ms: 600_000, tail_ms: 600_000],
        start: fn o ->
          send(me, {:start, o[:id]})
          {:ok, self()}
        end,
        stop: fn _ -> :ok end
      )

    Polianka.TestLease.hold(name, [topic])
    Runtime.handle(rt, %{"op" => "spawn", "session" => m, "topic" => topic, "role" => "manager"})
    assert_receive :root_failed, 10_000
    wait(fn -> not Slow.running?(Runtime.topic_state(rt, topic), {:root, topic}) end)
    refute is_pid(Runtime.topic_state(rt, topic).roots[topic])

    # reopening the manager starts the root again (before the fix, nothing started it)
    Runtime.handle(rt, %{"op" => "pause", "session" => m})
    Runtime.handle(rt, %{"op" => "resume", "session" => m})
    assert_receive {:root_gate, gate}, 10_000
    send(gate, :go)
    wait(fn -> is_pid(Runtime.topic_state(rt, topic).roots[topic]) end)
  end
end
