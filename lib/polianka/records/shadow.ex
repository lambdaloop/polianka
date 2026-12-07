defmodule Polianka.Records.Shadow do
  @moduledoc """
  Shadow compare (spec c13): while a kind runs in `"shadow"` mode for a topic, the old path still does the work
  and decides the result; the records path computes the same answer next to it and this module compares the two.

      result = Shadow.run("watch", topic, old_result, fn -> records_result() end)

  `run/5` always returns the old result. The records side may raise or throw: that counts as a diff (`:crashed`)
  and never reaches the caller. Each comparison is counted per `{kind, topic}`; diffs are logged and the last
  10 are kept for `report/2`. A topic may flip to `"new"` only once `clean_for?/3` says it has had no
  unexplained diff for the whole window (the spec asks for a day of real traffic).

  Both sides are normalized before comparing: structs become maps, atom keys and atom values become strings
  (except `true`/`false`/`nil`), tuples become lists, and keys listed in `ignore:` are dropped at any depth.
  Pass `normalize:` to add a lane-specific step (applied after the built-in one, to both sides), and
  `explain:` (a fn of the diff list returning a reason string or nil) for diffs that are known and accepted:
  those count as `explained` and do not block the flip.

  Counters live in a public ETS table owned by a small long-lived process started on first use.
  """

  require Logger

  @table :polianka_records_shadow
  @keep 10

  @type report :: %{
          same: non_neg_integer(),
          differ: non_neg_integer(),
          explained: non_neg_integer(),
          first_ms: integer() | nil,
          last_diff_ms: integer() | nil,
          last_diffs: [map()]
        }

  @doc """
  Compare `old` with the result of `new_fun` (run now, guarded) for one operation of `kind` on `topic`, record
  the outcome, and return `old`.
  """
  def run(kind, topic, old, new_fun, opts \\ []) when is_function(new_fun, 0) do
    new =
      try do
        {:ok, new_fun.()}
      catch
        kind_, reason -> {:crashed, Exception.format(kind_, reason, __STACKTRACE__)}
      end

    case new do
      {:ok, value} -> compare(kind, topic, old, value, opts)
      {:crashed, text} -> record(kind, topic, {:differ, [%{path: [], old: :ok, new: :crashed, error: text}]}, opts)
    end

    old
  end

  @doc """
  Compare two results and record the outcome. Returns `:same`, `{:explained, reason, diffs}` or
  `{:differ, diffs}` where each diff is `%{path: [key], old: v, new: v}`.
  """
  def compare(kind, topic, old, new, opts \\ []) do
    outcome =
      try do
        case diff(normalize(old, opts), normalize(new, opts)) do
          [] -> :same
          diffs -> classify(diffs, opts)
        end
      rescue
        e -> {:differ, [%{path: [], old: :compare, new: :crashed, error: Exception.message(e)}]}
      end

    record(kind, topic, outcome, opts)
    outcome
  end

  @doc "Normalize a result for comparison (see the moduledoc)."
  def normalize(term, opts \\ []) do
    ignore = opts |> Keyword.get(:ignore, []) |> Enum.map(&key/1) |> MapSet.new()
    norm = do_normalize(term, ignore)

    case Keyword.get(opts, :normalize) do
      nil -> norm
      fun -> fun.(norm)
    end
  end

  defp do_normalize(%DateTime{} = t, _), do: DateTime.to_iso8601(t)
  defp do_normalize(%MapSet{} = s, ign), do: s |> Enum.map(&do_normalize(&1, ign)) |> Enum.sort()
  defp do_normalize(%_{} = s, ign), do: s |> Map.from_struct() |> do_normalize(ign)

  defp do_normalize(m, ign) when is_map(m) do
    for {k, v} <- m, k = key(k), not MapSet.member?(ign, k), into: %{}, do: {k, do_normalize(v, ign)}
  end

  defp do_normalize(l, ign) when is_list(l), do: Enum.map(l, &do_normalize(&1, ign))
  defp do_normalize(t, ign) when is_tuple(t), do: t |> Tuple.to_list() |> do_normalize(ign)
  defp do_normalize(b, _) when is_boolean(b) or is_nil(b), do: b
  defp do_normalize(a, _) when is_atom(a), do: Atom.to_string(a)
  defp do_normalize(x, _), do: x

  defp key(k) when is_atom(k), do: Atom.to_string(k)
  defp key(k), do: k

  @doc "Structural diff of two normalized terms: a list of `%{path, old, new}` (empty when equal)."
  def diff(same, same), do: []

  def diff(a, b) when is_map(a) and is_map(b) do
    (Map.keys(a) ++ Map.keys(b))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn k ->
      diff(Map.get(a, k, :missing), Map.get(b, k, :missing)) |> Enum.map(&%{&1 | path: [k | &1.path]})
    end)
  end

  def diff(a, b) when is_list(a) and is_list(b) and length(a) == length(b) do
    a
    |> Enum.zip(b)
    |> Enum.with_index()
    |> Enum.flat_map(fn {{x, y}, i} -> diff(x, y) |> Enum.map(&%{&1 | path: [i | &1.path]}) end)
  end

  def diff(a, b), do: [%{path: [], old: a, new: b}]

  defp classify(diffs, opts) do
    case Keyword.get(opts, :explain) do
      nil -> {:differ, diffs}
      fun -> if reason = fun.(diffs), do: {:explained, reason, diffs}, else: {:differ, diffs}
    end
  end

  defp record(kind, topic, outcome, opts) do
    t = table()
    k = {kind, topic}
    now = Keyword.get_lazy(opts, :now_ms, fn -> System.system_time(:millisecond) end)
    :ets.insert_new(t, {k, 0, 0, 0, now, nil})

    case outcome do
      :same ->
        :ets.update_counter(t, k, {2, 1})

      {:explained, reason, diffs} ->
        :ets.update_counter(t, k, {4, 1})
        keep(t, k, %{at_ms: now, explained: reason, diffs: Enum.take(diffs, @keep)})

      {:differ, diffs} ->
        :ets.update_counter(t, k, {3, 1})
        :ets.update_element(t, k, {6, now})
        keep(t, k, %{at_ms: now, diffs: Enum.take(diffs, @keep)})

        Logger.warning("records shadow diff #{kind} #{topic}: #{inspect(Enum.take(diffs, 3), limit: 20)}",
          records_kind: kind,
          topic: topic
        )
    end

    :ok
  end

  defp keep(t, k, entry) do
    dk = {:diffs, k}

    old =
      case :ets.lookup(t, dk) do
        [{_, l}] -> l
        [] -> []
      end

    :ets.insert(t, {dk, Enum.take([entry | old], @keep)})
  end

  @doc "Counts for `{kind, topic}`: same, differ (unexplained), explained, first/last-diff times, last diffs (newest first)."
  @spec report(String.t(), String.t()) :: report()
  def report(kind, topic) do
    t = table()

    {same, differ, explained, first, last} =
      case :ets.lookup(t, {kind, topic}) do
        [{_, s, d, e, f, l}] -> {s, d, e, f, l}
        [] -> {0, 0, 0, nil, nil}
      end

    diffs =
      case :ets.lookup(t, {:diffs, {kind, topic}}) do
        [{_, l}] -> l
        [] -> []
      end

    %{same: same, differ: differ, explained: explained, first_ms: first, last_diff_ms: last, last_diffs: diffs}
  end

  @doc """
  True when `kind` on `topic` has been compared at least once and had no unexplained diff for `window_ms`
  (counted from the last diff, or from the first comparison when there was none).
  """
  def clean_for?(kind, topic, window_ms, now_ms \\ System.system_time(:millisecond)) do
    case report(kind, topic) do
      %{same: 0, explained: 0} -> false
      %{first_ms: first, last_diff_ms: last} -> now_ms - (last || first) >= window_ms
    end
  end

  @doc "Forget the counters of `{kind, topic}` (e.g. after a rollback or a fix on the records side)."
  def reset(kind, topic) do
    t = table()
    :ets.delete(t, {kind, topic})
    :ets.delete(t, {:diffs, {kind, topic}})
    :ok
  end

  defp table do
    case :ets.whereis(@table) do
      :undefined -> start_table()
      _ -> @table
    end
  end

  # The table must outlive the caller, so a bare process owns it; a race between two first callers is fine
  # because only one `:ets.new` can win the name.
  defp start_table do
    parent = self()

    pid =
      spawn(fn ->
        won =
          try do
            :ets.new(@table, [:named_table, :public, :set, write_concurrency: true, read_concurrency: true])
          rescue
            ArgumentError -> false
          end

        send(parent, {:shadow_table, self()})
        if won, do: Process.sleep(:infinity)
      end)

    receive do
      {:shadow_table, ^pid} -> @table
    end
  end
end
