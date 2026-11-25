defmodule Polianka.Commands.QueueTest do
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Polianka.Commands.Queue

  setup do
    unless Process.whereis(Polianka.Commands.QueueSup),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Commands.QueueSup, strategy: :one_for_one})

    {:ok, topic: "q-#{System.unique_integer([:positive])}"}
  end

  # a command whose attempts wait for the test: {:try, id, pid} then the test answers {:ans, reply}
  defp item(id, node, extra \\ %{}) do
    me = self()
    now = DateTime.to_iso8601(DateTime.utc_now())
    cmd = Map.merge(%{"id" => id, "op" => "rpc", "node" => node, "created_at" => now}, extra)

    attempt = fn ->
      send(me, {:try, id, self()})

      receive do
        {:ans, r} -> r
      end
    end

    %{id: id, cmd: cmd, frame: %{"op" => "rpc"}, reply_to: me, send: attempt}
  end

  defp result(id) do
    receive do
      {:"$gen_cast", {:cmd_result, nil, %{"id" => ^id} = f}} -> f
    after
      3_000 -> flunk("no result for #{id}")
    end
  end

  test "a poison command is dead after 5 attempts and later commands still go out", %{topic: t} do
    Queue.submit(t, item("bad", "s1"))
    Queue.submit(t, item("good", "s1"))

    for _ <- 1..5 do
      assert_receive {:try, "bad", pid}, 3_000
      send(pid, {:ans, {:error, :busy}})
    end

    f = result("bad")
    refute f["ok"]
    assert f["error"] =~ "dead after 5 attempts"
    assert_receive {:try, "good", pid}, 1_000
    send(pid, {:ans, {:ok, %{"accepted" => true}}})
    assert result("good")["ok"]
    refute_receive {:try, "bad", _}, 200
  end

  test "a permanent error is dead at once" , %{topic: t} do
    Queue.submit(t, item("p", "s1"))
    assert_receive {:try, "p", pid}
    send(pid, {:ans, {:error, "no such session"}})
    assert result("p")["error"] =~ "dead after 1 attempts"
  end

  test "a steer overtakes a queued follow_up for the same node", %{topic: t} do
    Queue.submit(t, item("head", "s1"))
    assert_receive {:try, "head", head}
    Queue.submit(t, item("fu", "s1", %{"rpc" => %{"type" => "follow_up"}}))
    Queue.submit(t, item("st", "s1", %{"rpc" => %{"type" => "steer"}}))
    send(head, {:ans, {:ok, %{}}})
    assert_receive {:try, "st", p1}, 1_000
    refute_receive {:try, "fu", _}, 100
    send(p1, {:ans, {:ok, %{}}})
    assert_receive {:try, "fu", p2}, 1_000
    send(p2, {:ans, {:ok, %{}}})
  end

  test "different nodes do not wait for each other", %{topic: t} do
    Queue.submit(t, item("a", "s1"))
    Queue.submit(t, item("b", "s2"))
    assert_receive {:try, "a", _}
    assert_receive {:try, "b", _}, 500
  end

  test "an id handed over again is sent once and answers the new owner", %{topic: t} do
    Queue.submit(t, item("dup", "s1"))
    assert_receive {:try, "dup", pid}
    Queue.submit(t, item("dup", "s1"))
    refute_receive {:try, "dup", _}, 200
    send(pid, {:ans, {:ok, %{}}})
    assert result("dup")["ok"]
  end

  test "sweep expires a queued command past its 24 h message deadline", %{topic: t} do
    Queue.submit(t, item("hold", "s1"))
    assert_receive {:try, "hold", _}
    old = DateTime.utc_now() |> DateTime.add(-25 * 3600) |> DateTime.to_iso8601()
    Queue.submit(t, item("old", "s1", %{"created_at" => old}))
    Queue.sweep(t)
    f = result("old")
    refute f["ok"]
    assert f["error"] =~ "expired"
  end

  property "no command stays open: every submitted command ends with exactly one result", %{topic: t} do
    check all plan <- list_of(member_of([:ok, :perm, :flaky, :old]), min_length: 1, max_length: 5), max_runs: 12 do
      ids = for {k, i} <- Enum.with_index(plan), do: {"#{t}-#{i}-#{System.unique_integer([:positive])}", k, "s#{rem(i, 2)}"}

      for {id, k, node} <- ids do
        extra = if k == :old, do: %{"created_at" => DateTime.utc_now() |> DateTime.add(-25 * 3600) |> DateTime.to_iso8601()}, else: %{}
        Queue.submit(t, item(id, node, extra))
      end

      answer = fn _id, k, n ->
        case {k, n} do
          {:ok, _} -> {:ok, %{}}
          {:flaky, 1} -> {:error, :busy}
          {:flaky, _} -> {:ok, %{}}
          _ -> {:error, "refused"}
        end
      end

      serve(ids, answer, %{}, length(ids))
      Queue.sweep(t)
      assert Queue.snapshot(t) == []
    end
  end

  # answer every attempt until each command has reported once
  defp serve(_ids, _answer, _tries, 0), do: :ok

  defp serve(ids, answer, tries, open) do
    receive do
      {:try, id, pid} ->
        {_, k, _} = List.keyfind(ids, id, 0)
        n = Map.get(tries, id, 0) + 1
        send(pid, {:ans, answer.(id, k, n)})
        serve(ids, answer, Map.put(tries, id, n), open)

      {:"$gen_cast", {:cmd_result, nil, %{"id" => id}}} ->
        assert id in Enum.map(ids, &elem(&1, 0))
        serve(ids, answer, tries, open - 1)
    after
      6_000 -> flunk("commands still open: #{open}")
    end
  end
end
