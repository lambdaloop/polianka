defmodule Polianka.ReadTimingTest do
  use ExUnit.Case, async: true
  alias Polianka.ReadTiming

  test "percentiles use nearest rank" do
    assert ReadTiming.percentiles([]) == nil
    p = ReadTiming.percentiles(Enum.to_list(1..100))
    assert %{count: 100, p50: 50, p99: 99, max: 100} = p
  end

  @tag :tmp_dir
  test "a window is written as one line per key and reset", %{tmp_dir: dir} do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"rt_#{System.unique_integer([:positive])}"
    {:ok, pid} = ReadTiming.start_link(dir: dir, name: name, flush_ms: 600_000)
    :telemetry.execute([:polianka, :topic, :rows], %{us: 2_000}, %{table: "sessions"})

    ReadTiming.handle_event(
      [:polianka, :page_read, :stop],
      %{duration: System.convert_time_unit(30, :millisecond, :native)},
      %{via: :pages, read: &String.trim/1},
      name
    )

    :ok = ReadTiming.flush(name)

    lines =
      dir
      |> Path.join("parity/read_timing.jsonl")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)

    assert Enum.any?(lines, &(&1["kind"] == "rows" and &1["p50_ms"] == 2.0))
    assert Enum.any?(lines, &(&1["kind"] == "page" and &1["p50_ms"] == 30.0))
    :ok = ReadTiming.flush(name)

    assert length(File.read!(Path.join(dir, "parity/read_timing.jsonl")) |> String.split("\n", trim: true)) ==
             length(lines)

    GenServer.stop(pid)
  end
end
