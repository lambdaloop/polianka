defmodule Polianka.Topic.Write do
  @moduledoc """
  The append path of a topic server: building event rows, committing them to the store, folding them into the
  projection and catching up with events other writers committed. Moved out of Polianka.Topic.Server; every
  function takes the server's state map and returns it updated.
  """

  require Logger

  alias Polianka.Topic.{Append, Effects, Restore}

  def now_iso, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp class_of(type) do
    case Map.get(Polianka.Protocol.Generated.events(), type) do
      %{class: c} -> to_string(c)
      _ -> "fact"
    end
  rescue
    _ -> "fact"
  end

  def build(st, attrs, origin) do
    a = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
    type = a["type"]

    %{
      "id" => a["id"] || "e_" <> Base.encode16(:crypto.strong_rand_bytes(10), case: :lower),
      "topic" => st.topic,
      "node" => a["node"],
      "gen" => a["gen"],
      "ts" => a["ts"] || now_iso(),
      "received_at" => now_iso(),
      "type" => type,
      "class" => a["class"] || class_of(type),
      "takeaway" => a["takeaway"],
      "origin" => origin,
      "v" => a["v"] || 2,
      "payload" => a["payload"] || %{}
    }
    |> then(fn e -> if a["ext_seq"], do: Map.put(e, "ext_seq", a["ext_seq"]), else: e end)
  end

  # Lili's start-card answers launch, cancel or retry the session proposal (G31/C41)
  defp followups(st, fresh) do
    case Polianka.Tools.Hub.start_card_followups(st.proj, st.topic, fresh) do
      [] ->
        st

      evs ->
        case do_append(st, evs) do
          {:ok, _, st} -> st
          {:error, _, st} -> st
        end
    end
  end

  def do_append(st, events, rows \\ [])
  def do_append(st, [], _rows), do: {:ok, [], st}

  def do_append(st, events, rows) do
    case Restore.safe(Append.commit(st, events, rows)) do
      {:ok, seqs} when is_list(seqs) ->
        # a foreign event landed before ours: folding ours alone would skip it for good, so read the range
        # (a deduped status has no seq: the first stored one decides)
        case Enum.find(seqs, &is_integer/1) do
          first when is_integer(first) and first > st.seq + 1 -> {:ok, seqs, catch_up(st)}
          _ -> {:ok, seqs, fold_appended(st, events, seqs)}
        end

      other ->
        {:error, other, st}
    end
  end

  defp fold_appended(st, events, seqs) do
    fresh = Append.fresh(st, events, seqs)
    st = Enum.reduce(fresh, st, &Restore.fold/2) |> tap(fn _ -> Polianka.Latency.mark(:fold, fresh) end)
    st = Restore.maybe_checkpoint(%{st | since_ckpt: st.since_ckpt + length(fresh)})
    Effects.broadcast(st, fresh) |> tap(fn _ -> Polianka.Latency.mark(:pubsub, fresh) end)
    Effects.wake_delegated(st, fresh)
    Effects.dev_touch(st, fresh)
    followups(st, fresh)
  end

  def catch_up(st) do
    case Restore.safe(fn -> st.store.read(st.store_name, st.topic, st.seq, 250) end) do
      {:ok, l} when is_list(l) ->
        catch_up_page(st, l)

      l when is_list(l) ->
        catch_up_page(st, l)

      e ->
        Logger.warning("topic #{st.topic}: catch-up read failed #{inspect(e, limit: 5)}")
        st
    end
  end

  defp catch_up_page(st, evs) do
    case Enum.filter(evs, &((&1["seq"] || 0) > st.seq)) do
      [] ->
        st

      fresh ->
        st = Enum.reduce(fresh, st, &Restore.fold/2) |> tap(fn _ -> Polianka.Latency.mark(:fold, fresh) end)
        st = Restore.maybe_checkpoint(%{st | since_ckpt: st.since_ckpt + length(fresh)})
        Effects.broadcast(st, fresh) |> tap(fn _ -> Polianka.Latency.mark(:pubsub, fresh) end)
        Effects.wake_delegated(st, fresh)
        Effects.dev_touch(st, fresh)
        st |> followups(fresh) |> catch_up()
    end
  end

  @doc "`{:append, events}` call: hub-origin events appended in one batch."
  def append(st, events) do
    evs = Enum.map(events, &build(st, &1, "hub"))

    case do_append(st, evs) do
      {:ok, seqs, st} -> {:reply, {:ok, seqs}, st}
      {:error, e, st} -> {:reply, {:error, e}, st}
    end
  end

  @doc "R43: the debounced dev/ commit landed; record dev.committed (TS root.ts devRepo.onCommit)."
  def dev_committed(st, r) do
    p = Map.take(r, ["sha", "files", "bytes", "excluded", "reason", "message"])
    node = List.first(r["nodes"] || [])

    case do_append(st, [build(st, %{type: "dev.committed", node: node, payload: p}, "hub")]) do
      {:ok, _, st} ->
        {:noreply, st}

      {:error, e, st} ->
        Logger.warning("topic #{st.topic}: dev.committed not recorded: #{inspect(e)}")
        {:noreply, st}
    end
  end
end
