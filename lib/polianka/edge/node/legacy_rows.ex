defmodule Polianka.Edge.Node.LegacyRows do
  @moduledoc """
  One-shot upgrade shim for session rows written before step 06: they still carry the text lists
  `pending_extra`, `after_restart` and `held`. At boot `migrate/1` queues each text in the session's command queue
  (`Parked.park/3`, old order) and drops the keys from the row, so a second boot finds nothing. The shim is the only
  place that names the old keys; it can be deleted once every deployed node has booted this build once.
  """
  alias Polianka.Edge.Runtime.Parked
  alias Polianka.Edge.SessionTable

  @keys ["pending_extra", "after_restart", "held"]

  @doc "Park the legacy texts of every row of `st.stab` and drop the old keys; returns `:ok`."
  @spec migrate(map) :: :ok
  def migrate(st) do
    for {sid, r} <- SessionTable.all(st.stab), lists = texts(r), lists != [] do
      Enum.each(lists, &Parked.park(st, sid, &1))
      SessionTable.update(st.stab_pid, st.stab, sid, &Map.drop(&1, @keys))
    end

    :ok
  end

  @doc "The queued texts of one legacy row, in the old order (`pending_extra`, `after_restart`, `held`)."
  @spec texts(map) :: [String.t()]
  def texts(r) do
    for(k <- @keys, h <- r[k] || [], do: if(is_map(h), do: h["text"], else: h))
  end
end
