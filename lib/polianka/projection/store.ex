defmodule Polianka.Projection.Store do
  @moduledoc """
  The table store of a per-topic projection: a handle on the topic's read tables (`Polianka.Topic.Tables`, one public
  ETS `:ordered_set`, rows keyed `{table, key}`) plus a functional overlay of the writes of the event being folded.

  `Polianka.Projection.Db` dispatches on it, so the reducers stay pure functions over a state value: they read the
  committed rows from ETS merged with the overlay and write into the overlay only (`%{table => %{key => row | :del}}`).
  A reducer that raises leaves the state it was given untouched (the overlay of that state is still empty), and
  `Polianka.Topic.TableSync` commits the overlay of a folded event to ETS in one write, then clears it. The handle can
  be read from any process (it is a plain value around a public table).

  Rows in ETS never carry `_rowid` (the key of `ledger_status_log`, the one table without a primary key).
  """

  defstruct [:tid, ov: %{}]

  @type t :: %__MODULE__{tid: :ets.tid() | atom, ov: map}

  def new(tid), do: %__MODULE__{tid: tid}

  @doc "The committed row (overlay first), or nil."
  def get(%__MODULE__{tid: tid, ov: ov}, t, k) do
    case ov do
      %{^t => %{^k => :del}} -> nil
      %{^t => %{^k => row}} -> row
      _ -> lookup(tid, t, k)
    end
  end

  defp lookup(tid, t, k) do
    case :ets.lookup(tid, {t, k}) do
      [{_, row}] -> row
      [] -> nil
    end
  end

  @doc "`[{key, row}]` of one table in key order (committed rows merged with the overlay)."
  def entries(%__MODULE__{tid: tid, ov: ov}, t) do
    tid |> :ets.select([{{{t, :"$1"}, :"$2"}, [], [{{:"$1", :"$2"}}]}]) |> merge(Map.get(ov, t), %{})
  end

  @doc """
  Like `entries/2` for rows whose columns equal `eq` (`%{column => value}`): the committed side is a match-spec map
  pattern, so only matching rows are copied out of ETS. Values that cannot be a match pattern fall back to a filter.
  """
  def entries_eq(%__MODULE__{tid: tid, ov: ov}, t, eq) do
    {push, rest} = Enum.split_with(eq, fn {_, v} -> pushable?(v) end)
    pat = Map.new(push)

    base =
      if map_size(pat) == 0 do
        :ets.select(tid, [{{{t, :"$1"}, :"$2"}, [], [{{:"$1", :"$2"}}]}])
      else
        tid |> :ets.select([{{{t, :"$1"}, pat}, [], [:"$_"]}]) |> Enum.map(fn {{_, k}, r} -> {k, r} end)
      end

    base
    |> Enum.filter(fn {_, r} -> Enum.all?(rest, fn {c, v} -> r[c] == v end) end)
    |> merge(Map.get(ov, t), Map.new(eq))
  end

  @doc """
  `entries_eq/3` returning only the columns `cols` of each row (`[{key, %{col => value}}]`), so wide rows are not
  copied out of ETS whole. Every row is expected to carry every column (rows are built by `Schema.new_row/2`): if a
  committed row lacks one, the projection would miss it, so that case falls back to `entries_eq/3`.
  """
  # match-spec variables for the projected columns (`:"$1"` is the key)
  @vars [
    :"$2",
    :"$3",
    :"$4",
    :"$5",
    :"$6",
    :"$7",
    :"$8",
    :"$9",
    :"$10",
    :"$11",
    :"$12",
    :"$13",
    :"$14",
    :"$15",
    :"$16",
    :"$17",
    :"$18",
    :"$19",
    :"$20",
    :"$21",
    :"$22",
    :"$23",
    :"$24",
    :"$25"
  ]

  def entries_eq_cols(%__MODULE__{tid: tid} = s, t, eq, cols) when length(cols) < length(@vars) do
    {push, rest} = Enum.split_with(eq, fn {_, v} -> pushable?(v) end)
    want = Enum.uniq(cols ++ Enum.map(rest, &elem(&1, 0)))
    vars = want |> Enum.zip(@vars) |> Map.new()
    pushed = Map.new(push)
    base = :ets.select(tid, [{{{t, :"$1"}, Map.merge(vars, pushed)}, [], [{{:"$1", vars}}]}])

    if length(base) == :ets.select_count(tid, [{{{t, :_}, pushed}, [], [true]}]),
      do: projected(s, t, eq, base, {rest, want, cols}),
      else: s |> entries_eq(t, eq) |> take_cols(cols)
  end

  defp projected(%__MODULE__{ov: ov}, t, eq, base, {rest, want, cols}) do
    ovt = project_overlay(Map.get(ov, t, %{}), want ++ Map.keys(eq))

    base
    |> Enum.filter(fn {_, r} -> Enum.all?(rest, fn {c, v} -> r[c] == v end) end)
    |> merge(ovt, Map.new(eq))
    |> take_cols(if map_size(ovt) == 0 and want == cols, do: nil, else: cols)
  end

  defp project_overlay(ovt, keep), do: Map.new(ovt, fn {k, r} -> {k, if(r == :del, do: r, else: Map.take(r, keep))} end)

  defp take_cols(rows, nil), do: rows
  defp take_cols(rows, cols), do: Enum.map(rows, fn {k, r} -> {k, Map.take(r, cols)} end)

  defp pushable?(v), do: is_binary(v) or is_integer(v) or is_boolean(v)

  defp merge(base, nil, _eq), do: base
  defp merge(base, ovt, _eq) when map_size(ovt) == 0, do: base

  defp merge(base, ovt, eq) do
    kept = Enum.reject(base, fn {k, _} -> is_map_key(ovt, k) end)
    added = for {k, r} <- ovt, r != :del, Enum.all?(eq, fn {c, v} -> r[c] == v end), do: {k, r}
    Enum.sort_by(kept ++ added, &elem(&1, 0))
  end

  @doc "Write `row` under `k` into the overlay."
  def put(%__MODULE__{ov: ov} = s, t, k, row), do: %{s | ov: Map.update(ov, t, %{k => row}, &Map.put(&1, k, row))}

  @doc "Delete `k` in the overlay."
  def del(%__MODULE__{ov: ov} = s, t, k), do: %{s | ov: Map.update(ov, t, %{k => :del}, &Map.put(&1, k, :del))}

  @doc "Was anything written since the last commit?"
  def dirty?(%__MODULE__{ov: ov}), do: map_size(ov) > 0

  @doc "Drop the overlay (after its rows were committed to ETS)."
  def clear(%__MODULE__{} = s), do: %{s | ov: %{}}

  @doc "Every committed row of every table (slim copies excluded) as `[{table, key, row}]`: the checkpoint body."
  def dump(%__MODULE__{tid: tid}) do
    :ets.select(tid, [{{{:"$1", :"$2"}, :"$3"}, [{:is_binary, :"$1"}], [{{:"$1", :"$2", :"$3"}}]}])
  end
end
