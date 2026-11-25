defmodule Polianka.EventStore.Insert do
  @moduledoc """
  Pure helpers of the writer's insert path: where a new event lands (`place/3`), its column values
  (`params/4`) and the `:status_dedupe` filter (`status_dedupe/3`).
  """
  alias Polianka.EventStore

  # seq and rowid of a new event: the next seq, or the given one of a raw event (see `raw/4`)
  def place(ev, last, {raw?, renumber}) do
    given = if raw?, do: ev["seq"]

    cond do
      not is_integer(given) -> {:ok, last + 1, if(raw? and not renumber, do: ev["rowid"])}
      given > last -> {:ok, given, if(renumber, do: nil, else: ev["rowid"])}
      renumber -> {:ok, last + 1, nil}
      true -> {:error, {:seq_conflict, ev["topic"], given, last}}
    end
  end

  def params(ev, id, seq, rowid) do
    now = EventStore.now_iso()

    [
      rowid,
      id,
      ev["topic"],
      seq,
      ev["node"],
      ev["gen"],
      ev["ts"] || now,
      ev["received_at"] || now,
      ev["type"],
      ev["class"] || "infra",
      ev["takeaway"],
      ev["origin"] || "elixir",
      ev["v"] || Polianka.Protocol.Upcast.current_version(),
      ev["payload"],
      if(is_integer(ev["ext_seq"]), do: ev["ext_seq"])
    ]
  end

  # :status_dedupe on: a session.status whose payload equals the node's previous status (no other event of
  # the node in between) is not stored. The cache rides in the batch's `seqs` map (reset on a failed batch).
  @status_cache_max 20_000
  def status_dedupe(%{"node" => node, "type" => type} = ev, false, seqs) when is_binary(node) do
    key = {:status, node}

    cond do
      type != "session.status" ->
        {:keep, if(is_map_key(seqs, key), do: Map.delete(seqs, key), else: seqs)}

      not Polianka.Flags.on?(ev["topic"], :status_dedupe) ->
        {:keep, seqs}

      Map.get(seqs, key) == ev["payload"] and is_binary(ev["payload"]) ->
        {:dup, seqs}

      true ->
        seqs =
          if map_size(seqs) > @status_cache_max,
            do: Map.reject(seqs, fn {k, _} -> match?({:status, _}, k) end),
            else: seqs

        {:keep, Map.put(seqs, key, ev["payload"])}
    end
  end

  def status_dedupe(_ev, _raw?, seqs), do: {:keep, seqs}
end
