defmodule Polianka.Watches.HubWakeRestartTest do
  @moduledoc "Wakes through the command queue: held while the owner is away, merged on resume, open commands survive a Hub or queue restart."
  use ExUnit.Case, async: true
  alias Polianka.Watches
  alias Polianka.Watches.WakeRows

  defp r(out), do: %{exit: 0, stdout: out, stderr: "", ms: 1, error: false}

  # `wake` answers what the Agent holds (`:pending_resume` while the owner is away) and reports each real delivery
  defp start(name, topic) do
    me = self()
    {:ok, mode} = Agent.start_link(fn -> :pending_resume end)

    wake = fn o, text, d, m ->
      case Agent.get(mode, & &1) do
        :delivered ->
          send(me, {:wake, o, text, d, m})
          :delivered

        other ->
          other
      end
    end

    topic = "#{topic}-#{System.unique_integer([:positive])}"

    cfg = %{
      emit: fn t, n, p, tk -> send(me, {:emit, t, n, p, tk}) end,
      wake: wake,
      batch_ms: 20,
      min_every: 1,
      topic: topic,
      run: fn _, _, _, _ -> r("DONE") end
    }

    start_supervised!({Watches, name: name, cfg: cfg})
    {mode, cfg}
  end

  defp reg(hub, name) do
    spec = %{name: name, check: "squeue", done_when: %{regex: "DONE"}, wake: "look", every: 60}
    {:ok, _, _} = Watches.register(hub, spec, %{owner: "s1", node: "s1"})
  end

  defp held!(n),
    do:
      for(_ <- 1..n, do: assert_receive({:emit, "watch.event", "s1", %{"kind" => "wake", "state" => "held"}, _}, 3000))

  defp two_held(hub) do
    reg(hub, "j1")
    held!(1)
    reg(hub, "j2")
    held!(1)
  end

  defp queue_pid(topic), do: Registry.lookup(Polianka.Registry, {:cmd_queue, topic}) |> hd() |> elem(0)

  defp resume(hub, mode) do
    Agent.update(mode, fn _ -> :delivered end)
    Watches.owner_resumed(hub, "s1")
  end

  test "two batches wait for an away owner and come out as one wake on resume" do
    {mode, cfg} = start(:hwr_merge, "hwr-merge")
    two_held(:hwr_merge)
    assert length(WakeRows.load(cfg)) == 2
    resume(:hwr_merge, mode)
    assert_receive {:wake, "s1", _text, %{"watches" => ws}, :steer}, 5000
    assert length(ws) == 2
    assert_receive {:emit, "watch.event", "s1", %{"kind" => "wake", "state" => "delivered"}, _}, 3000
    assert_receive {:emit, "watch.event", "s1", %{"kind" => "wake", "state" => "delivered"}, _}, 3000
    refute_receive {:wake, _, _, _, _}, 300
    assert WakeRows.load(cfg) == []
  end

  test "a hub killed while wakes are parked gets them back and delivers each once" do
    {mode, cfg} = start(:hwr_hub, "hwr-hub")
    two_held(:hwr_hub)
    old = Process.whereis(:hwr_hub)
    Process.exit(old, :kill)
    Process.sleep(100)
    assert Process.whereis(:hwr_hub) not in [nil, old]
    assert length(WakeRows.load(cfg)) == 2
    resume(:hwr_hub, mode)
    assert_receive {:wake, "s1", _, %{"watches" => ws}, :steer}, 5000
    assert length(ws) == 2
    assert_receive {:emit, "watch.event", "s1", %{"kind" => "wake", "state" => "delivered"}, _}, 3000
    refute_receive {:wake, _, _, _, _}, 300
    assert :sys.get_state(:hwr_hub).wakes == %{}
  end

  test "hub and queue both gone: the rows alone bring the parked wakes back" do
    {mode, cfg} = start(:hwr_both, "hwr-both")
    two_held(:hwr_both)
    q = queue_pid(cfg.topic)
    ref = Process.monitor(q)
    Process.exit(q, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}, 1000
    Process.exit(Process.whereis(:hwr_both), :kill)
    Process.sleep(100)
    assert length(WakeRows.load(cfg)) == 2
    resume(:hwr_both, mode)
    assert_receive {:wake, "s1", _, %{"watches" => ws}, :steer}, 5000
    assert length(ws) == 2
    assert_receive {:emit, "watch.event", "s1", %{"kind" => "wake", "state" => "delivered"}, _}, 3000
    refute_receive {:wake, _, _, _, _}, 300
  end

  test "an open command row exists while the wake is in flight and is dropped once delivered" do
    {mode, cfg} = start(:hwr_row, "hwr-row")
    reg(:hwr_row, "j1")
    held!(1)
    assert [{%{"op" => "send", "node" => "s1", "id" => "wake:" <> _}, "s1", [%{kind: "done"}]}] = WakeRows.load(cfg)
    resume(:hwr_row, mode)
    assert_receive {:wake, "s1", _, _, _}, 5000
    assert_receive {:emit, "watch.event", "s1", %{"kind" => "wake", "state" => "delivered"}, _}, 3000
    assert WakeRows.load(cfg) == []
  end
end
