defmodule Polianka.Edge.DeliveryTest do
  @moduledoc "Accepted messages survive a session server that is briefly gone: exactly once, in order."
  use ExUnit.Case, async: true
  alias Polianka.Edge.Delivery

  # a stand-in session server: up/down on demand, records what it received
  defmodule Sink do
    use Agent
    def start, do: Agent.start(fn -> %{up: true, got: [], seen: MapSet.new()} end)
    def set_up(a, v), do: Agent.update(a, &Map.put(&1, :up, v))
    def got(a), do: Agent.get(a, &Enum.reverse(&1.got))
    # like Session.Server: down -> exit :noproc; a cmd id is taken once
    def send(a, {cid, msg}) do
      unless Agent.get(a, & &1.up), do: exit({:noproc, {:gen_statem, :call, [:x]}})

      Agent.get_and_update(a, fn s ->
        if MapSet.member?(s.seen, cid),
          do: {:ok, s},
          else: {:ok, %{s | got: [msg | s.got], seen: MapSet.put(s.seen, cid)}}
      end)
    end
  end

  setup do
    {:ok, a} = Sink.start()
    on_exit(fn -> Process.alive?(a) && Agent.stop(a) end)
    %{a: a, sid: "ob-#{System.unique_integer([:positive])}"}
  end

  defp wait(f, ms \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + ms

    _ =
      Stream.repeatedly(f)
      |> Enum.find(fn v ->
        v ||
          (
            Process.sleep(10)
            System.monotonic_time(:millisecond) > deadline
          )
      end)

    f.() || flunk("timed out")
  end

  test "a send while the server is gone (:noproc) is retried and lands when it is back", %{a: a, sid: sid} do
    Sink.set_up(a, false)
    Delivery.deliver(sid, fn -> Sink.send(a, {"c1", "hello"}) end, base_ms: 5, max_ms: 20)
    Process.sleep(60)
    assert Sink.got(a) == []
    Sink.set_up(a, true)
    wait(fn -> Sink.got(a) == ["hello"] end)
  end

  test "{:error, :errored} is retried, other errors give up and do not block the next message", %{a: a, sid: sid} do
    me = self()
    n = :counters.new(1, [])

    Delivery.deliver(
      sid,
      fn ->
        :counters.add(n, 1, 1)
        if :counters.get(n, 1) < 3, do: {:error, :errored}, else: Sink.send(a, {"c1", "one"})
      end,
      base_ms: 1
    )

    Delivery.deliver(sid, fn -> {:error, :bad_request} end, on_fail: fn r -> send(me, {:failed, r}) end)
    Delivery.deliver(sid, fn -> Sink.send(a, {"c3", "three"}) end)
    assert_receive {:failed, "dead after 1 attempts: bad_request"}, 2_000
    wait(fn -> Sink.got(a) == ["one", "three"] end)
  end

  test "stress: 300 messages across server outages arrive exactly once, in order", %{a: a, sid: sid} do
    flapper =
      spawn(fn ->
        Enum.each(1..12, fn i ->
          Process.sleep(7)
          Sink.set_up(a, rem(i, 2) == 0)
        end)

        Sink.set_up(a, true)
      end)

    for i <- 1..300 do
      # a flaky caller re-sends some commands (a host that died before answering): dedup by cmd id
      Delivery.deliver(sid, fn -> Sink.send(a, {"c#{i}", i}) end, base_ms: 2, max_ms: 10)
      if rem(i, 50) == 0, do: Delivery.deliver(sid, fn -> Sink.send(a, {"c#{i}", i}) end, base_ms: 2, max_ms: 10)
      if rem(i, 25) == 0, do: Process.sleep(3)
    end

    ref = Process.monitor(flapper)
    assert_receive {:DOWN, ^ref, _, _, _}, 2_000
    wait(fn -> length(Sink.got(a)) == 300 end, 10_000)
    assert Sink.got(a) == Enum.to_list(1..300)
  end

  test "deliveries for different sessions do not wait on each other", %{a: a, sid: sid} do
    Sink.set_up(a, false)
    Delivery.deliver(sid, fn -> Sink.send(a, {"x", "blocked"}) end, base_ms: 50, deadline_ms: 1_000)
    me = self()
    Delivery.deliver(sid <> "-other", fn -> send(me, :other_ran) end)
    assert_receive :other_ran, 500
    Sink.set_up(a, true)
  end
end
