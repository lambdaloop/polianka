defmodule PoliankaWeb.MachineHasSessionTest do
  @moduledoc """
  `{:has_session, nid}` answers whether a session belongs to a homed topic. A session that only has a stray event
  in the topic (a commit or a watch event written there from another topic) does not belong to it: the machine
  asks each topic in turn and the first yes wins, so a false yes sends the session page to the wrong topic.
  """
  use ExUnit.Case, async: false

  alias Polianka.EventStore.Sql
  alias Polianka.Machine.Pages
  alias Polianka.Machine.Pages.{Node, Readers}
  alias Polianka.MachineNodeFx, as: Fx

  @tid "t_has"

  defp event(db, seq, nid, type) do
    q = """
    INSERT INTO events (id, topic, seq, node, ts, received_at, type, class, origin, v, payload)
    VALUES (?1, ?2, ?3, ?4, '2026-12-10T04:07:08Z', '2026-12-10T04:07:08Z', ?5, 'infra', 'test', 1, '{}')
    """

    {:ok, _} = Sql.all(db, q, ["ev_#{seq}", @tid, seq, nid, type])
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "mhs_#{System.unique_integer([:positive])}")

    seed = fn db ->
      event(db, 1, "n_spawned", "session.spawned")
      event(db, 2, "n_manager", "topic.hello")
      event(db, 3, "n_stray", "dev.committed")
      event(db, 4, "n_stray", "watch.event")
      Fx.seed_entry(db, "n_entry", "e1", 1, "hello")
    end

    node = Fx.start(dir, @tid, seed)
    on_exit(fn -> File.rm_rf(dir) end)
    %{st: node.store, dir: dir}
  end

  test "a session spawned in the topic, a manager that said hello and one with transcript rows belong to it", %{st: st} do
    for nid <- ["n_spawned", "n_manager", "n_entry"], do: assert(Node.run({:has_session, nid}, @tid, st), nid)
  end

  test "a session that only has stray events in the topic does not belong to it", %{st: st} do
    refute Node.run({:has_session, "n_stray"}, @tid, st)
    refute Node.run({:has_session, "n_unknown"}, @tid, st)
  end

  test "a topic found for a session long ago is asked again, so a wrong answer heals", %{dir: dir} do
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    start_supervised!({Pages, topics_dir: dir, host: "m1", server: false, port: 4997})

    old = System.monotonic_time(:millisecond) - 120_000
    :ets.insert(Readers.table(), {{:nid, "n_spawned"}, "t_wrong", old})
    assert {:ok, @tid} = Pages.lookup("n_spawned")
    assert {:ok, @tid} = Pages.lookup("n_spawned")
    assert :none = Pages.lookup("n_stray")
  end
end
