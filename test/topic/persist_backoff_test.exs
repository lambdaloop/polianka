defmodule Polianka.PersistBackoffTest do
  @moduledoc """
  A write that keeps failing is retried with a growing delay and logged once per step, not every 200 ms or every
  second forever: the schedule itself (`Polianka.Backoff`), the command result retry of a topic
  (`CommandLog.finish_persist/3`) and the `edge_state.db` flush (`Persist.Db`).
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Polianka.{Backoff, EventStore, Topic}
  alias Polianka.Persist.Db
  alias Polianka.Topic.CommandLog

  @moduletag :tmp_dir

  describe "schedule" do
    test "delay doubles from the base and stops at the cap" do
      assert Enum.map(1..8, &Backoff.delay(&1, 200, 5_000)) == [200, 400, 800, 1_600, 3_200, 5_000, 5_000, 5_000]
      assert Enum.map(1..7, &Backoff.delay(&1, 1_000, 30_000)) == [1_000, 2_000, 4_000, 8_000, 16_000, 30_000, 30_000]
    end

    test "a very long outage keeps the cap and builds no huge power" do
      assert Backoff.delay(1_000_000, 200, 10_000) == 10_000
    end

    test "escalated is true for the first failure and each growth, not once the delay sits at the cap" do
      assert Enum.map(1..8, &elem(Backoff.step(&1, 1_000, 30_000), 1)) ==
               [true, true, true, true, true, true, false, false]
    end

    test "a base equal to the cap never grows and logs once" do
      assert Enum.map(1..3, &Backoff.step(&1, 500, 500)) == [{500, true}, {500, false}, {500, false}]
    end
  end

  describe "command result persistence" do
    setup %{tmp_dir: dir} do
      unless Process.whereis(Polianka.Topics),
        do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

      unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})

      store = :"persist_backoff_store_#{System.unique_integer([:positive])}"

      start_supervised!(
        {EventStore, path: Path.join(dir, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off}
      )

      prev = Application.get_env(:polianka, Polianka.Topic)

      Application.put_env(:polianka, Polianka.Topic,
        store: EventStore,
        store_name: store,
        projection: Polianka.Projection,
        blobs: Polianka.Blobs
      )

      on_exit(fn ->
        Application.delete_env(:polianka, :test_disk_writer)

        if prev,
          do: Application.put_env(:polianka, Polianka.Topic, prev),
          else: Application.delete_env(:polianka, Polianka.Topic)
      end)

      topic = "t_backoff_#{System.unique_integer([:positive])}"
      {:ok, _} = Topic.ensure_started(topic)
      st = :sys.get_state(Topic.whereis(topic))
      done = %{"id" => "c_backoff", "node" => "n1", "status" => "ok", "op" => "x", "args" => %{}}
      Application.put_env(:polianka, :test_disk_writer, fn -> {:error, :injected_disk_failure} end)
      {:ok, st: st, done: done}
    end

    test "the first retry comes after the base delay and carries the attempt", %{st: st, done: done} do
      capture_log(fn -> CommandLog.finish_persist(st, done) end)
      assert_receive {:persist_finished, ^done, 2}, 2_500
    end

    test "a later attempt waits longer than the first one did", %{st: st, done: done} do
      capture_log(fn -> CommandLog.finish_persist(st, done, 4) end)
      # attempt 4 waits 8 s: nothing arrives within the 1 s the fixed delay used
      refute_receive {:persist_finished, _, _}, 1_500
      refute_receive {:persist_finished, _}, 0
    end

    test "one error line per step, none once the delay sits at the cap", %{st: st, done: done} do
      step = capture_log(fn -> CommandLog.finish_persist(st, done, 2) end)
      assert step =~ "attempt 2"
      assert step =~ "retry in 2000 ms"

      at_cap = capture_log(fn -> CommandLog.finish_persist(st, done, 8) end)
      refute at_cap =~ "persistence failed"
    end

    test "the old {:persist_finished, done} message is still answered (rolling upgrade)", %{st: st, done: done} do
      Application.delete_env(:polianka, :test_disk_writer)
      assert {:noreply, _} = Topic.Server.handle_info({:persist_finished, done}, st)
    end
  end

  describe "edge_state.db flush" do
    test "a flush that keeps failing waits longer each time and resets once it works", %{tmp_dir: dir} do
      path = Path.join(dir, "backoff.db")
      {:ok, _} = Db.start_link(path: path, name: :backoff_db)
      :ok = Db.put(:project_roots, "warm", 1, "w", :backoff_db)
      :ok = Exqlite.Sqlite3.close(:sys.get_state(:backoff_db).db)

      log =
        capture_log(fn ->
          Db.put_async(:project_roots, "k", 1, "queued", :backoff_db)
          # failures 1 and 2 come after 200 ms and 200 + 200 ms, the third is scheduled 800 ms out
          assert eventually(fn -> failures(:backoff_db) >= 3 end)
          st = :sys.get_state(:backoff_db)
          assert is_reference(st.timer)
          assert Process.read_timer(st.timer) > 400
        end)

      # one line for each step (200, 400, 800 ms ...), not a line per retry at a fixed rate
      assert length(Regex.scan(~r/persist db flush failed/, log)) >= 3
      assert log =~ "retry in 800 ms"

      {:ok, db} = Exqlite.Sqlite3.open(path)
      :sys.replace_state(:backoff_db, &%{&1 | db: db})
      assert :ok = Db.flush(:backoff_db)
      assert failures(:backoff_db) == 0
    end
  end

  defp failures(name) do
    {:dictionary, d} = Process.info(Process.whereis(name), :dictionary)
    Keyword.get(d, :flush_failures, 0)
  end

  defp eventually(f, n \\ 100) do
    cond do
      f.() -> true
      n == 0 -> false
      true -> Process.sleep(50) && eventually(f, n - 1)
    end
  end
end
