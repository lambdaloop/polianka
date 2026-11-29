defmodule Polianka.Pi.Sync do
  @moduledoc """
  G59 (TS ext/host/pi-sync.ts), pi → jcode only: a topic begun in pi resumes in jcode with what pi added since the
  last conversion (jcode → pi export and running sessions on pi were removed).

  The identity file (`<jcode home>/topic.json`) carries `"sync"`: `pi_file`, `pi_leaf` (pi branch tip), `jcode_msgs`
  (jcode messages already copied) and `cost` (manager cost both sides agreed on). A sync copies only what is new:

    * `import_pi_delta/1` (pi → jcode, before the jcode root starts): pi entries after `pi_leaf` become jcode messages, pi's
      added cost goes into `polianka-cost.json`, a model/thinking change is stored as `pending_model`;

  Pure file functions, no process state.
  """
  alias Polianka.Pi.Import

  # ---------------------------------------------------------------- jcode side

  @doc "A jcode session as stored: snapshot messages then each journal entry's appended messages (deduped by id); meta merged."
  def read_jcode_session(home, sid) do
    snap = Import.read_json(snap_file(home, sid)) || %{}
    messages = if is_list(snap["messages"]), do: snap["messages"], else: []

    journal =
      case File.read(journal_file(home, sid)) do
        {:ok, t} -> for l <- String.split(t, "\n"), String.trim(l) != "", {:ok, %{} = e} <- [JSON.decode(l)], do: e
        _ -> []
      end

    {msgs, _seen, meta} =
      Enum.reduce(journal, {Enum.reverse(messages), MapSet.new(messages, & &1["id"]), %{}}, fn e, {acc, seen, meta} ->
        meta = if is_map(e["meta"]), do: e["meta"], else: meta

        {acc, seen} =
          Enum.reduce(List.wrap(e["append_messages"]), {acc, seen}, fn m, {a, s} ->
            if is_map(m) and not MapSet.member?(s, m["id"]), do: {[m | a], MapSet.put(s, m["id"])}, else: {a, s}
          end)

        {acc, seen, meta}
      end)

    %{messages: Enum.reverse(msgs), meta: snap |> Map.delete("messages") |> Map.merge(meta)}
  end

  @doc "Fold the journal into the snapshot and add `extra` messages; the journal is deleted."
  def append_to_jcode_session(home, sid, extra) do
    %{messages: messages, meta: meta} = read_jcode_session(home, sid)

    next =
      meta
      |> Map.drop(["compaction_unchanged", "route_api_method_present"])
      |> Map.merge(%{"id" => sid, "messages" => messages ++ extra, "updated_at" => now()})

    Import.write_atomic(snap_file(home, sid), JSON.encode!(next))
    File.rm(journal_file(home, sid))
    :ok
  end

  defp snap_file(home, sid), do: Path.join([home, "sessions", "#{sid}.json"])
  defp journal_file(home, sid), do: Path.join([home, "sessions", "#{sid}.journal.jsonl"])

  # ---------------------------------------------------------------- pi side

  @doc "Tip of the pi file's last-written branch (last entry with an id), or nil."
  def pi_leaf(file) do
    case for(%{"id" => id} <- Import.read_entries(file), id != nil, do: id) do
      [] -> nil
      ids -> List.last(ids)
    end
  end

  @doc "Cost recorded in a pi file (message usage, usage entries, compaction/branch summary usage)."
  def pi_total_cost(file) do
    file
    |> Import.read_entries()
    |> Enum.reduce(0.0, fn
      %{"type" => "message", "message" => %{"usage" => %{"cost" => c}}}, acc -> acc + num(c["total"])
      %{"type" => "usage", "usage" => %{"cost" => c}}, acc -> acc + num(c["total"])
      %{"type" => t, "usage" => %{"cost" => c}}, acc when t in ["compaction", "branch_summary"] -> acc + num(c["total"])
      _, acc -> acc
    end)
  end

  defp num(n) when is_number(n), do: n * 1.0
  defp num(_), do: 0.0

  @doc "Model and thinking level in force after `after_leaf` (the last model_change / thinking_level_change), or nil."
  def pi_model_pref(file, after_leaf \\ nil) do
    es = Import.read_entries(file)
    from = if after_leaf, do: (Enum.find_index(es, &(&1["id"] == after_leaf)) || -1) + 1, else: 0

    {p, id, th} =
      es
      |> Enum.drop(from)
      |> Enum.reduce({nil, nil, nil}, fn
        %{"type" => "model_change", "provider" => p, "modelId" => m}, {_, _, t}
        when is_binary(p) and p != "" and is_binary(m) and m != "" ->
          {p, m, t}

        %{"type" => "thinking_level_change", "thinkingLevel" => t}, {p, m, _} when is_binary(t) and t != "" ->
          {p, m, t}

        _, acc ->
          acc
      end)

    if p && id, do: if(th, do: %{"provider" => p, "id" => id, "thinking" => th}, else: %{"provider" => p, "id" => id})
  end

  # entries from after_leaf (exclusive) to the tip, or nil when the tip does not descend from after_leaf
  @doc false
  def branch_since(file, after_leaf) do
    es = for %{"id" => id} = e <- Import.read_entries(file), id != nil, do: e
    by_id = Map.new(es, &{&1["id"], &1})

    case walk(List.last(es), by_id, after_leaf, []) do
      nil -> diverged(List.last(es), by_id, after_leaf)
      entries -> entries
    end
  end

  # The pi tip no longer descends from the saved leaf (the user went back in pi and branched): what was copied
  # before stays, and the entries of the new branch since it left the old one are the delta.
  # nil when the saved leaf is unknown.
  defp diverged(_tip, _by, nil), do: nil

  defp diverged(tip, by, after_leaf) do
    if Map.has_key?(by, after_leaf) do
      old = ancestry(Map.get(by, after_leaf), by, MapSet.new())
      new_since(tip, by, old, [])
    end
  end

  defp ancestry(nil, _by, acc), do: acc

  defp ancestry(%{"id" => id} = e, by, acc),
    do: ancestry(e["parentId"] && Map.get(by, e["parentId"]), by, MapSet.put(acc, id))

  defp new_since(nil, _by, _old, _acc), do: nil

  defp new_since(%{"id" => id} = e, by, old, acc) do
    cond do
      MapSet.member?(old, id) -> acc
      e["parentId"] == nil -> [e | acc]
      # a dangling parent: the branch is not connected to anything we know, so it is not copied
      Map.has_key?(by, e["parentId"]) -> new_since(Map.get(by, e["parentId"]), by, old, [e | acc])
      true -> nil
    end
  end

  defp walk(nil, _by, nil, acc), do: acc
  defp walk(nil, _by, _leaf, _acc), do: nil
  defp walk(%{"id" => leaf}, _by, leaf, acc), do: acc
  defp walk(e, by, leaf, acc), do: walk(e["parentId"] && Map.get(by, e["parentId"]), by, leaf, [e | acc])

  @doc false
  def pi_delta_messages(entries) do
    Enum.flat_map(entries, fn
      %{"type" => "message", "message" => %{"role" => r} = m} when r in ["user", "assistant", "toolResult"] ->
        [m]

      %{"type" => "message", "message" => %{"role" => "bashExecution"} = m} ->
        if m["excludeFromContext"],
          do: [],
          else: [
            %{
              "role" => "user",
              "content" => [%{"type" => "text", "text" => "Ran `#{m["command"]}`\n#{m["output"] || ""}"}],
              "timestamp" => m["timestamp"]
            }
          ]

      %{"type" => "message", "message" => %{"role" => r, "content" => c} = m}
      when r != "system" and (is_binary(c) or is_list(c)) ->
        [%{"role" => "user", "content" => c, "timestamp" => m["timestamp"]}]

      %{"type" => "custom_message", "content" => c} = e ->
        [
          %{
            "role" => "user",
            "content" => if(is_binary(c), do: [%{"type" => "text", "text" => c}], else: c),
            "timestamp" => e["timestamp"]
          }
        ]

      %{"type" => t, "summary" => s} when t in ["compaction", "branch_summary"] and is_binary(s) and s != "" ->
        [%{"role" => "user", "content" => [%{"type" => "text", "text" => "<summary>\n#{s}\n</summary>"}]}]

      _ ->
        []
    end)
  end

  @doc "Strip the `[context-ref: mNNNN]` labels jcode adds for the model."
  def strip_refs(t) do
    t
    |> String.replace(~r/\s*(?:\[context-ref: m\d+\]\s*)+$/, "")
    |> String.replace(~r/[ \t]*\[context-ref: m\d+\]/, "")
  end

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp import_messages(o, pf, sync) do
    leaf = pi_leaf(pf)

    if leaf && leaf != sync["pi_leaf"] do
      case branch_since(pf, sync["pi_leaf"]) do
        nil ->
          {0, nil, leaf}

        entries ->
          msgs = entries |> pi_delta_messages() |> Import.to_jcode_messages()
          if msgs != [], do: append_to_jcode_session(o.home, o.sid, msgs)
          {length(msgs), pi_model_pref(pf, sync["pi_leaf"]), leaf}
      end
    else
      {0, nil, sync["pi_leaf"]}
    end
  end

  defp sync_cost(o, pf, sync) do
    pi_cost = pi_total_cost(pf)
    base = num(sync["cost"])
    delta = pi_cost - base

    if abs(delta) > 1.0e-9 do
      cf = Path.join(o.home, "polianka-cost.json")
      saved = Import.read_json(cf) || %{}
      by = saved["byModel"] || %{}

      saved =
        saved
        |> Map.put("total", num(saved["total"]) + delta)
        |> Map.put("byModel", Map.put(by, "pi/earlier", num(by["pi/earlier"]) + delta))

      Import.write_atomic(cf, JSON.encode!(saved))
      pi_cost
    else
      base
    end
  end

  @doc """
  Copy what is new in the pi file since the last sync into the jcode session record, its cost into `polianka-cost.json`
  (byModel "pi/earlier"), and store a model/thinking change as identity `pending_model`. Options: home, sid, identity.
  Returns the number of jcode messages added.
  """
  def import_pi_delta(o) do
    ident = Import.read_json(o.identity) || %{}
    sync = ident["sync"]

    if is_map(sync) and is_binary(sync["pi_file"]) and File.exists?(sync["pi_file"]) do
      pf = sync["pi_file"]
      {added, pending, new_leaf} = import_messages(o, pf, sync)
      base = sync_cost(o, pf, sync)

      session = read_jcode_session(o.home, o.sid)
      next = %{"pi_file" => pf, "pi_leaf" => new_leaf, "jcode_msgs" => length(session.messages), "cost" => base}
      ident = ident |> Map.put("sync", next) |> then(&if(pending, do: Map.put(&1, "pending_model", pending), else: &1))
      Import.write_atomic(o.identity, JSON.encode!(ident))
      added
    else
      0
    end
  end
end
