defmodule Polianka.Edge.SteerQueueTest do
  @moduledoc """
  A message to a session is never dropped or reported failed: while the session is busy, while a tool is
  running, while the runtime itself is blocked (a reload, a slow call), and during a model switch. It is
  shown queued and delivered in order.
  """
  use ExUnit.Case, async: false
  alias Polianka.Edge.Runtime

  @moduletag :tmp_dir

  defmodule Fake do
    @moduledoc false
    # `info` reports what the test set: idle, busy in a turn, a tool in flight
    def send_message(id, text, _opts \\ []),
      do:
        (
          note({:send_message, id, text})
          :ok
        )

    def steer(id, text, _opts \\ []),
      do:
        (
          note({:steer, id, text})
          :ok
        )

    def note_human(_id, _text), do: :ok
    def note_human_async(_id, _text), do: :ok
    def request(_, _), do: :ok
    def info(id), do: info(id, 1_000)
    def info(_id, _t), do: :persistent_term.get({__MODULE__, :info}, %{status: :idle})
    defp note(m), do: send(:persistent_term.get({__MODULE__, :test}), {:fake, m})
  end

  setup %{tmp_dir: dir} do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    :persistent_term.put({Fake, :test}, self())
    :persistent_term.put({Fake, :info}, %{status: :idle})
    on_exit(fn -> Polianka.Config.delete_test(:runtime_call_ms) end)
    rt = :"rt_sq_#{System.unique_integer([:positive])}"
    me = self()
    # model and thinking picks are settings records: the store and the runner that applies them
    store = Polianka.Records.ReconcilerKit.start_store(:event_store)
    Application.put_env(:polianka, Polianka.Records.Settings, store: store, edge: rt)
    on_exit(fn -> Application.delete_env(:polianka, Polianka.Records.Settings) end)

    {:ok, _} =
      Runtime.start_link(
        name: rt,
        root: Path.join(dir, "rt"),
        edge: "eq",
        link: nil,
        start: fn o ->
          send(me, {:start, o})
          {:ok, self()}
        end,
        stop: fn _ -> :ok end,
        session: Fake,
        publish: fn sid, topic, ev -> send(me, {:pub, sid, topic, ev}) end
      )

    Polianka.TestLease.hold(rt, ["t1"])
    Polianka.Test.SettingsEdge.runner(store)

    Runtime.handle(rt, %{
      "op" => "spawn",
      "session" => "q1",
      "topic" => "t1",
      "role" => "worker",
      "name" => "w",
      "spawn" => %{"task" => "do", "done_when" => "d"}
    })

    assert_receive {:fake, {:send_message, "q1", _}}, 5_000
    {:ok, rt: rt, store: store}
  end

  defp web_send(rt, id, text, extra \\ %{}) do
    rpc = Map.merge(%{"type" => "prompt", "message" => text, "streamingBehavior" => "steer"}, extra)

    Runtime.handle(rt, %{"op" => "rpc", "session" => "q1", "actor" => "human", "via" => "web", "id" => id, "rpc" => rpc})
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

  defp delivered_how(id) do
    receive do
      {:pub, "q1", _, %{"type" => "input.delivered", "payload" => %{"cmd" => ^id, "how" => how}}} -> how
    after
      2_000 -> :none
    end
  end

  defp delivered_reason(id) do
    receive do
      {:pub, "q1", _, %{"type" => "input.delivered", "payload" => %{"cmd" => ^id, "reason" => reason}}} -> reason
    after
      2_000 -> :none
    end
  end

  test "a send to a session busy in a turn is accepted, queued and handed to jcode as a steer", %{rt: rt} do
    :persistent_term.put({Fake, :info}, %{status: :working, busy: "turn running"})
    r = web_send(rt, "b1", "steer me")
    assert %{"accepted" => true, "queued" => true, "detail" => "queued: " <> _} = r
    assert_receive {:fake, {:steer, "q1", "steer me"}}, 2_000
    # the steer (the web's default send) is shown queued, not "delivered"
    assert delivered_how("b1") == "queued"
  end

  test "the queued input.delivered says why it waits: the busy reason jcode gave", %{rt: rt} do
    :persistent_term.put({Fake, :info}, %{status: :working, busy: "turn running"})
    r = web_send(rt, "b2", "steer me too")
    assert %{"accepted" => true, "queued" => true} = r
    assert delivered_reason("b2") == "turn running"
  end

  test "a follow-up while a tool is in flight is queued and delivered once", %{rt: rt} do
    :persistent_term.put({Fake, :info}, %{status: :working, busy: "tool running: bash"})
    r = web_send(rt, "t1", "after the tool", %{"type" => "follow_up"})
    assert %{"accepted" => true, "queued" => true} = r
    assert_receive {:fake, {:send_message, "q1", "after the tool"}}, 2_000
    refute_receive {:fake, {:send_message, "q1", "after the tool"}}, 300
    assert delivered_how("t1") == "queued"
  end

  test "an idle session gets it as delivered, not queued", %{rt: rt} do
    r = web_send(rt, "i1", "hello idle")
    assert %{"accepted" => true} = r
    refute r["queued"]
    assert_receive {:fake, {:steer, "q1", "hello idle"}}, 2_000
    assert delivered_how("i1") in ["prompt", "steer"]
  end

  describe "a runtime that does not answer in time (a reload, a slow call)" do
    test "a message to a live session is accepted at once and delivered once while the runtime is busy", %{rt: rt} do
      Polianka.Config.put_test(:runtime_call_ms, 150)
      wait_live(rt, "q1")
      :sys.suspend(edge(rt))
      r = web_send(rt, "r1", "while blocked")
      assert %{"accepted" => true, "session" => "q1"} = r
      refute r["queued"]
      :sys.resume(edge(rt))
      assert_receive {:fake, {:steer, "q1", "while blocked"}}, 2_000
      refute_receive {:fake, {:steer, "q1", "while blocked"}}, 300
    end

    test "messages sent while the runtime is busy are delivered in order", %{rt: rt} do
      Polianka.Config.put_test(:runtime_call_ms, 150)
      wait_live(rt, "q1")
      :sys.suspend(edge(rt))
      for n <- 1..3, do: assert(%{"accepted" => true, "session" => "q1"} = web_send(rt, "o#{n}", "m#{n}"))
      :sys.resume(edge(rt))
      assert_receive {:fake, {:steer, "q1", "m1"}}, 2_000
      assert_receive {:fake, {:steer, "q1", "m2"}}, 2_000
      assert_receive {:fake, {:steer, "q1", "m3"}}, 2_000
    end

    test "a model switch is queued and recorded when the runtime is free", %{rt: rt, store: store} do
      Polianka.Config.put_test(:runtime_call_ms, 150)
      :sys.suspend(edge(rt))

      r =
        Runtime.handle(rt, %{
          "op" => "rpc",
          "session" => "q1",
          "actor" => "human",
          "via" => "web",
          "id" => "sw1",
          "rpc" => %{"type" => "set_model", "provider" => "p", "modelId" => "m-x"}
        })

      assert %{"accepted" => true, "queued" => true} = r

      r2 =
        Runtime.handle(rt, %{
          "op" => "rpc",
          "session" => "q1",
          "actor" => "human",
          "via" => "web",
          "id" => "sw2",
          "rpc" => %{"type" => "set_thinking_level", "level" => "high"}
        })

      assert %{"accepted" => true, "queued" => true} = r2
      :sys.resume(edge(rt))
      # both picks are recorded as the session's wanted settings, the runner applies them
      Polianka.TestWait.until(fn ->
        match?(
          %{data: %{"model" => "p/m-x", "thinking" => "high"}},
          Polianka.Records.Store.get(store, "session_settings", "q1", "wanted")
        )
      end)
    end

    test "a read-only query that times out says so, it is not a message" do
      refute Runtime.message_cmd?(%{"op" => "rpc", "rpc" => %{"type" => "get_available_models"}})
      assert Runtime.message_cmd?(%{"op" => "rpc", "rpc" => %{"type" => "prompt", "message" => "x"}})
      assert Runtime.message_cmd?(%{"op" => "rpc", "args" => %{"rpc" => %{"type" => "steer", "message" => "x"}}})
      refute Runtime.message_cmd?(%{"op" => "spawn"})
    end
  end

  test "a message during a model switch goes through while the switch is in flight", %{rt: rt} do
    Polianka.Config.put_test(:runtime_call_ms, 150)
    # the switch waits on a busy session; a message sent meanwhile must not wait behind it
    sw =
      Task.async(fn ->
        Runtime.handle(rt, %{
          "op" => "rpc",
          "session" => "q1",
          "actor" => "human",
          "via" => "web",
          "id" => "sw3",
          "rpc" => %{"type" => "set_thinking_level", "level" => "low"}
        })
      end)

    r = web_send(rt, "ms1", "during the switch")
    assert %{"accepted" => true} = r
    assert_receive {:fake, {:steer, "q1", "during the switch"}}, 2_000
    assert %{"accepted" => true} = Task.await(sw, 10_000)
  end

  # the topic edge of q1 is the process that applies the topic's messages
  defp edge(rt), do: Polianka.Edge.TopicEdge.whereis(rt, Polianka.Edge.Router.topic_for(rt, {:sid, "q1"}))
end
