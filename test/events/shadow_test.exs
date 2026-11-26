defmodule Polianka.Events.ShadowTest do
  @moduledoc "Step 21 shadow mode: the rows the direct path would write are compared with core.db (ids, order, payload)."
  use ExUnit.Case, async: false
  @moduletag capture_log: true
  alias Polianka.Events.Shadow
  alias Polianka.EventStore
  alias Polianka.Topic.Writer

  setup_all do
    PoliankaWeb.Fixtures.start_core()
    :ok
  end

  setup do
    n = System.unique_integer([:positive])
    base = Path.join(System.tmp_dir!(), "pe-shadow-#{n}-#{System.os_time(:nanosecond)}")
    File.mkdir_p!(base)
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"shadow_store_#{n}"
    old = Application.get_env(:polianka, Polianka.Topic)
    Application.put_env(:polianka, Polianka.Topic, Keyword.put(old, :store_name, name))
    spec = Elixir.Supervisor.child_spec({EventStore, path: Path.join(base, "core.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off}, id: name)
    {:ok, _} = start_supervised(spec)
    out = Path.join(base, "events.jsonl")
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    shadow = :"shadow_#{n}"
    {:ok, _} = start_supervised({Shadow, name: shadow, out: out, tick: false})

    on_exit(fn ->
      Application.put_env(:polianka, Polianka.Topic, old)
      File.rm_rf(base)
    end)

    {:ok, store: name, out: out, shadow: shadow, topic: "t_sh#{n}"}
  end

  defp lines(out), do: out |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
  defp ev(i, type \\ "tool_done"), do: %{"id" => "e#{i}", "type" => type, "payload" => %{"call_id" => "c#{i}", "ts" => i}}

  test "rows written by the direct path match what shadow mode expects", %{shadow: sh, out: out, topic: topic} do
    evs = for i <- 1..5, do: ev(i)
    for e <- evs, do: Shadow.expect(topic, "s1", "edge1", e, sh)
    for e <- evs, do: assert({:ok, _} = Writer.write(topic, "s1", "edge1", [e], 2_000))
    :ok = Shadow.settle(sh)
    assert [%{"expected" => 5, "found" => 5, "matched" => 5, "mismatches" => 0, "order_ok" => true}] = lines(out)
  end

  test "a missing row, a changed payload and a reordered pair are mismatches", %{shadow: sh, out: out, topic: topic, store: store} do
    for i <- 1..4, do: Shadow.expect(topic, "s1", "edge1", ev(i), sh)
    stamp = fn e -> e |> Shadow.expected("s1", "edge1") end
    # e3 is missing, e2 has another payload, e4 lands before e1
    changed = put_in(ev(2)["payload"]["call_id"], "other")
    {:ok, _} = EventStore.append(store, topic, [stamp.(ev(4)), stamp.(ev(1)), stamp.(changed)], 5_000)
    :ok = Shadow.settle(sh)
    [line] = lines(out)
    assert line["missing"] == ["e3"]
    assert line["payload_diff"] == ["e2"]
    assert line["order_ok"] == false
    assert line["mismatches"] == 3
  end

  test "rows before the first expectation are ignored", %{shadow: sh, out: out, topic: topic, store: store} do
    {:ok, _} = EventStore.append(store, topic, [Shadow.expected(ev(9), "s1", "edge1")], 5_000)
    Shadow.expect(topic, "s1", "edge1", ev(1), sh)
    {:ok, _} = EventStore.append(store, topic, [Shadow.expected(ev(1), "s1", "edge1")], 5_000)
    :ok = Shadow.settle(sh)
    assert [%{"mismatches" => 0, "found" => 1}] = lines(out)
  end
end
