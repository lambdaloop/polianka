defmodule Polianka.Jobs.Transcript do
  @moduledoc """
  jcode sub-agent transcripts (C21, R49; TS subagents.ts pull / fold messages). A jcode session lives in
  `<jcode_home>/sessions/<sid>.json` (a `messages` snapshot) plus `<sid>.journal.jsonl` (lines carrying
  `append_messages` written after the snapshot). `messages/2` merges both (by message id, journal wins).

  `entries/1` summarizes messages for a `subagent_pull` page; `parent_messages/2` picks the parent <-> member
  traffic emitted as `subagent.message`: user text the member received (`from_parent`, system reminders skipped) and
  `swarm` tool calls carrying a message (`to_parent`).
  """

  @sid_re ~r/^[A-Za-z0-9_.-]{1,128}$/
  @text_max 2000
  @entry_text_max 8000

  @doc "Merged messages of jcode session `sid` ([] when unreadable or `sid` is not a plain id)."
  def messages(jcode_home, sid) do
    if is_binary(sid) and Regex.match?(@sid_re, sid) and not String.contains?(sid, "..") do
      base = Path.join([jcode_home, "sessions", sid])

      snap =
        with {:ok, s} <- File.read(base <> ".json"),
             {:ok, %{} = m} <- JSON.decode(s),
             do: List.wrap(m["messages"]),
             else: (_ -> [])

      journal =
        case File.read(base <> ".journal.jsonl") do
          {:ok, s} ->
            for l <- String.split(s, "\n", trim: true),
                {:ok, %{} = m} <- [JSON.decode(l)],
                x <- List.wrap(m["append_messages"]),
                do: x

          _ ->
            []
        end

      merge(snap ++ journal)
    else
      []
    end
  end

  @doc "Newest mtime (posix s) of a session's files, or nil (cheap change check)."
  def mtime(jcode_home, sid) do
    base = Path.join([jcode_home, "sessions", to_string(sid)])

    [".json", ".journal.jsonl"]
    |> Enum.flat_map(fn ext ->
      case File.stat(base <> ext, time: :posix) do
        {:ok, st} -> [{st.mtime, st.size}]
        _ -> []
      end
    end)
    |> case do
      [] -> nil
      l -> l
    end
  end

  defp merge(ms) do
    {order, by} =
      Enum.reduce(ms, {[], %{}}, fn
        %{"id" => id} = m, {o, by} -> {if(Map.has_key?(by, id), do: o, else: [id | o]), Map.put(by, id, m)}
        _, acc -> acc
      end)

    order |> Enum.reverse() |> Enum.map(&by[&1])
  end

  @doc "Transcript entries: `%{id, role, ts, text, tools}` (tool calls keep name + clipped input; results clipped)."
  def entries(messages) do
    for m <- messages, is_map(m) do
      blocks = List.wrap(m["content"])

      text =
        blocks
        |> Enum.filter(&(is_map(&1) and &1["type"] in ["text", "reasoning_trace"]))
        |> Enum.map_join("\n", &(&1["text"] || ""))

      tools =
        for b <- blocks,
            is_map(b),
            b["type"] == "tool_use",
            do: %{"name" => b["name"], "input" => clip(json(b["input"]), 2000)}

      results =
        for b <- blocks,
            is_map(b),
            b["type"] == "tool_result",
            do: %{"error" => b["is_error"] == true, "text" => clip(result_text(b["content"]), 2000)}

      %{
        "id" => m["id"],
        "role" => m["display_role"] || m["role"],
        "ts" => m["timestamp"],
        "text" => clip(text, @entry_text_max)
      }
      |> then(&if tools != [], do: Map.put(&1, "tools", tools), else: &1)
      |> then(&if results != [], do: Map.put(&1, "results", results), else: &1)
    end
  end

  @doc "Parent <-> member messages: `%{entry_id, dir, text, truncated, ts}` (see moduledoc)."
  def parent_messages(messages, opts \\ []) do
    parent = opts[:parent_name] || "parent"
    me = opts[:name] || "agent"

    Enum.flat_map(messages, fn m ->
      blocks = if is_map(m), do: List.wrap(m["content"]), else: []

      cond do
        not is_map(m) ->
          []

        m["role"] == "user" and m["display_role"] in [nil, "user"] ->
          t =
            blocks
            |> Enum.filter(&(is_map(&1) and &1["type"] == "text"))
            |> Enum.map_join("\n", &(&1["text"] || ""))
            |> String.trim()

          if t == "" or String.starts_with?(t, "<system-reminder>"),
            do: [],
            else: [msg(m["id"], "from_parent", parent, me, t, m["timestamp"])]

        m["role"] == "assistant" ->
          for {b, i} <- Enum.with_index(blocks),
              is_map(b),
              b["type"] == "tool_use",
              b["name"] == "swarm",
              t = get_in(b, ["input", "message"]),
              is_binary(t) and t != "",
              do: msg("#{m["id"]}:#{i}", "to_parent", me, parent, t, m["timestamp"])

        true ->
          []
      end
    end)
  end

  defp msg(id, dir, from, to, t, ts),
    do: %{
      "entry_id" => to_string(id),
      "dir" => dir,
      "from_name" => from,
      "to_name" => to,
      "text" => clip(t, @text_max),
      "truncated" => String.length(t) > @text_max,
      "ts" => ts
    }

  defp result_text(c) when is_binary(c), do: c

  defp result_text(c) when is_list(c),
    do: Enum.map_join(c, "\n", fn b -> if is_map(b), do: b["text"] || "", else: to_string(b) end)

  defp result_text(c), do: json(c)

  defp json(nil), do: ""

  defp json(v) do
    JSON.encode!(v)
  rescue
    _ -> inspect(v)
  end

  defp clip(s, n), do: if(String.length(s) > n, do: String.slice(s, 0, n) <> "…", else: s)
end
