defmodule Polianka.Topic.CellTest do
  use ExUnit.Case, async: false
  alias Polianka.{EventStore, Topic}

  @store :cell_test_store

  setup_all do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    dir = Path.join(System.tmp_dir!(), "pe_cell_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    opts = [path: Path.join(dir, "core.db"), name: @store, segment_ms: :off, disk_ms: :off, backup_hour: :off]
    start_supervised!({EventStore, opts})
    prev = Application.get_env(:polianka, Polianka.Topic)
    cfg = [store: EventStore, store_name: @store, projection: Polianka.Projection, blobs: Polianka.Blobs]
    Application.put_env(:polianka, Polianka.Topic, cfg)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:polianka, Polianka.Topic, prev),
        else: Application.delete_env(:polianka, Polianka.Topic)
    end)

    :ok
  end

  defp cell_of(server) do
    Enum.find_value(DynamicSupervisor.which_children(Polianka.Topics), fn {_, sup, _, _} ->
      if is_pid(sup) and Enum.any?(Supervisor.which_children(sup), fn {_, p, _, _} -> p == server end), do: sup
    end)
  end

  defp eventually(f, n \\ 100) do
    cond do
      f.() -> true
      n == 0 -> flunk("condition not met")
      true -> Process.sleep(10) && eventually(f, n - 1)
    end
  end

  test "killing one cell's Topic.Server leaves other cells alone and serves again within 1 s" do
    n = System.unique_integer([:positive])
    {a, b} = {"cell_a#{n}", "cell_b#{n}"}
    for t <- [a, b], do: ({:ok, _} = Topic.ensure_started(t); {:ok, _} = Topic.append(t, [%{"type" => "report.updated", "payload" => %{"n" => 1}}]))
    {sa, sb} = {Topic.whereis(a), Topic.whereis(b)}
    {ca, cb} = {cell_of(sa), cell_of(sb)}
    assert is_pid(ca) and is_pid(cb) and ca != cb

    t0 = System.monotonic_time(:millisecond)
    Process.exit(sa, :kill)
    eventually(fn -> Topic.whereis(a) not in [nil, sa] end)
    assert {:ok, %{seq: 1}} = Topic.info(a)
    assert System.monotonic_time(:millisecond) - t0 < 1_000
    assert Topic.whereis(b) == sb and cell_of(sb) == cb and cell_of(Topic.whereis(a)) == ca
  end
end
