defmodule Polianka.Tools.CardWakeRetryTest do
  use ExUnit.Case, async: true

  alias Polianka.Topic.CardWake

  @ask %{"id" => "a1"}

  defp run(opts) do
    test = self()

    base = [
      attempt: fn _n -> {:ok, "msg:carda1"} end,
      sleep: fn ms -> send(test, {:slept, ms}) end,
      head: fn -> 0 end,
      receipt: fn _cid, _after -> false end,
      open: fn -> true end,
      record: fn type, payload -> send(test, {:record, type, payload}) end,
      escalate: fn item -> send(test, {:escalate, item}) end
    ]

    CardWake.run(nil, "t_test", @ask, "2026-01-01T00:00:00Z", Keyword.merge(base, opts))
  end

  defp messages(acc \\ []) do
    receive do
      msg -> messages([msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "a first delivery with no receipt retries after 30 s" do
    assert :failed = run(receipt: fn _cid, _after -> false end)
    msgs = messages()

    assert [{:slept, 30_000} | _] = Enum.filter(msgs, &match?({:slept, _}, &1))
    assert Enum.any?(msgs, &match?({:record, "wake.sent", %{"attempt" => 1, "result" => "ok", "key" => "carda1"}}, &1))
    assert Enum.any?(msgs, &match?({:record, "wake.sent", %{"attempt" => 2}}, &1))
  end

  test "a receipt stops the loop after the first attempt that gets one" do
    assert :received = run(receipt: fn _cid, _after -> true end)
    msgs = messages()

    assert [{:slept, 30_000}] = Enum.filter(msgs, &match?({:slept, _}, &1))
    refute Enum.any?(msgs, &match?({:record, "wake.failed", _}, &1))
    refute Enum.any?(msgs, &match?({:escalate, _}, &1))
  end

  test "the open check reads the topic rows tuple: an unanswered ask is open, an answered or missing one is not" do
    assert CardWake.ask_open?({:ok, [%{"id" => "a1", "answer" => nil}]}, "a1")
    refute CardWake.ask_open?({:ok, [%{"id" => "a1", "answer" => %{"option" => "approve"}}]}, "a1")
    refute CardWake.ask_open?({:ok, [%{"id" => "b2", "answer" => nil}]}, "a1")
  end

  test "a failed read keeps the wake open so it is retried" do
    assert CardWake.ask_open?({:error, :timeout}, "a1")
  end

  test "without an open stub, a topic that is not running keeps retrying and fails after 4 attempts" do
    assert :failed = run(open: nil, receipt: fn _cid, _after -> false end)
    msgs = messages()
    assert Enum.count(msgs, &match?({:record, "wake.sent", _}, &1)) == 4
    assert {:escalate, _} = List.keyfind(msgs, :escalate, 0)
  end

  test "after 4 failed attempts it records wake.failed and queues a now item for the manager" do
    assert :failed = run(attempt: fn _n -> {:error, :boom} end)
    msgs = messages()

    assert Enum.filter(msgs, &match?({:slept, _}, &1)) ==
             [{:slept, 30_000}, {:slept, 60_000}, {:slept, 120_000}, {:slept, 30_000}]

    assert Enum.any?(msgs, &match?({:record, "wake.failed", %{"attempts" => 4}}, &1))
    assert {:escalate, %{"kind" => "now", "needs" => true}} = List.keyfind(msgs, :escalate, 0)
  end

  test "an answered card stops retrying without a failure" do
    assert :closed = run(attempt: fn _n -> {:error, :boom} end, open: fn -> false end)
    msgs = messages()

    assert [{:slept, 30_000}] = Enum.filter(msgs, &match?({:slept, _}, &1))
    refute Enum.any?(msgs, &match?({:record, "wake.failed", _}, &1))
  end

  test "a card that is no longer wakeable is not retried" do
    assert :not_wakeable = run(attempt: fn _n -> {:error, :not_wakeable} end)
    msgs = messages()

    assert Enum.filter(msgs, &match?({:slept, _}, &1)) == []

    assert [{:record, "wake.sent", %{"result" => "error: :not_wakeable"}}] =
             Enum.filter(msgs, &match?({:record, _, _}, &1))
  end
end
