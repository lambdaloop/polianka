defmodule Polianka.Edge.SessionParity do
  @moduledoc """
  `report(:session_table, inst)`: the rows of the edge's `Polianka.Edge.SessionTable` (ETS, what every reader sees)
  against the rows persisted in runtime.db, after the pending batch is flushed. The table is the single writer, so a
  row that differs, or exists on one side only, means a write bypassed it or a flush lost one: counted under
  `:session_table_parity_mismatch`.

  The spec kept `st.sessions` in the runtime and compared it with the table on every put. The runtime no longer holds
  a copy, so the comparison is table against disk: `report/2` on demand, and `sample/3` after one flush in
  20 (it reads back the rows that flush just wrote).
  """
  require Logger
  alias Polianka.Counters
  alias Polianka.Edge.SessionTable

  @every 20

  @doc "Compare the table of edge `inst` with runtime.db. `%{rows, diffs: [sid], missing: [sid], extra: [sid], ms}`."
  def report(:session_table, inst) when is_atom(inst) do
    tab = SessionTable.table_for(inst)

    with pid when is_pid(pid) <- Process.whereis(tab),
         %{db: db} when db != nil <- Polianka.Edge.Node.Env.get(inst) do
      report(:session_table, pid, tab, db)
    else
      other -> %{rows: 0, diffs: [], missing: [], extra: [], skipped: inspect(other), ms: 0}
    end
  end

  @doc "The same for a table process `pid` owning `tab`, persisting into `db`."
  def report(:session_table, pid, tab, db) do
    t0 = System.monotonic_time(:millisecond)
    :ok = SessionTable.flush(pid)
    {disk, _legacy?} = SessionTable.load(db)
    compare(SessionTable.all(tab), disk, t0)
  end

  @doc """
  Compare two `%{sid => row}` maps: rows that differ, rows only on disk (`missing` from the table), rows only in the
  table. Rows are compared as JSON, the form runtime.db keeps: a row holding an atom or an atom key is the same row
  once it has been through the disk.
  """
  def compare(table, disk, t0 \\ System.monotonic_time(:millisecond)) do
    %{
      rows: map_size(table),
      diffs: for({sid, r} <- table, Map.has_key?(disk, sid), norm(disk[sid]) != norm(r), do: sid) |> Enum.sort(),
      missing: (Map.keys(disk) -- Map.keys(table)) |> Enum.sort(),
      extra: (Map.keys(table) -- Map.keys(disk)) |> Enum.sort(),
      ms: elapsed(t0)
    }
  end

  @doc """
  After a flush of `sids`: one time in 20, snapshot their rows now and read them back from `db` in a background
  task (the table process is mid-flush: it must not wait on the disk twice), counting a mismatch. Always `:ok`.
  `run` (`fn db, snapshot -> ... end`) is the read-back, replaceable in tests.
  """
  def sample(db, tab, sids, roll \\ fn -> :rand.uniform(@every) end, run \\ &check_rows/2) do
    if roll.() == 1 do
      snap = snapshot(tab, sids)
      Polianka.Bg.start(:session_parity, fn -> run.(db, snap) end)
    end

    :ok
  end

  @doc "Read `sids` back from `db` and count every row that differs from the table's. Returns the differing sids."
  def check(db, tab, sids), do: check_rows(db, snapshot(tab, sids))

  @doc """
  Read the rows of `snapshot` (`%{sid => row}`, as the table held them) back from `db`; count and return the sids
  whose row differs. A read that fails is logged and counts nothing: the check never takes its caller down.
  """
  def check_rows(db, snapshot) do
    bad =
      for {sid, row} <- snapshot, norm(row) != norm(Polianka.EdgeStore.kv_get(db, "s:" <> sid)), do: sid

    if bad != [], do: Counters.fallback(:session_table_parity_mismatch, bad)
    bad
  rescue
    e ->
      Logger.warning("session parity: read-back failed: #{Exception.message(e)}")
      []
  catch
    k, e ->
      Logger.warning("session parity: read-back failed: #{k} #{inspect(e, limit: 5)}")
      []
  end

  defp snapshot(tab, sids), do: Map.new(sids, &{&1, SessionTable.get(tab, &1)})

  # the form the disk keeps; a term JSON cannot hold stays as it is (and so differs from what comes back)
  defp norm(term) do
    term |> JSON.encode!() |> JSON.decode!()
  rescue
    e ->
      Logger.debug("session parity: row not JSON-encodable, compared as is: #{Exception.message(e)}")
      term
  end

  defp elapsed(t0), do: System.monotonic_time(:millisecond) - t0
end
