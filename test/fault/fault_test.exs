defmodule Polianka.FaultTest do
  @moduledoc """
  Fault injection (safety item 13): each test breaks one thing a running hub depends on and checks the
  outcome the callers see. (a) a killed topic server comes back with its state, (b) a call that outlives
  its timeout is an error value, not a crash, (c) a failing disk write is returned and counted.
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Polianka.{Counters, EventStore, Topic}

  @store :fault_test_store

  setup_all do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})

    dir = Path.join(System.tmp_dir!(), "pe_fault_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    start_supervised!(
      {EventStore, path: Path.join(dir, "core.db"), name: @store, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    prev = Application.get_env(:polianka, Polianka.Topic)

    Application.put_env(:polianka, Polianka.Topic,
      store: EventStore,
      store_name: @store,
      projection: Polianka.Projection,
      blobs: Polianka.Blobs
    )

    on_exit(fn ->
      if prev,
        do: Application.put_env(:polianka, Polianka.Topic, prev),
        else: Application.delete_env(:polianka, Polianka.Topic)
    end)

    :ok
  end

  setup ctx do
    Counters.reset()
    on_exit(fn -> Application.delete_env(:polianka, :test_disk_writer) end)

    {:ok,
     topic: "t_fault_#{ctx.test |> to_string() |> :erlang.md5() |> Base.encode16(case: :lower) |> binary_part(0, 10)}"}
  end

  defp eventually(f, n \\ 100) do
    cond do
      f.() -> true
      n == 0 -> flunk("condition not met")
      true -> Process.sleep(20) && eventually(f, n - 1)
    end
  end

  defp event(n), do: %{"type" => "report.updated", "payload" => %{"n" => n}}

  test "(a) a killed topic server is restarted by its supervisor and reloads its state", %{topic: t} do
    {:ok, _} = Topic.ensure_started(t)
    {:ok, [_, s2]} = Topic.append(t, [event(1), event(2)])

    old = Topic.whereis(t)
    ref = Process.monitor(old)
    Process.exit(old, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}, 2_000
    eventually(fn -> Topic.whereis(t) not in [nil, old] end)

    assert {:ok, %{seq: ^s2}} = Topic.info(t)
    assert {:ok, [s3]} = Topic.append(t, [event(3)])
    assert s3 == s2 + 1
    assert {:ok, evs} = EventStore.read(@store, t, 0, 100)
    assert Enum.map(evs, & &1["payload"]["n"]) == [1, 2, 3]
  end

  test "(b) a call that outlives its timeout returns {:error, :timeout} and the topic recovers", %{topic: t} do
    {:ok, _} = Topic.ensure_started(t)
    pid = Topic.whereis(t)
    :ok = :sys.suspend(pid)

    log = capture_log(fn -> assert {:error, :timeout} = Topic.append(t, [event(1)], 50) end)
    assert log =~ "timed out after 50 ms"
    assert Counters.count(:topic_call_timeout) == 1

    :ok = :sys.resume(pid)
    assert Process.alive?(pid)
    assert {:ok, _} = Topic.info(t)
  end

  test "(c) a failing disk write is returned to the caller, logged and counted, and writes resume after", %{topic: t} do
    {:ok, _} = Topic.ensure_started(t)
    Application.put_env(:polianka, :test_disk_writer, fn -> {:error, :injected_disk_failure} end)

    log = capture_log(fn -> assert {:error, _} = Topic.append(t, [event(1)]) end)
    assert log =~ "commit failed"
    assert Counters.count(:store_commit_failed) >= 1

    Application.delete_env(:polianka, :test_disk_writer)
    assert {:ok, [_]} = Topic.append(t, [event(2)])
    assert {:ok, evs} = EventStore.read(@store, t, 0, 100)
    assert Enum.map(evs, & &1["payload"]["n"]) == [2]
  end
end
