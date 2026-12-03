defmodule Polianka.Edge.CauseTest do
  # architecture B0 (R3): every stop, pause or close of a session records who asked and why, as a log line and as a
  # "cause" key of the lifecycle event published at the same place
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Cause

  defmodule IdleSession do
    @moduledoc false
    def info(_id), do: %{status: :idle, background: []}
    def send_message(_id, _text), do: :ok
    def note_human(_id, _text), do: :ok
    def request(_id, _body), do: :ok
  end

  setup do
    me = self()
    root = Path.join(System.tmp_dir!(), "pe-cause-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    Application.put_env(:polianka, :user_jcode_home, "/nonexistent/pe-test-jcode-home")
    # the cause lines are info logs; the suite default is :warning
    prev = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: prev) end)

    opts = [
      # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
      name: :"cause_rt#{System.unique_integer([:positive])}",
      root: root,
      edge: "e1",
      start: fn _ -> {:ok, self()} end,
      stop: fn id ->
        send(me, {:stop, id})
        :ok
      end,
      launch_attempts: 1,
      session: IdleSession,
      reap: fn _ -> :ok end,
      root_watch_ms: 0,
      build_poll_ms: 10,
      publish: fn sid, topic, ev -> send(me, {:pub, sid, topic, ev}) end
    ]

    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    rt = start_supervised!({Runtime, opts}, id: opts[:name])
    Polianka.TestLease.hold(opts[:name], ["t1"])
    _ = rt
    {:ok, rt: opts[:name]}
  end

  defp spawn_worker(rt, sid) do
    Runtime.handle(rt, %{
      "op" => "spawn",
      "session" => sid,
      "topic" => "t1",
      "role" => "worker",
      "name" => sid,
      "spawn" => %{"task" => "do it", "done_when" => "done"}
    })
  end

  test "Cause builds a map of the non-nil attributes and prints one sorted line" do
    c = Cause.new("close_topic", %{"actor" => "lili", "via" => nil, "now" => true})
    assert c == %{"kind" => "close_topic", "actor" => "lili", "now" => true}

    assert Cause.line(Map.merge(%{"topic" => "t1", "sid" => "s1"}, c)) ==
             "kind=close_topic actor=lili now=true sid=s1 topic=t1"

    assert Cause.of_row(%{"close_cause" => c}) == c
    assert Cause.of_row(%{}) == %{"kind" => "unknown"}

    assert Cause.from_command("kill", %{"actor" => "lili", "via" => "web"}, %{"detail" => "x"}) ==
             %{"kind" => "kill", "actor" => "lili", "via" => "web", "detail" => "x"}
  end

  test "a close_topic now names its actor, via and now in the log and in session.paused", %{rt: rt} do
    spawn_worker(rt, "w1")

    log =
      capture_log(fn ->
        Runtime.handle(rt, %{"op" => "close_topic", "topic" => "t1", "now" => true, "actor" => "lili", "via" => "cli"})
        assert_receive {:pub, "w1", "t1", %{"type" => "session.paused", "payload" => %{"cause" => cause}}}, 15_000
        assert %{"kind" => "close_topic", "actor" => "lili", "via" => "cli", "now" => true} = cause
      end)

    assert log =~ "edge cause: kind=close_topic actor=lili now=true sid=w1 topic=t1 via=cli"
  end

  test "a queued close carries its cause to the stop", %{rt: rt} do
    spawn_worker(rt, "w1")
    Runtime.handle(rt, %{"op" => "close_topic", "topic" => "t1", "actor" => "lili", "via" => "web"})

    assert_receive {:pub, "w1", "t1", %{"type" => "session.paused", "payload" => %{"cause" => cause}}}, 15_000
    assert %{"kind" => "close_topic", "actor" => "lili", "via" => "web", "now" => false} = cause
  end

  test "a kill records kind kill with the command's actor in session.stopped", %{rt: rt} do
    spawn_worker(rt, "k1")

    log =
      capture_log(fn ->
        Runtime.handle(rt, %{"op" => "kill", "node" => "k1", "actor" => "lili", "via" => "web", "reason" => "stuck"})
        assert_receive {:pub, "k1", "t1", %{"type" => "session.stopped", "payload" => %{"cause" => cause}}}, 15_000
        assert %{"kind" => "kill", "actor" => "lili", "via" => "web", "detail" => "stuck"} = cause
      end)

    assert log =~ "edge cause: kind=kill"
  end

  test "a pause records kind pause", %{rt: rt} do
    spawn_worker(rt, "p1")
    Runtime.handle(rt, %{"op" => "pause", "node" => "p1", "actor" => "lili", "via" => "web", "reason" => "manual"})

    assert_receive {:pub, "p1", "t1", %{"type" => "session.paused", "payload" => %{"cause" => %{"kind" => "pause"}}}},
                   15_000
  end
end
