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

  @doc "Compare two `%{sid => row}` maps: rows that differ, rows only on disk (`missing` from the table), rows only in the table."
  def compare(table, disk, t0 \\ System.monotonic_time(:millisecond)) do
    %{
      rows: map_size(table),
      diffs: for({sid, r} <- table, Map.has_key?(disk, sid), disk[sid] != r, do: sid) |> Enum.sort(),
      missing: (Map.keys(disk) -- Map.keys(table)) |> Enum.sort(),
      extra: (Map.keys(table) -- Map.keys(disk)) |> Enum.sort(),
      ms: elapsed(t0)
    }
  end

  @doc "After a flush of `sids`: one time in 20, read them back from `db` and count a mismatch. Always `:ok`."
  def sample(db, tab, sids, roll \\ fn -> :rand.uniform(@every) end) do
    if roll.() == 1, do: check(db, tab, sids)
    :ok
  end

  @doc "Read `sids` back from `db` and count every row that differs from the table's. Returns the differing sids."
  def check(db, tab, sids) do
    bad =
      for sid <- sids, SessionTable.get(tab, sid) != Polianka.EdgeStore.kv_get(db, "s:" <> sid), do: sid

    if bad != [], do: Counters.fallback(:session_table_parity_mismatch, bad)
    bad
  end

  defp elapsed(t0), do: System.monotonic_time(:millisecond) - t0
end
