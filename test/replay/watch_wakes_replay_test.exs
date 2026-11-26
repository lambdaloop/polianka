defmodule Polianka.Replay.WatchWakesReplayTest do
  @moduledoc """
  Step 09c proof on real data (`@tag :replay`, `mix test --only replay test/replay/watch_wakes_replay_test.exs`).

  Opens a BYTE COPY of core.db (`POLIANKA_CORE_DB_COPY`, default /tmp/pe-core-copy/core.db, never the live file), folds
  every `watch.*` event into the projection, and restores each topic's rows into a Hub whose wake callback only counts
  (checks are stubbed, nothing real runs). Every outbox wake row still `queued` or `held` must come out as a command
  through `Commands.Queue`, delivered exactly once per owner batch, and no row stays open afterwards.
  """
  use ExUnit.Case, async: false
  @moduletag :replay
  @moduletag timeout: 300_000
  @moduletag capture_log: true

  alias Polianka.{EventStore, Projection, Watches}
  alias Polianka.EventStore.{Reader, Sql}
  alias Polianka.Projection.Db
  alias Polianka.Watches.WakeRows

  @store :watch_wakes_replay_store

  setup_all do
    path = System.get_env("POLIANKA_CORE_DB_COPY") || "/tmp/pe-core-copy/core.db"
    File.exists?(path) || flunk("copy core.db (never the live file) to #{path} or set POLIANKA_CORE_DB_COPY")
    refute path =~ "var/data", "never the live directory"
    start_supervised!({EventStore, path: path, name: @store, segment_ms: :off, disk_ms: :off, backup_hour: :off})
    :ok
  end

  defp watch_events do
    cols = Enum.join(Sql.event_cols(), ", ")
    {:ok, rows} = Reader.q(@store, "SELECT #{cols} FROM events WHERE type LIKE 'watch.%' ORDER BY rowid", [], 300_000)
    Enum.map(rows, &Reader.decode/1)
  end

  defp drain(topic, acc) do
    receive do
      {:wake, ^topic, o, d} -> drain(topic, [{o, d} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "the open wake rows of the real watch history are redelivered once each through the queue" do
    by_topic = watch_events() |> Enum.group_by(& &1["topic"])
    assert map_size(by_topic) > 0

    totals =
      for {topic, evs} <- by_topic, reduce: %{topics: 0, open: 0, owners: 0, delivered: 0, rows_left: 0} do
        acc ->
          proj = Enum.reduce(evs, Projection.new(), &Projection.apply(&2, &1))
          ws = Db.all(proj, "watches")
          gs = Db.all(proj, "watch_guards")
          wk = proj |> Db.all("watch_wakes") |> Enum.filter(&(&1["state"] in ["queued", "held"]))
          owners = wk |> Enum.map(& &1["owner"]) |> Enum.uniq()
          me = self()
          # credo:disable-for-next-line
          name = Module.concat(__MODULE__, "Hub#{:erlang.phash2(topic)}")

          cfg = %{
            emit: fn _, _, _, _ -> :ok end,
            wake: fn o, _text, d, _m ->
              send(me, {:wake, topic, o, {d["kinds"], d["watches"]}})
              :delivered
            end,
            batch_ms: 20,
            min_every: 1,
            topic: "replay-" <> topic,
            run: fn _, _, _, _ -> %{exit: 0, stdout: "RUNNING", stderr: "", ms: 1, error: false} end
          }

          start_supervised!(Supervisor.child_spec({Watches, name: name, cfg: cfg}, id: name))
          assert {:ok, _} = Watches.restore(name, ws, gs, wk)

          # restore also closes watches that cannot run (a CLOSED wake to their owner): drain everything, once
          Process.sleep(1_500)
          wakes = drain(topic, [])
          left = length(WakeRows.load(cfg))
          assert left == 0, "#{topic}: #{left} wake rows still open"
          assert wakes == Enum.uniq(wakes), "#{topic}: a wake was sent twice"

          assert length(wakes) >= length(owners),
                 "#{topic}: #{length(wakes)} wakes for #{length(owners)} owners with open rows"

          delivered = length(wakes)

          %{
            acc
            | topics: acc.topics + 1,
              open: acc.open + length(wk),
              owners: acc.owners + length(owners),
              delivered: acc.delivered + delivered,
              rows_left: acc.rows_left + left
          }
      end

    IO.puts("watch wakes replay: #{inspect(totals)}")
  end
end
