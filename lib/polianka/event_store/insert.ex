defmodule Polianka.EventStore.Insert do
  @moduledoc """
  Pure helpers of the writer's insert path: where a new event lands (`place/3`), its column values
  (`params/4`) and the status dedupe filter (`status_dedupe/3`).
  """
  alias Polianka.EventStore

  # seq and rowid of a new event: the next seq, or the given one of a raw event (see `raw/4`)
  # `:fill` (copy repair) keeps a given seq below the last one: it fills a hole, UNIQUE(topic, seq) refuses a taken seq
  def place(%{"seq" => given}, _last, {true, :fill}) when is_integer(given), do: {:ok, given, nil}

  def place(ev, last, {raw?, renumber}) do
    given = if raw?, do: ev["seq"]

    cond do
      not is_integer(given) -> {:ok, last + 1, if(raw? and not renumber, do: ev["rowid"])}
      given > last -> {:ok, given, if(renumber, do: nil, else: ev["rowid"])}
      renumber -> {:ok, last + 1, nil}
      true -> {:error, {:seq_conflict, ev["topic"], given, last}}
    end
  end

  @doc "The writer's INSERT statement: `Sql.event_cols/0` plus enc (16 params)."
  def insert_sql do
    "INSERT INTO events (#{Enum.join(EventStore.Sql.event_cols() ++ ["enc"], ", ")}) VALUES (#{Enum.map_join(1..16, ", ", &"?#{&1}")})"
  end

  @doc false
  def upgrade(%{vsn: v, db: db, stmts: %{ins: old} = stmts} = st) when v < 2 and is_reference(db) do
    {:ok, ins} = Exqlite.Sqlite3.prepare(db, insert_sql())
    Exqlite.Sqlite3.release(db, old)
    %{st | stmts: %{stmts | ins: ins}}
  end

  def upgrade(st), do: st

  # floor 256 B, not 1 KB: session.status rows average 730 B and are most of core.db (evidence/22.md)
  @zstd_min 256
  # types some SQL reads straight from the payload column (PoliankaWeb.Read json_extract), kept as text
  @plain_types ~w(session.spawned session.reported)
  def plain_types, do: @plain_types

  @doc "`{payload column value, enc}`: a payload over 256 B is stored as a zstd blob (enc `z`), except plain types."
  def encode_payload(%{"payload" => p, "topic" => _topic, "type" => type})
      when is_binary(p) and byte_size(p) > @zstd_min do
    if type in @plain_types,
      do: {p, nil},
      else: {{:blob, EventStore.zstd(p)}, "z"}
  end

  def encode_payload(ev), do: {ev["payload"], nil}

  def params(ev, id, seq, rowid) do
    now = EventStore.now_iso()
    {payload, enc} = encode_payload(ev)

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
      payload,
      if(is_integer(ev["ext_seq"]), do: ev["ext_seq"]),
      enc
    ]
  end

  # a session.status whose payload equals the node's previous status (no other event of
  # the node in between) is not stored. The cache rides in the batch's `seqs` map (reset on a failed batch).
  @status_cache_max 20_000
  def status_dedupe(%{"node" => node, "type" => type} = ev, false, seqs) when is_binary(node) do
    key = {:status, node}

    cond do
      type != "session.status" ->
        {:keep, if(is_map_key(seqs, key), do: Map.delete(seqs, key), else: seqs)}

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
