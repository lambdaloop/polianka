defmodule Polianka.Pi.Sync do
  @moduledoc """
  G59 (TS ext/host/pi-sync.ts): keep one topic root's conversation, model and cost in step between a pi session file and a
  jcode session record, so the root can be stopped and resumed with either harness without losing anything.

  The identity file (`<jcode home>/topic.json`) carries `"sync"`: `pi_file`, `pi_leaf` (pi branch tip), `jcode_msgs`
  (jcode messages already copied) and `cost` (manager cost both sides agreed on). A sync copies only what is new:

    * `import_pi_delta/1` (pi → jcode, before the jcode root starts): pi entries after `pi_leaf` become jcode messages, pi's
      added cost goes into `polianka-cost.json`, a model/thinking change is stored as `pending_model`;
    * `export_jcode_to_pi/1` (jcode → pi, when the jcode root quits or settles): jcode messages after `jcode_msgs` are
      appended to the pi file (a new pi file for a topic begun in jcode), with jcode's cost delta on the last assistant
      message and its model/thinking as pi entries.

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
      Enum.reduce(journal, {Enum.reverse(messages), MapSet.new(messages, &(&1["id"])), %{}}, fn e, {acc, seen, meta} ->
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
        %{"type" => "model_change", "provider" => p, "modelId" => m}, {_, _, t} when is_binary(p) and p != "" and is_binary(m) and m != "" -> {p, m, t}
        %{"type" => "thinking_level_change", "thinkingLevel" => t}, {p, m, _} when is_binary(t) and t != "" -> {p, m, t}
        _, acc -> acc
      end)

    if p && id, do: if(th, do: %{"provider" => p, "id" => id, "thinking" => th}, else: %{"provider" => p, "id" => id})
  end

  # entries from after_leaf (exclusive) to the tip, or nil when the tip does not descend from after_leaf
  @doc false
  def branch_since(file, after_leaf) do
    es = for %{"id" => id} = e <- Import.read_entries(file), id != nil, do: e
    by_id = Map.new(es, &{&1["id"], &1})
    walk(List.last(es), by_id, after_leaf, [])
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
        if m["excludeFromContext"], do: [],
          else: [%{"role" => "user", "content" => [%{"type" => "text", "text" => "Ran `#{m["command"]}`\n#{m["output"] || ""}"}], "timestamp" => m["timestamp"]}]

      %{"type" => "message", "message" => %{"role" => r, "content" => c} = m} when r != "system" and (is_binary(c) or is_list(c)) ->
        [%{"role" => "user", "content" => c, "timestamp" => m["timestamp"]}]

      %{"type" => "custom_message", "content" => c} = e ->
        [%{"role" => "user", "content" => if(is_binary(c), do: [%{"type" => "text", "text" => c}], else: c), "timestamp" => e["timestamp"]}]

      %{"type" => t, "summary" => s} when t in ["compaction", "branch_summary"] and is_binary(s) and s != "" ->
        [%{"role" => "user", "content" => [%{"type" => "text", "text" => "<summary>\n#{s}\n</summary>"}]}]

      _ ->
        []
    end)
  end

  @doc "Strip the `[context-ref: mNNNN]` labels jcode adds for the model."
  def strip_refs(t) do
    t |> String.replace(~r/\s*(?:\[context-ref: m\d+\]\s*)+$/, "") |> String.replace(~r/[ \t]*\[context-ref: m\d+\]/, "")
  end

  defp empty_usage(total \\ 0) do
    %{"input" => 0, "output" => 0, "cacheRead" => 0, "cacheWrite" => 0, "totalTokens" => 0,
      "cost" => %{"input" => 0, "output" => 0, "cacheRead" => 0, "cacheWrite" => 0, "total" => total}}
  end

  @doc """
  jcode StoredMessages → pi messages. A tool result becomes its own toolResult message; reasoning is dropped; an assistant
  call without a result is closed with an error result. `label` (%{provider, model}) labels assistant messages.
  """
  def jcode_to_pi_messages(messages, %{provider: provider, model: model}) do
    {out, _names} =
      Enum.reduce(messages, {[], %{}}, fn
        %{"role" => "assistant", "content" => c} = m, {out, names} when is_list(c) ->
          {content, names} =
            Enum.reduce(c, {[], names}, fn
              %{"type" => "text", "text" => t}, {bs, n} when is_binary(t) and t != "" -> {[%{"type" => "text", "text" => strip_refs(t)} | bs], n}
              %{"type" => "tool_use", "id" => id} = b, {bs, n} ->
                {[%{"type" => "toolCall", "id" => to_string(id), "name" => to_string(b["name"]), "arguments" => b["input"] || %{}} | bs], Map.put(n, id, to_string(b["name"]))}
              _, acc -> acc
            end)

          content = Enum.reverse(content)

          if content == [] do
            {out, names}
          else
            stop = if Enum.any?(content, &(&1["type"] == "toolCall")), do: "toolUse", else: "stop"
            a = %{"role" => "assistant", "content" => content, "api" => "jcode", "provider" => provider, "model" => model,
              "usage" => empty_usage(), "stopReason" => stop, "timestamp" => ts(m)}
            {[a | out], names}
          end

        %{"role" => "user", "content" => c} = m, {out, names} when is_list(c) ->
          {text, results} =
            Enum.reduce(c, {[], []}, fn
              %{"type" => "text", "text" => t}, {tx, rs} when is_binary(t) and t != "" -> {[%{"type" => "text", "text" => strip_refs(t)} | tx], rs}
              %{"type" => "image", "data" => d} = b, {tx, rs} when d not in [nil, ""] -> {[%{"type" => "image", "data" => d, "mimeType" => b["media_type"] || "image/png"} | tx], rs}
              %{"type" => "tool_result"} = b, {tx, rs} ->
                r = %{"role" => "toolResult", "toolCallId" => to_string(b["tool_use_id"]), "toolName" => Map.get(names, b["tool_use_id"], "tool"),
                  "isError" => !!b["is_error"], "content" => [%{"type" => "text", "text" => strip_refs(result_text(b["content"]))}], "timestamp" => ts(m)}
                {tx, [r | rs]}
              _, acc -> acc
            end)

          text = Enum.reverse(text)
          out = Enum.reverse(results) |> Enum.reduce(out, &[&1 | &2])
          keep = Enum.any?(text, &(&1["type"] != "text" or String.trim(&1["text"]) != ""))
          {if(keep, do: [%{"role" => "user", "content" => text, "timestamp" => ts(m)} | out], else: out), names}

        _, acc ->
          acc
      end)

    out = Enum.reverse(out)
    answered = for %{"role" => "toolResult", "toolCallId" => id} <- out, into: MapSet.new(), do: id

    Enum.flat_map(out, fn
      %{"role" => "assistant", "content" => c} = m ->
        [m | for(%{"type" => "toolCall", "id" => id} = b <- c, not MapSet.member?(answered, id),
          do: %{"role" => "toolResult", "toolCallId" => id, "toolName" => b["name"], "isError" => true,
            "content" => [%{"type" => "text", "text" => "(no result: the jcode manager stopped before this tool finished)"}], "timestamp" => m["timestamp"]})]

      m ->
        [m]
    end)
  end

  defp ts(m) do
    with t when is_binary(t) <- m["timestamp"], {:ok, d, _} <- DateTime.from_iso8601(t) do
      DateTime.to_unix(d, :millisecond)
    else
      _ -> System.system_time(:millisecond)
    end
  end

  defp result_text(c) when is_binary(c), do: c

  defp result_text(c) when is_list(c) do
    c
    |> Enum.map(fn
      s when is_binary(s) -> s
      %{"type" => "text", "text" => t} -> t
      %{"type" => "image"} -> "[image]"
      _ -> ""
    end)
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n")
  end

  defp result_text(nil), do: ""
  defp result_text(c), do: to_string(c)

  @doc "jcode provider key / model → pi provider id, or nil when pi has no such provider."
  def pi_model_of_jcode(meta) do
    id = if is_binary(meta["model"]), do: String.replace(meta["model"], ~r/\[1m\]$/, ""), else: ""
    key = meta["provider_key"] |> Kernel.||("") |> to_string() |> String.downcase()

    provider =
      cond do
        id == "" -> nil
        key in ["claude", "claude-oauth", "claude-api"] or String.starts_with?(id, "claude-") -> "anthropic"
        key == "openai" or String.starts_with?(id, "gpt-") -> "openai"
        true -> nil
      end

    if provider, do: %{"provider" => provider, "id" => id}
  end

  defp pi_thinking(e) when is_binary(e) and e not in ["", "none"], do: e
  defp pi_thinking(_), do: "off"

  @doc """
  Copy what is new in the jcode session since the last sync into the pi file. Options: cwd, name, entry (topic map with
  root_session_id), home, sid, identity (path). Returns the number of pi messages written.
  """
  def export_jcode_to_pi(o) do
    ident = Import.read_json(o.identity) || %{}
    sync = ident["sync"] || %{}
    session = read_jcode_session(o.home, o.sid)
    total = length(session.messages)
    cost_now = num((Import.read_json(Path.join(o.home, "polianka-cost.json")) || %{})["total"])
    file = if is_binary(sync["pi_file"]) and File.exists?(sync["pi_file"]), do: sync["pi_file"]
    from = if file, do: min(sync["jcode_msgs"] || 0, total), else: 0
    delta = Enum.drop(session.messages, from)
    cost_delta = cost_now - if(file, do: num(sync["cost"]), else: 0.0)
    pref = pi_model_of_jcode(session.meta)
    thinking = pi_thinking(session.meta["reasoning_effort"])
    before = file && pi_model_pref(file)

    model_changed =
      pref != nil and
        (before == nil or before["provider"] != pref["provider"] or before["id"] != pref["id"] or (before["thinking"] || "off") != thinking)

    cond do
      file && delta == [] && not model_changed && abs(cost_delta) < 1.0e-9 -> 0
      file == nil && total == 0 -> 0
      true -> do_export(o, ident, sync, session, file, delta, cost_now, cost_delta, pref, thinking, model_changed)
    end
  end

  defp do_export(o, ident, sync, session, file, delta, cost_now, cost_delta, pref, thinking, model_changed) do
    start =
      if file do
        used = for(%{"id" => id} <- Import.read_entries(file), into: MapSet.new(), do: id)
        {file, used, pi_leaf(file), []}
      else
        dir = hd(Import.session_dirs(o.cwd))
        File.mkdir_p!(dir)
        now = DateTime.utc_now()
        uuid = uuid4()
        f = Path.join(dir, "#{now |> DateTime.to_iso8601() |> String.replace(~r/[:.]/, "-")}_#{uuid}.jsonl")
        header = JSON.encode!(%{"type" => "session", "version" => 3, "id" => uuid, "timestamp" => DateTime.to_iso8601(now), "cwd" => o.cwd})
        acc = {f, MapSet.new(), nil, [header]}

        acc =
          if pref,
            do: acc |> add(%{"type" => "model_change", "provider" => pref["provider"], "modelId" => pref["id"]}) |> add(%{"type" => "thinking_level_change", "thinkingLevel" => thinking}),
            else: acc

        acc
        |> add(%{"type" => "custom", "customType" => "polianka.topic", "data" => o.entry})
        |> add(%{"type" => "custom", "customType" => "polianka.root_session_id", "data" => %{"session_id" => o.entry["root_session_id"]}})
        |> add(%{"type" => "session_info", "name" => o.name})
      end

    {file, used, parent, lines} =
      start
      |> then(fn {_, _, _, ls} = acc ->
        if model_changed and is_binary(sync["pi_file"]) and Enum.all?(ls, &(not String.contains?(&1, ~s("model_change")))) do
          acc |> add(%{"type" => "model_change", "provider" => pref["provider"], "modelId" => pref["id"]}) |> add(%{"type" => "thinking_level_change", "thinkingLevel" => thinking})
        else
          acc
        end
      end)

    label = %{provider: (pref && pref["provider"]) || to_string(session.meta["provider_key"] || "jcode"), model: to_string(session.meta["model"] || "jcode")}
    msgs = jcode_to_pi_messages(delta, label)
    last_a = msgs |> Enum.with_index() |> Enum.filter(fn {m, _} -> m["role"] == "assistant" end) |> List.last()

    msgs =
      case last_a do
        {m, i} when cost_delta > 1.0e-9 -> List.replace_at(msgs, i, Map.put(m, "usage", empty_usage(cost_delta)))
        _ -> msgs
      end

    carried = last_a != nil or cost_delta <= 1.0e-9
    {file, _used, parent, lines} = Enum.reduce(msgs, {file, used, parent, lines}, &add(&2, %{"type" => "message", "message" => &1}))
    File.write!(file, Enum.join(lines, "\n") <> "\n", [:append])

    next = %{"pi_file" => file, "pi_leaf" => parent || pi_leaf(file), "jcode_msgs" => length(session.messages),
      "cost" => if(carried, do: cost_now, else: num(sync["cost"]))}

    Import.write_atomic(o.identity, JSON.encode!(Map.put(Import.read_json(o.identity) || ident, "sync", next)))
    length(msgs)
  end

  defp add({file, used, parent, lines}, e) do
    id = fresh_id(used)
    line = JSON.encode!(Map.merge(e, %{"id" => id, "parentId" => parent, "timestamp" => now()}))
    {file, MapSet.put(used, id), id, lines ++ [line]}
  end

  defp fresh_id(used) do
    id = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
    if MapSet.member?(used, id), do: fresh_id(used), else: id
  end

  defp uuid4 do
    <<a::32, b::16, _::4, c::12, _::2, d::62>> = :crypto.strong_rand_bytes(16)
    <<a::32, b::16, 4::4, c::12, 2::2, d::62>> |> Base.encode16(case: :lower)
    |> then(fn <<p1::binary-8, p2::binary-4, p3::binary-4, p4::binary-4, p5::binary-12>> -> Enum.join([p1, p2, p3, p4, p5], "-") end)
  end

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()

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
      leaf = pi_leaf(pf)
      pi_cost = pi_total_cost(pf)

      {added, pending, new_leaf} =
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

      base = num(sync["cost"])
      delta = pi_cost - base

      base =
        if abs(delta) > 1.0e-9 do
          cf = Path.join(o.home, "polianka-cost.json")
          saved = Import.read_json(cf) || %{}
          by = saved["byModel"] || %{}
          saved = saved |> Map.put("total", num(saved["total"]) + delta) |> Map.put("byModel", Map.put(by, "pi/earlier", num(by["pi/earlier"]) + delta))
          Import.write_atomic(cf, JSON.encode!(saved))
          pi_cost
        else
          base
        end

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
