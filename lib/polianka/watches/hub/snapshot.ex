defmodule Polianka.Watches.Hub.Snapshot do
  @moduledoc false
  # What the Hub keeps in its crash-surviving Store (an Agent that outlives the Hub under rest_for_one): one entry
  # per watch (`armed`), per guard group (`guards`) and per owner's wake batch (`wake_buf`). A change is written as the
  # entries that changed, not as the whole map, so a tick that touches one watch does not copy every watch into the
  # Agent. The durable record of a watch is its events in the topic log (restored by `Watches.Restore`); this is only
  # the in-memory copy for a Hub crash.

  @sections [:armed, :guards, :wake_buf]

  @type t :: %{armed: map, guards: map, wake_buf: map}

  @doc "The snapshot of a Hub state: `wake_buf` keeps only the items of each batch."
  @spec of(map) :: t
  def of(st) do
    %{armed: st.armed, guards: st.guards, wake_buf: Map.new(st.wake_buf, fn {o, b} -> {o, b.items} end)}
  end

  @doc "The entries of `new` that differ from `old` and the keys `new` no longer has, per section."
  @spec delta(t | nil, t) :: %{atom => {map, [term]}}
  def delta(old, new) do
    old = old || %{}

    Map.new(@sections, fn s ->
      o = Map.get(old, s, %{})
      n = Map.fetch!(new, s)
      {s, {changed(o, n), for(k <- Map.keys(o), not is_map_key(n, k), do: k)}}
    end)
  end

  @doc "`stored` with a delta applied."
  @spec patch(map, map) :: t
  def patch(stored, delta) do
    Enum.reduce(@sections, stored, fn s, acc ->
      {put, del} = Map.fetch!(delta, s)
      Map.put(acc, s, acc |> Map.get(s, %{}) |> Map.drop(del) |> Map.merge(put))
    end)
  end

  defp changed(o, n), do: for({k, v} <- n, Map.get(o, k, :__none__) != v, into: %{}, do: {k, v})
end
