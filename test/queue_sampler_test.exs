defmodule Polianka.QueueSamplerTest do
  @moduledoc """
  Long mailboxes of registered topic, edge, session and writer processes reach slow.log, once per
  `Health.Sampler` tick, and only when one is at `queue_sample_min`.
  """
  use ExUnit.Case, async: false
  alias Polianka.{QueueSampler, SlowLog}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    start_supervised!({SlowLog, dir: dir})
    {:ok, log: Path.join(dir, "slow.log")}
  end

  # a process registered under `key` whose mailbox holds `n` messages it never reads
  defp stuck(key, n) do
    parent = self()

    pid =
      spawn_link(fn ->
        {:ok, _} = Registry.register(Polianka.Registry, key, nil)
        send(parent, :registered)

        receive do
          :never -> :ok
        end
      end)

    assert_receive :registered
    for i <- 1..n, do: send(pid, {:m, i})
    pid
  end

  defp queue_lines(log) do
    SlowLog.sync()

    case File.read(log) do
      {:ok, s} ->
        s |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1) |> Enum.filter(&(&1["kind"] == "queue_len"))

      _ ->
        []
    end
  end

  test "summarize keeps only queues at the minimum, longest first, and counts them" do
    es = [{:topic, "a", 3}, {:session, "s1", 40}, {:writer, "w", 12}, {:topic_edge, {:i, "t"}, 10}, {:topic, "b", 9}]
    assert %{max: 40, over: 3, top: [first, second, third]} = QueueSampler.summarize(es, 10)
    assert first == %{kind: :session, id: ~s("s1"), len: 40}
    assert second.len == 12
    assert third.kind == :topic_edge
    assert QueueSampler.summarize(es, 41) == nil
    assert QueueSampler.summarize([], 1) == nil
  end

  test "sample writes one queue_len line naming the stuck process, none when queues are short", %{log: log} do
    uniq = "qs#{System.unique_integer([:positive])}"
    stuck({:topic, uniq}, 25)
    stuck({:topic_edge, :inst, uniq}, 15)

    assert :ok = QueueSampler.sample(1_000)
    assert queue_lines(log) == []

    assert :ok = QueueSampler.sample(10)
    assert [line] = queue_lines(log)
    assert line["ms"] >= 25
    assert %{"over" => over, "top" => top} = line["meta"]
    assert over >= 2
    assert top =~ ~s(topic "#{uniq}" 25)
    assert top =~ ~s(topic_edge {:inst, "#{uniq}"} 15)
  end

  test "Health.Sampler runs the queue sampler on its tick", %{log: log} do
    uniq = "qs#{System.unique_integer([:positive])}"
    stuck({:writer, uniq}, 30)
    start_supervised!({Polianka.Health.Sampler, name: :queue_sampler_tick_test, interval_ms: 60_000})

    Polianka.TestWait.until(fn -> queue_lines(log) != [] end)
    assert [%{"meta" => %{"top" => top}} | _] = queue_lines(log)
    assert top =~ ~s(writer "#{uniq}" 30)
  end
end
