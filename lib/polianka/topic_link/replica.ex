defmodule Polianka.TopicLink.Replica do
  @moduledoc """
  The hub's copy of a node-owned topic: applies `events` frames of a topic node to the hub store, keeping the
  node's own `seq` (`EventStore.append_raw/5`, which never renumbers).

  The position of a topic's replica is its last seq in the hub store: the hub appends nothing of its own to a
  topic whose owner is the topic node, and `append_raw` refuses a seq that is not above the last one, so the log
  is its own position and cannot drift from a counter. A migrated topic already holds its events with the same
  seq (B2 export keeps seq), so its replica starts where the hub's history ends.

  Rules, as in `Polianka.EdgeLink.Core`: events at or below the position are duplicates and are re-acked, a frame
  that starts above `position + 1` is a gap (nothing is applied, the reply is the position so the node resends from
  there). Stored events are announced on `EventStore.events_channel/0` like any append, so the topic's Topic.Server,
  pages and search follow the node live, and their session transcript
  entities are made on the hub too (`Polianka.TopicLink.Transcribe`), since the node keeps its own in its `topic.db`.

  A duplicate is a duplicate only when it is the same event: an event at or below the position whose id differs
  from the hub's row at that seq means the two logs diverged (something other than the node numbered an event of
  the topic). `apply/3` answers `{:error, {:diverged, seq}}` before it applies anything above it, and a seq
  conflict while writing is turned into the same answer when the frame shows a difference. `heal/3` repairs the
  copy: the hub's events from the first differing seq are moved out of the topic (`EventStore.quarantine/5`, into
  `stray_topic/1`) and returned, so the position falls to just below it and the node resends from there.
  """
  alias Polianka.EventStore
  alias Polianka.EventStore.Reader
  alias Polianka.TopicLink.Transcribe
  require Logger

  @timeout 60_000

  @doc "Last seq of `topic` in the hub store, or `{:error, reason}`."
  @spec position(term, String.t()) :: non_neg_integer | {:error, term}
  def position(store, topic) do
    case Reader.last_seq(store, topic) do
      n when is_integer(n) -> n
      e -> {:error, e}
    end
  end

  @doc """
  Apply `events` (maps with `"seq"`) of `topic`. `{:ok, position, applied}` once the contiguous run above the
  position is stored (an empty run is a duplicate frame: nothing applied), `{:gap, position}` when the first new
  event is not `position + 1`, `{:error, reason}` otherwise.
  """
  @spec apply(term, String.t(), [map]) ::
          {:ok, non_neg_integer, non_neg_integer} | {:gap, non_neg_integer} | {:error, term}
  def apply(store, topic, events) when is_list(events) do
    with pos when is_integer(pos) <- position(store, topic),
         :ok <- same_topic(events, topic),
         :ok <- same_history(store, topic, events, pos) do
      fresh = events |> Enum.filter(&(is_integer(&1["seq"]) and &1["seq"] > pos)) |> Enum.sort_by(& &1["seq"])
      store_fresh(store, topic, fresh, pos)
    end
  end

  defp store_fresh(_store, _topic, [], pos), do: {:ok, pos, 0}

  defp store_fresh(store, topic, fresh, pos) do
    case run(fresh, pos + 1) do
      [] -> {:gap, pos}
      run -> with {:ok, run} <- rekey_taken(store, topic, run), do: write(store, topic, run)
    end
  end

  @doc "The hidden topic the hub's own events of a node-owned topic are moved to by `heal/3`."
  def stray_topic(topic), do: "_stray:" <> topic

  @doc """
  The lowest seq of `events` (a node's frame) at which the hub holds a different event (another id), or `nil`.
  A seq the hub has no row at is not a difference.
  """
  @spec first_divergence(term, String.t(), [map]) :: non_neg_integer | nil
  def first_divergence(store, topic, events) do
    theirs = for e <- events, is_map(e), is_integer(e["seq"]), is_binary(e["id"]), into: %{}, do: {e["seq"], e["id"]}

    if map_size(theirs) == 0 do
      nil
    else
      {lo, hi} = theirs |> Map.keys() |> Enum.min_max()
      diverged_in(store, topic, theirs, lo - 1, hi)
    end
  end

  @doc """
  What the hub holds at `seq` and the id the node sent there: `%{seq, stored, incoming}`. `stored` is the hub's id
  (nil when it has no row at `seq`), `incoming` the node's (nil when the batch has no event at `seq`).
  """
  @spec divergence_at(term, String.t(), [map], non_neg_integer) :: %{seq: non_neg_integer, stored: term, incoming: term}
  def divergence_at(store, topic, events, seq) do
    incoming = Enum.find_value(events, fn e -> is_map(e) and e["seq"] == seq and e["id"] end)

    stored =
      case EventStore.read(store, topic, seq - 1, 1) do
        {:ok, [%{"seq" => ^seq, "id" => id}]} -> id
        _ -> nil
      end

    %{seq: seq, stored: stored, incoming: incoming}
  end

  @doc """
  One log line for a divergence at `seq` of `events`: the two ids there, the batch's seq range and count, `from_seq`,
  the hub's position, and the `welcome_pos` and `node_head` the node was welcomed at (`meta` keys `from_seq`,
  `position`, `welcome_pos`, `node_head`).
  """
  @spec divergence_text(term, String.t(), [map], non_neg_integer, map) :: String.t()
  def divergence_text(store, topic, events, seq, meta) do
    d = divergence_at(store, topic, events, seq)
    seqs = for e <- events, is_map(e), is_integer(e["seq"]), do: e["seq"]
    {first, last} = if seqs == [], do: {nil, nil}, else: Enum.min_max(seqs)

    "topic link #{topic}: diverged at seq #{seq}: hub holds #{inspect(d.stored)}, node sent #{inspect(d.incoming)}; " <>
      "batch #{inspect(first)}..#{inspect(last)} (#{length(seqs)} events) from #{inspect(meta[:from_seq])}, " <>
      "hub position #{inspect(meta[:position])}, welcome acked #{inspect(meta[:welcome_pos])}, " <>
      "node head #{inspect(meta[:node_head])}"
  end

  defp diverged_in(store, topic, theirs, after_seq, hi) do
    case EventStore.read(store, topic, after_seq, 1_000) do
      {:ok, []} ->
        nil

      {:ok, rows} ->
        differs = fn r ->
          r["seq"] <= hi and Map.has_key?(theirs, r["seq"]) and
            not same_event_id?(r["id"], theirs[r["seq"]], topic, r["seq"])
        end

        case Enum.find(rows, differs) do
          %{"seq" => seq} ->
            seq

          nil ->
            if List.last(rows)["seq"] >= hi,
              do: nil,
              else: diverged_in(store, topic, theirs, List.last(rows)["seq"], hi)
        end

      _ ->
        nil
    end
  end

  # the events at or below the position must be the node's own: a different id at the same seq is a divergence
  defp same_history(store, topic, events, pos) do
    old = Enum.filter(events, &(is_map(&1) and is_integer(&1["seq"]) and &1["seq"] <= pos))

    case first_divergence(store, topic, old) do
      nil -> :ok
      seq -> {:error, {:diverged, seq}}
    end
  end

  @max_strays 5_000

  @doc """
  Repair the hub's copy of `topic` after `{:diverged, from_seq}`: move the hub's events at and above `from_seq` into
  `stray_topic/1` and return them (`{:ok, strays}`, as maps ready to be appended by the node: id, type, payload,
  node, gen, ts, class, takeaway, origin, v). Refuses (`{:error, :too_many_strays}`) when there are more than #{@max_strays}.
  """
  @spec heal(term, String.t(), non_neg_integer) :: {:ok, [map]} | {:error, term}
  def heal(store, topic, from_seq) do
    with {:ok, strays} <- read_all(store, topic, from_seq - 1, []),
         true <- length(strays) <= @max_strays || {:error, :too_many_strays},
         {:ok, _n} <- EventStore.quarantine(store, topic, from_seq, stray_topic(topic)) do
      {:ok,
       Enum.map(strays, &Map.take(&1, ~w(id type payload node gen ts received_at class takeaway origin v ext_seq)))}
    end
  end

  # `EventStore.read/4` caps a page (1_000): page on until the log ends or there are too many to move
  defp read_all(store, topic, after_seq, acc) do
    case EventStore.read(store, topic, after_seq, @max_strays + 1) do
      {:ok, []} ->
        {:ok, acc}

      {:ok, rows} when length(acc) + length(rows) > @max_strays ->
        {:ok, acc ++ rows}

      {:ok, rows} ->
        read_all(store, topic, List.last(rows)["seq"], acc ++ rows)

      other ->
        other
    end
  end

  @doc """
  Fill holes of the hub copy of `topic` with the node's own `events` (copy repair, `Polianka.TopicLink.CopyCheck`):
  each keeps its seq at or below the position (`EventStore.append_raw/5` `fill: true`). Idempotent by seq: a seq the
  copy already holds is skipped, so a repeated fill writes nothing. An event whose id the hub store holds elsewhere
  comes back with that other seq and fills nothing. Only seqs below the position are holes (anything above it is the
  link's to apply, and a heal may just have lowered it): others are ignored. Filled events are announced and transcribed like applied ones.
  `{:ok, filled_seqs, not_filled_events}` or `{:error, reason}`. Called by the copy's owner, `Hub.fill/4`.
  """
  @spec fill(term, String.t(), [map]) :: {:ok, [non_neg_integer], [map]} | {:error, term}
  def fill(store, topic, events) when is_list(events) do
    with :ok <- same_topic(events, topic),
         true <- Enum.all?(events, &(is_integer(&1["seq"]) and is_binary(&1["id"]))) || {:error, :bad_event},
         pos when is_integer(pos) <- position(store, topic),
         below = Enum.filter(events, &(&1["seq"] < pos)),
         {:ok, taken} <- taken_seqs(store, topic, Enum.map(below, & &1["seq"])) do
      evs =
        below
        |> Enum.reject(&MapSet.member?(taken, &1["seq"]))
        |> Enum.uniq_by(& &1["seq"])
        |> Enum.map(&(&1 |> Map.drop(["rowid", "enc"]) |> Map.put("topic", topic)))

      if evs == [], do: {:ok, [], []}, else: write_fill(store, topic, evs)
    end
  end

  defp taken_seqs(_store, _topic, []), do: {:ok, MapSet.new()}

  defp taken_seqs(store, topic, seqs) do
    marks = Enum.map_join(2..(length(seqs) + 1), ",", &"?#{&1}")
    sql = "SELECT seq FROM events WHERE topic = ?1 AND seq IN (#{marks})"

    with {:ok, rows} <- EventStore.pool_read(store, sql, [topic | seqs], @timeout),
         do: {:ok, MapSet.new(rows, fn [s] -> s end)}
  end

  defp write_fill(store, topic, evs) do
    case EventStore.append_raw(store, evs, [], @timeout, fill: true) do
      {:ok, got} ->
        {filled, other} = evs |> Enum.zip(got) |> Enum.split_with(fn {e, s} -> s == e["seq"] end)
        filled = Enum.map(filled, &elem(&1, 0))

        if filled != [] do
          EventStore.announce_stored(topic, filled)
          Transcribe.cast(store, topic, filled)
        end

        {:ok, Enum.map(filled, & &1["seq"]), Enum.map(other, &elem(&1, 0))}

      {:error, _} = e ->
        e

      other ->
        {:error, other}
    end
  end

  defp same_topic(events, topic) do
    if Enum.all?(events, &(is_map(&1) and (&1["topic"] == nil or &1["topic"] == topic))),
      do: :ok,
      else: {:error, :wrong_topic}
  end

  defp run(events, next),
    do: Enum.take_while(Enum.with_index(events, next), fn {e, n} -> e["seq"] == n end) |> Enum.map(&elem(&1, 0))

  # a seq that is taken: when the frame shows a different id at one of the hub's seqs, that is a divergence to heal
  defp diverged_or(error, store, topic, run) do
    case first_divergence(store, topic, run) do
      nil -> error
      seq -> {:error, {:diverged, seq}}
    end
  end

  # The store's event ids are global: an id another topic or seq already holds would be deduplicated to that row, so the
  # node's seq would be acked without being stored. Such an event is stored under "<id>@<topic>:<seq>" instead. The node
  # is never touched, and every re-key is logged with the old id and the holder.
  defp rekey_taken(store, topic, run) do
    run
    |> Enum.reduce_while({:ok, []}, fn ev, {:ok, acc} ->
      case rekey_one(store, topic, ev) do
        {:ok, ev} -> {:cont, {:ok, [ev | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      err -> err
    end
  end

  defp rekey_one(store, topic, %{"id" => id, "seq" => seq} = ev) do
    case Reader.id_holder(store, id) do
      nil ->
        {:ok, ev}

      {^topic, ^seq} ->
        {:ok, ev}

      {:error, _} = err ->
        err

      {holder, held} ->
        new = rekeyed_id(id, topic, seq)

        case Reader.id_holder(store, new) do
          nil ->
            Logger.warning(
              "topic link #{topic}: event #{seq} id #{id} is held by #{holder} seq #{held}, stored as #{new}"
            )

            {:ok, Map.put(ev, "id", new)}

          {:error, _} = err ->
            err

          _ ->
            {:error, {:id_taken, seq, new, holder, held}}
        end
    end
  end

  defp rekeyed_id(id, topic, seq), do: "#{id}@#{topic}:#{seq}"

  @doc "The node's id for a stored id: the re-keyed form `id@topic:seq` (see `rekey_taken/3`) maps back to `id`."
  def canonical_id(id, topic, seq) when is_binary(id) do
    suffix = "@#{topic}:#{seq}"
    if String.ends_with?(id, suffix), do: binary_part(id, 0, byte_size(id) - byte_size(suffix)), else: id
  end

  def canonical_id(id, _topic, _seq), do: id

  # a stored id is the node's own id, or the re-keyed form of it (see rekey_taken/3)
  defp same_event_id?(stored, theirs, topic, seq), do: stored == theirs or stored == rekeyed_id(theirs, topic, seq)

  defp write(store, topic, run) do
    evs = Enum.map(run, &(&1 |> Map.drop(["rowid", "enc"]) |> Map.put("topic", topic)))

    case EventStore.append_raw(store, evs, [], @timeout) do
      {:ok, _} ->
        EventStore.announce_stored(topic, evs)
        Transcribe.cast(store, topic, evs)
        {:ok, List.last(run)["seq"], length(run)}

      {:error, {:seq_conflict, _, _, _}} = e ->
        diverged_or(e, store, topic, run)

      {:error, _} = e ->
        e

      other ->
        {:error, other}
    end
  end
end
