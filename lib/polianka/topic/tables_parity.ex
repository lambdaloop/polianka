defmodule Polianka.Topic.TablesParity do
  @moduledoc """
  `report(:tables, topic)`: the topic's read tables (`Polianka.Topic.Tables`, the projection's storage) against a plain
  in-memory fold of every stored event of the topic. A table whose canonical JSON differs is a mismatch, logged to
  `<parity_dir>/tables.jsonl` and counted under `:tables_parity_mismatch`.

  The replay costs a whole topic read, so `sample/1` (the periodic hook in `Polianka.Commands.Parity.tick/1`) runs it
  one tick in 20, in its own supervised task (`Polianka.Tasks`), and only for topics up to 20000 events.
  """
  alias Polianka.{Counters, Projection, Topic}
  alias Polianka.Persist.Raw
  alias Polianka.Topic.Store
  alias Polianka.Topic.Tables

  @every 20
  @max_events 20_000
  @page 250

  @doc "Compare the tables of `topic` with a replay of its stored events. `%{topic, events, diffs: [table], ms}`."
  def report(:tables, topic) do
    t0 = System.monotonic_time(:millisecond)

    with {:ok, proj} <- Topic.projection_state(topic),
         seq when is_integer(seq) <- Tables.seq(topic),
         dump = Projection.dump(proj),
         ^seq <- Tables.seq(topic) do
      events = stored(topic, seq)
      replayed = events |> Enum.reduce(Projection.new(), &Projection.apply(&2, &1)) |> Projection.dump()
      %{topic: topic, events: length(events), seq: seq, diffs: diff(dump, replayed), ms: elapsed(t0)}
    else
      other -> %{topic: topic, events: 0, seq: nil, diffs: [], skipped: inspect(other), ms: elapsed(t0)}
    end
  end

  defp elapsed(t0), do: System.monotonic_time(:millisecond) - t0

  @doc "Tables whose canonical JSON differs between two `Projection.dump/1`s."
  def diff(a, b) do
    ra = Map.new(a, fn {t, rows} -> {to_string(t), canonical(rows)} end)
    rb = Map.new(b, fn {t, rows} -> {to_string(t), canonical(rows)} end)

    for t <- Enum.sort(Enum.uniq(Map.keys(ra) ++ Map.keys(rb))), Map.get(ra, t, []) != Map.get(rb, t, []), do: t
  end

  @doc "One in #{@every} calls: replay `topic` in a separate process and log what differs. Always returns `:ok`."
  def sample(topic, roll \\ fn -> :rand.uniform(@every) end) do
    if roll.() == 1 and small?(topic), do: Task.Supervisor.start_child(Polianka.Tasks, fn -> run(topic) end)
    :ok
  end

  @doc "Run the report now: log and count mismatches. Returns the report."
  def run(topic) do
    r = report(:tables, topic)

    if r.diffs != [] do
      Counters.fallback(:tables_parity_mismatch, {topic, :replay, r.diffs})
      log(r)
    end

    r
  end

  defp small?(topic) do
    case Topic.store().last_seq(Store.name(topic), topic) do
      n when is_integer(n) -> n <= @max_events
      _ -> false
    end
  end

  defp log(r) do
    path = Path.join(Polianka.Config.get(:parity_dir), "tables.jsonl")
    File.mkdir_p!(Path.dirname(path))
    line = JSON.encode!(%{"topic" => r.topic, "seq" => r.seq, "events" => r.events, "tables" => r.diffs}) <> "\n"
    Raw.append!(:log, path, [line])
  end

  defp stored(topic, upto) do
    store = Topic.store()
    name = Store.name(topic)

    Stream.unfold(0, fn after_seq ->
      case store.read(name, topic, after_seq, @page) do
        {:ok, [_ | _] = rows} -> {rows, List.last(rows)["seq"]}
        _ -> nil
      end
    end)
    |> Stream.flat_map(& &1)
    |> Enum.take_while(&(&1["seq"] <= upto))
  end

  # canonical rows: keys sorted, wall-clock `*_at` values and generated ULIDs scrubbed (a random id would otherwise
  # decide the order), rows sorted by their JSON
  @doc false
  def canonical(rows), do: rows |> Enum.map(&canon/1) |> Enum.sort_by(&compact/1)

  @doc "Deterministic, pretty JSON of a `Projection.dump/1` (tables sorted, rows canonical)."
  def canonical_json(dump) do
    dump
    |> Enum.map(fn {table, rows} -> {to_string(table), canonical(rows)} end)
    |> Enum.sort()
    |> then(&{:ordered, &1})
    |> render(0)
    |> IO.iodata_to_binary()
  end

  # `{:ordered, [{key, value}]}` is a JSON object with its keys in the given order. The stdlib `JSON` has no ordered
  # object (Jason is not a runtime dependency), so objects and arrays are written here, in the same layout Jason's
  # `pretty: true` used (two spaces, `"key": value`, `[]` and `{}` for empty ones) so stored digests stay comparable.
  defp compact(term), do: term |> render(nil) |> IO.iodata_to_binary()

  defp render({:ordered, []}, _), do: "{}"
  defp render(l, _) when l == [], do: "[]"

  defp render({:ordered, pairs}, depth) do
    members = Enum.map(pairs, fn {k, v} -> [JSON.encode!(to_string(k)), colon(depth), render(v, bump(depth))] end)
    wrap("{", members, "}", depth)
  end

  defp render(l, depth) when is_list(l), do: wrap("[", Enum.map(l, &render(&1, bump(depth))), "]", depth)
  defp render(other, _), do: JSON.encode!(other)

  defp colon(nil), do: ":"
  defp colon(_), do: ": "
  defp bump(nil), do: nil
  defp bump(d), do: d + 1

  defp wrap(open, members, close, nil), do: [open, Enum.intersperse(members, ","), close]

  defp wrap(open, members, close, depth) do
    pad = String.duplicate("  ", depth + 1)
    [open, "\n", Enum.map_intersperse(members, ",\n", &[pad, &1]), "\n", String.duplicate("  ", depth), close]
  end

  @ulid ~r/^[a-z]+_[0-9A-HJKMNP-TV-Z]{26}$/

  defp canon(%MapSet{} = s), do: s |> MapSet.to_list() |> Enum.map(&canon/1) |> Enum.sort_by(&compact/1)
  defp canon(m) when is_struct(m), do: m |> Map.from_struct() |> canon()

  defp canon(m) when is_map(m) do
    m
    |> Enum.map(fn {k, v} ->
      k = to_string(k)
      {k, if(String.ends_with?(k, "_at"), do: "<ts>", else: canon(v))}
    end)
    |> Enum.sort()
    |> then(&{:ordered, &1})
  end

  defp canon(l) when is_list(l), do: Enum.map(l, &canon/1)
  defp canon(t) when is_tuple(t), do: t |> Tuple.to_list() |> canon()
  defp canon(a) when is_atom(a) and a not in [nil, true, false], do: Atom.to_string(a)
  defp canon(b) when is_binary(b), do: if(Regex.match?(@ulid, b), do: "<ulid>", else: b)
  defp canon(other), do: other
end
