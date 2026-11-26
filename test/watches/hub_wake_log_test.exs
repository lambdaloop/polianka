defmodule Polianka.Watches.HubWakeLogTest do
  use ExUnit.Case, async: false
  alias Polianka.Watches
  alias Polianka.Watches.Wake

  defp r(out), do: %{exit: 0, stdout: out, stderr: "", ms: 1, error: false}

  setup do
    unless Process.whereis(Polianka.Commands.QueueSup),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Commands.QueueSup, strategy: :one_for_one})

    dir = Path.join(System.tmp_dir!(), "pe_wakelog_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    store = :wake_flag_store
    opts = [path: Path.join(dir, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off]
    start_supervised!({Polianka.EventStore, opts})
    topic = "wk-#{System.unique_integer([:positive])}"
    :ok = Polianka.Flags.set(:command_log, topic, true, store)
    on_exit(fn -> Polianka.Flags.set(:command_log, topic, false, store) end)
    {:ok, topic: topic}
  end

  defp start(topic, wake) do
    me = self()
    name = :hubw_test
    emit = fn t, n, p, tk -> send(me, {:emit, t, n, p, tk}) end
    cfg = %{emit: emit, wake: wake, batch_ms: 20, min_every: 1, topic: topic, run: fn _, _, _, _ -> r("DONE") end}
    start_supervised!({Watches, name: name, cfg: cfg})
    name
  end

  defp reg(hub) do
    spec = %{name: "j", check: "squeue", done_when: %{regex: "DONE"}, wake: "look", every: 60}
    Watches.register(hub, spec, %{owner: "s1", node: "s1"})
  end

  test "flag on: a flushed batch goes out as one command and is marked delivered", %{topic: t} do
    me = self()
    hub = start(t, fn o, text, d, m -> send(me, {:wake, o, text, d, m}); :delivered end)
    {:ok, _, _} = reg(hub)
    assert_receive {:wake, "s1", text, %{"kinds" => ["done"]}, _}, 2000
    assert text =~ "DONE"
    assert_receive {:emit, "watch.event", "s1", %{"kind" => "wake", "state" => "delivered"}, _}, 2000
    refute_receive {:wake, _, _, _, _}, 300
  end

  test "flag on: a transient failure is retried by the queue, not by the hub", %{topic: t} do
    me = self()
    {:ok, n} = Agent.start_link(fn -> 0 end)
    wake = fn o, _, _, _ ->
      send(me, {:try, o})
      if Agent.get_and_update(n, &{&1, &1 + 1}) < 2, do: :pending_resume, else: :delivered
    end

    hub = start(t, wake)
    {:ok, _, _} = reg(hub)
    assert_receive {:emit, "watch.event", "s1", %{"kind" => "wake", "state" => "delivered"}, _}, 5000
    assert Agent.get(n, & &1) == 3
  end

  test "Wake.merge caps at 50 and drops duplicates, command ids are stable" do
    items = for i <- 1..60, do: %{id: "w", kind: "done", at: i, text: "t"}
    assert length(Wake.merge([], items, &{&1.id, &1.at})) == 50
    assert Wake.merge([hd(items)], [hd(items)], &{&1.id, &1.at}) == [hd(items)]
    assert Wake.flush_delay(items, 20) == 0 and Wake.flush_delay([], 20) == 20
    assert Wake.command_id(items) == Wake.command_id(Enum.reverse(items))
    assert Wake.old?(0, 100, 20) and not Wake.old?(0, 99, 20)
  end
end
