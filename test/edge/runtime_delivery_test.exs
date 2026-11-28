defmodule Polianka.Edge.RuntimeDeliveryTest do
  use ExUnit.Case, async: false
  alias Polianka.Edge.Runtime

  @moduletag :tmp_dir

  defmodule FlakySession do
    @moduledoc false
    # the first 3 sends exit :noproc (session server relaunching), then succeed
    def send_message(id, text, _opts \\ []) do
      n = :counters.get(:persistent_term.get({__MODULE__, :c}), 1)
      if text =~ "hello", do: :counters.add(:persistent_term.get({__MODULE__, :c}), 1, 1)

      if text =~ "hello" and n < 3 do
        exit({:noproc, {:gen_statem, :call, [id]}})
      else
        send(:persistent_term.get({__MODULE__, :test}), {:fake, {:send_message, id, text}})
        :ok
      end
    end

    def steer(id, text, opts \\ []), do: send_message(id, text, opts)
    def note_human(_id, _text), do: :ok
    def info(_), do: %{status: :idle}
    def request(_, _), do: :ok
  end

  test "a message sent while the session server is absent is retried, not lost", %{tmp_dir: dir} do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    :persistent_term.put({FlakySession, :test}, self())
    :persistent_term.put({FlakySession, :c}, :counters.new(1, []))
    rt = :"rt_d_#{System.unique_integer([:positive])}"
    me = self()

    {:ok, _} =
      Runtime.start_link(
        name: rt,
        root: Path.join(dir, "rt"),
        edge: "edged",
        link: nil,
        start: fn o ->
          send(me, {:start, o})
          {:ok, self()}
        end,
        stop: fn _ -> :ok end,
        session: FlakySession
      )

    Polianka.TestLease.hold(rt, ["t1"])

    Runtime.handle(rt, %{
      "op" => "spawn",
      "session" => "d1",
      "topic" => "t1",
      "role" => "worker",
      "name" => "w",
      "spawn" => %{"task" => "do", "done_when" => "d"}
    })

    assert_receive {:fake, {:send_message, "d1", _}}, 5000

    Runtime.handle(rt, %{
      "op" => "rpc",
      "session" => "d1",
      "actor" => "human",
      "via" => "web",
      "id" => "x1",
      "rpc" => %{"type" => "prompt", "message" => "hello there"}
    })

    assert_receive {:fake, {:send_message, "d1", "hello there"}}, 5000
    refute_receive {:fake, {:send_message, "d1", "hello there"}}, 500
  end

  defmodule DeadSession do
    @moduledoc false
    def send_message(id, text, _opts \\ []) do
      if text =~ "lost",
        do: exit({:noproc, {:gen_statem, :call, [id]}}),
        else:
          (
            send(:persistent_term.get({__MODULE__, :test}), {:fake, {:send_message, id, text}})
            :ok
          )
    end

    def steer(id, text, opts \\ []), do: send_message(id, text, opts)
    def note_human(_id, _text), do: :ok
    def info(_), do: %{status: :idle}
    def request(_, _), do: :ok
  end

  test "H9/H5: a message the outbox gives up on turns its bubble to failed instead of staying delivered", %{
    tmp_dir: dir
  } do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    Polianka.Config.put_test(:outbox_deadline_ms, 300)
    on_exit(fn -> Polianka.Config.delete_test(:outbox_deadline_ms) end)
    :persistent_term.put({DeadSession, :test}, self())
    rt = :"rt_x_#{System.unique_integer([:positive])}"
    me = self()

    {:ok, _} =
      Runtime.start_link(
        name: rt,
        root: Path.join(dir, "rt"),
        edge: "edgex",
        link: nil,
        publish: fn id, topic, ev -> send(me, {:pub, id, topic, ev}) end,
        start: fn o ->
          send(me, {:start, o})
          {:ok, self()}
        end,
        stop: fn _ -> :ok end,
        session: DeadSession
      )

    Polianka.TestLease.hold(rt, ["t1"])

    Runtime.handle(rt, %{
      "op" => "spawn",
      "session" => "x1",
      "topic" => "t1",
      "role" => "worker",
      "name" => "w",
      "spawn" => nil
    })

    assert_receive {:start, _}, 5000

    Runtime.handle(rt, %{
      "op" => "rpc",
      "session" => "x1",
      "actor" => "human",
      "via" => "web",
      "id" => "c9",
      "rpc" => %{"type" => "prompt", "message" => "lost message"}
    })

    assert_receive {:pub, "x1", "t1", %{"type" => "input.delivered", "payload" => %{"how" => "failed", "cmd" => "c9"}}},
                   5000
  end

  defmodule StuckSession do
    @moduledoc false
    # a session server that answers sends but stalls on info/note_human calls (busy gen_statem)
    def send_message(id, text, _opts \\ []),
      do:
        (
          send(:persistent_term.get({__MODULE__, :test}), {:fake, {:send_message, id, text}})
          :ok
        )

    def steer(id, text, opts \\ []), do: send_message(id, text, opts)

    def note_human(_id, _text),
      do:
        (
          Process.sleep(2_000)
          :ok
        )

    def note_human_async(_id, _text), do: :ok

    def info(_),
      do:
        (
          Process.sleep(5_000)
          %{status: :working}
        )

    def info(_, t),
      do:
        (
          Process.sleep(t)
          exit({:timeout, {:gen_statem, :call, []}})
        )

    def request(_, _), do: :ok
  end

  test "a human send is acked fast even when the session server stalls on calls", %{tmp_dir: dir} do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    :persistent_term.put({StuckSession, :test}, self())
    rt = :"rt_s_#{System.unique_integer([:positive])}"
    me = self()

    {:ok, _} =
      Runtime.start_link(
        name: rt,
        root: Path.join(dir, "rt"),
        edge: "edges",
        link: nil,
        start: fn o ->
          send(me, {:start, o})
          {:ok, self()}
        end,
        stop: fn _ -> :ok end,
        session: StuckSession
      )

    Polianka.TestLease.hold(rt, ["t1"])

    Runtime.handle(rt, %{
      "op" => "spawn",
      "session" => "s1",
      "topic" => "t1",
      "role" => "worker",
      "name" => "w",
      "spawn" => %{"task" => "do", "done_when" => "d"}
    })

    assert_receive {:fake, {:send_message, "s1", _}}, 5000
    t0 = System.monotonic_time(:millisecond)

    r =
      Runtime.handle(rt, %{
        "op" => "rpc",
        "session" => "s1",
        "actor" => "human",
        "via" => "web",
        "id" => "x2",
        "rpc" => %{"type" => "prompt", "message" => "hello", "streamingBehavior" => "steer"}
      })

    assert %{"accepted" => true} = r
    assert System.monotonic_time(:millisecond) - t0 < 1_000
    assert_receive {:fake, {:send_message, "s1", "hello"}}, 2000
  end
end
