defmodule Polianka.Session.EmitHoldTest do
  @moduledoc """
  The event path of a session without core on its node: a link error must not crash the session (it used to be a
  `{:ok, _} =` match), the event is held and retried with the same id. The held-events buffer drops past its cap
  loudly: one warning per overflow burst and a count in `Polianka.Counters` (`/health`).
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias Polianka.Counters
  alias Polianka.Session.{Emit, SinkHold}

  defmodule FakeLink do
    @moduledoc false
    use GenServer
    def start_link(name), do: GenServer.start_link(__MODULE__, [], name: name)
    def set(name, answer), do: GenServer.call(name, {:answer, answer})
    def seen(name), do: GenServer.call(name, :seen)
    @impl true
    def init(_), do: {:ok, %{answer: :ok, seen: []}}
    @impl true
    def handle_cast(_live_or_delta, s), do: {:noreply, s}

    @impl true
    def handle_call({:answer, a}, _f, s), do: {:reply, :ok, %{s | answer: a}}
    def handle_call(:seen, _f, s), do: {:reply, Enum.reverse(s.seen), s}

    def handle_call({:pub, _sid, _topic, ev}, _f, %{answer: :ok} = s),
      do: {:reply, {:ok, ev["id"]}, %{s | seen: [ev | s.seen]}}

    def handle_call({:pub, _sid, _topic, _ev}, _f, %{answer: {:error, _} = e} = s), do: {:reply, e, s}
  end

  setup do
    old = Application.get_env(:polianka, :test_event_sink)
    Application.put_env(:polianka, :test_event_sink, :remote)
    Counters.ensure()
    Counters.reset()
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    link = :"emit_hold_link_#{System.unique_integer([:positive])}"
    {:ok, _} = start_supervised({FakeLink, link})

    on_exit(fn ->
      Application.put_env(:polianka, :test_event_sink, old)
      Counters.reset()
    end)

    d = %{
      id: "s1",
      jsid: "js1",
      topic: "t_emit_hold",
      link: link,
      conn: nil,
      published: 0,
      dropped: 0,
      sink_backlog: nil,
      sink_wait: nil,
      seen_seq: nil,
      committed_seq: :none,
      jcode_seq: nil
    }

    {:ok, d: d, link: link}
  end

  defp done(i), do: %{"ev" => "tool_done", "call_id" => "c#{i}", "name" => "bash", "output" => "o#{i}"}

  test "a link error is held, not a MatchError, and the retry sends it with the same id", %{d: d, link: link} do
    FakeLink.set(link, {:error, :timeout})

    log = capture_log(fn -> send(self(), {:d, Emit.publish(d, done(1))}) end)
    assert_received {:d, d1}
    assert log =~ "held for retry"
    assert SinkHold.pending(d1) == 1
    assert d1.dropped == 0
    assert {1, [%{"id" => id}]} = d1.sink_backlog

    # behind a held event the next one queues (order), even when the link answers again
    FakeLink.set(link, :ok)
    d2 = Emit.publish(d1, done(2))
    assert SinkHold.pending(d2) == 2
    assert FakeLink.seen(link) == []

    d3 = SinkHold.retry(d2)
    assert d3.sink_backlog == nil
    assert [%{"id" => ^id}, %{"payload" => %{"call_id" => "c2"}}] = FakeLink.seen(link)
  end

  test "a refusal of edge.db is not held twice (the link client keeps it)", %{d: d, link: link} do
    FakeLink.set(link, {:error, {:store, :enospc}})
    log = capture_log(fn -> send(self(), {:d, Emit.publish(d, done(1))}) end)
    assert_received {:d, d1}
    assert log =~ "the link client retries it"
    assert d1.sink_backlog == nil
    assert d1.published == 1
  end

  test "past the cap events are dropped: counted, one warning per burst", %{d: d} do
    n = 2_000
    held = Enum.reduce(1..n, d, fn i, acc -> SinkHold.enqueue(acc, %{"id" => "e#{i}"}, :down) end)
    assert SinkHold.pending(held) == n

    log =
      capture_log([level: :warning], fn ->
        send(self(), {:d, Enum.reduce(1..5, held, fn i, acc -> SinkHold.enqueue(acc, %{"id" => "x#{i}"}, :down) end)})
      end)

    assert_received {:d, over}
    assert over.dropped == 5
    assert SinkHold.pending(over) == n
    assert length(String.split(log, "sink backlog full")) == 2
    assert Counters.count(:sink_hold_dropped) == 5
    assert %{"fallback:sink_hold_dropped" => %{"count" => 5}} = Counters.report()
  end
end
