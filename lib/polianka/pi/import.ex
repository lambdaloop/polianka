defmodule Polianka.Pi.Import do
  @moduledoc """
  G60 (TS ext/host/pi-import.ts): a topic started from pi, opened from jcode. Find pi's root session file for a folder and
  topic name (its `polianka.topic` + `polianka.root_session_id` custom entries), and convert pi's conversation (the active
  branch, custom messages as user text, compactions as `<summary>`) into a jcode session JSON file so a jcode manager
  starts with it. Pure file functions: no process state.
  """

  alias Polianka.Persist.Raw

  @doc "Folders pi may keep `cwd`'s session files in: $PI_CODING_AGENT_SESSION_DIR, settings' sessionDir, the default."
  def session_dirs(cwd) do
    env = System.get_env("PI_CODING_AGENT_SESSION_DIR")

    configured =
      for s <- [Path.join([cwd, ".pi", "settings.json"]), Path.join(agent_dir(), "settings.json")],
          d = (read_json(s) || %{})["sessionDir"],
          is_binary(d) and d != "",
          do: if(String.starts_with?(d, "~"), do: Path.join(System.user_home!(), String.slice(d, 1..-1//1)), else: d)

    default =
      Path.join([
        agent_dir(),
        "sessions",
        "--" <> (cwd |> String.replace(~r{^[/\\]}, "") |> String.replace(~r{[/\\:]}, "-")) <> "--"
      ])

    (if(env && env != "", do: [env], else: []) ++ configured ++ [default])
    |> Enum.map(&Path.expand/1)
    |> Enum.uniq()
  end

  defp agent_dir, do: System.get_env("PI_CODING_AGENT_DIR") || Path.join([System.user_home!(), ".pi", "agent"])

  @doc false
  def read_json(file) do
    with {:ok, b} <- File.read(file), {:ok, v} <- JSON.decode(b), do: v, else: (_ -> nil)
  end

  @doc "Parsed JSONL entries of a file (partial lines skipped); [] when unreadable."
  def read_entries(file) do
    case File.read(file) do
      {:ok, txt} ->
        for l <- String.split(txt, "\n"), String.trim(l) != "", {:ok, %{} = e} <- [JSON.decode(l)], do: e

      _ ->
        []
    end
  end

  @doc """
  pi's root session for topic `name` in `cwd`: the most recently written file whose latest `polianka.topic` has that name,
  as `%{entry: topic_map_with_root_session_id, file: path, mtime: seconds}`, or nil.
  """
  def find_topic(cwd, name, max_bytes \\ 256 * 1024 * 1024) do
    cwd = Path.expand(cwd)

    for dir <- session_dirs(cwd),
        {:ok, names} <- [File.ls(dir)],
        n <- names,
        String.ends_with?(n, ".jsonl"),
        file = Path.join(dir, n),
        {:ok, %File.Stat{size: size, mtime: mtime}} <- [File.stat(file, time: :posix)],
        size <= max_bytes,
        hit = topic_of(file, cwd, name),
        hit != nil do
      %{entry: hit, file: file, mtime: mtime}
    end
    |> Enum.max_by(& &1.mtime, fn -> nil end)
  end

  defp topic_of(file, cwd, name) do
    with {:ok, txt} <- File.read(file), true <- String.contains?(txt, ~s("polianka.topic")) do
      {header, topic, root} =
        txt
        |> String.split("\n")
        |> Enum.reduce({nil, nil, nil}, fn line, {h, t, r} ->
          h = if(h == nil and String.contains?(line, ~s("type":"session")), do: decode(line) || h, else: h)

          if String.contains?(line, ~s("polianka.topic")) or String.contains?(line, ~s("polianka.root_session_id")) do
            case decode(line) do
              %{"type" => "custom", "customType" => "polianka.topic", "data" => %{"topic_id" => tid} = d}
              when tid not in [nil, ""] ->
                {h, d, r}

              %{"type" => "custom", "customType" => "polianka.root_session_id", "data" => %{"session_id" => sid}}
              when sid not in [nil, ""] ->
                {h, t, sid}

              _ ->
                {h, t, r}
            end
          else
            {h, t, r}
          end
        end)

      hcwd = is_map(header) && header["cwd"]
      root = (topic && topic["root_session_id"]) || root

      cond do
        topic == nil or topic["name"] != name -> nil
        is_binary(hcwd) and Path.expand(hcwd) != cwd -> nil
        root in [nil, ""] -> nil
        true -> Map.put(topic, "root_session_id", root)
      end
    else
      _ -> nil
    end
  end

  defp decode(line) do
    case JSON.decode(line) do
      {:ok, %{} = v} -> v
      _ -> nil
    end
  end

  @doc "pi's model context for a session file: the active branch's messages, custom messages as user text, compactions as summaries."
  def context_messages(file) do
    entries = read_entries(file)
    by_id = for %{"id" => id} = e <- entries, into: %{}, do: {id, e}

    entries
    |> List.last()
    |> Stream.unfold(fn
      nil -> nil
      e -> {e, e["parentId"] && Map.get(by_id, e["parentId"])}
    end)
    |> Enum.reverse()
    |> Enum.flat_map(fn
      %{"type" => "message", "message" => %{"role" => r} = m} when r in ["user", "assistant", "toolResult"] ->
        [m]

      # same as the delta sync: a shell run becomes user text unless pi keeps it out of its context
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

      %{"type" => "compaction", "summary" => s} when is_binary(s) and s != "" ->
        [%{"role" => "user", "content" => [%{"type" => "text", "text" => "<summary>\n#{s}\n</summary>"}]}]

      _ ->
        []
    end)
  end

  @doc """
  pi messages (user / assistant / toolResult) → jcode StoredMessages. Thinking becomes a history-only reasoning trace; a
  tool call keeps id, name and arguments; a result whose call is gone becomes text; a call without a result gets an error one.
  """
  def to_jcode_messages(messages) do
    {out, _calls} = Enum.reduce(messages, {[], MapSet.new()}, &convert/2)
    out = Enum.reverse(out)
    answered = for m <- out, %{"type" => "tool_result", "tool_use_id" => id} <- m["content"], into: MapSet.new(), do: id

    Enum.flat_map(out, fn m ->
      missing =
        if m["role"] == "assistant",
          do: for(%{"type" => "tool_use", "id" => id} <- m["content"], not MapSet.member?(answered, id), do: id),
          else: []

      [
        m
        | for(
            id <- missing,
            do: %{
              "id" => msg_id(),
              "role" => "user",
              "content" => [
                %{
                  "type" => "tool_result",
                  "tool_use_id" => id,
                  "content" => "(no result: the pi manager stopped before this tool finished)",
                  "is_error" => true
                }
              ]
            }
          )
      ]
    end)
  end

  defp convert(%{"role" => "user"} = m, {out, calls}), do: {user_message(out, m), calls}
  defp convert(%{"role" => "assistant"} = m, {out, calls}), do: assistant_message(out, calls, m)
  defp convert(%{"role" => "toolResult"} = m, {out, calls}), do: {tool_result_message(out, calls, m), calls}
  defp convert(_, acc), do: acc

  defp user_message(out, m) do
    blocks =
      case m["content"] do
        s when is_binary(s) -> [%{"type" => "text", "text" => s}]
        l when is_list(l) -> Enum.flat_map(l, &user_block/1)
        _ -> []
      end
      |> Enum.reject(&(&1["type"] == "text" and &1["text"] in [nil, ""]))

    push(out, "user", blocks, m["timestamp"])
  end

  defp assistant_message(out, calls, m) do
    {blocks, calls} =
      Enum.reduce(List.wrap(m["content"]), {[], calls}, fn
        %{"type" => "text", "text" => t}, {bs, c} when is_binary(t) and t != "" ->
          {[%{"type" => "text", "text" => t} | bs], c}

        %{"type" => "thinking", "thinking" => t}, {bs, c} when is_binary(t) and t != "" ->
          {[%{"type" => "reasoning_trace", "text" => t} | bs], c}

        %{"type" => "toolCall"} = b, {bs, c} ->
          tid = tool_id(b["id"])

          {[
             %{"type" => "tool_use", "id" => tid, "name" => to_string(b["name"]), "input" => b["arguments"] || %{}} | bs
           ], MapSet.put(c, tid)}

        _, acc ->
          acc
      end)

    {push(out, "assistant", Enum.reverse(blocks), m["timestamp"]), calls}
  end

  defp tool_result_message(out, calls, m) do
    tid = tool_id(m["toolCallId"])
    text = text_of(m["content"])

    if MapSet.member?(calls, tid) do
      res = %{"type" => "tool_result", "tool_use_id" => tid, "content" => text}
      res = if m["isError"], do: Map.put(res, "is_error", true), else: res

      imgs =
        for %{"type" => "image"} = b <- List.wrap(m["content"]),
            do: %{"type" => "image", "media_type" => b["mimeType"], "data" => b["data"]}

      push(out, "user", [res | imgs], m["timestamp"])
    else
      push(
        out,
        "user",
        [%{"type" => "text", "text" => "[tool result #{m["toolName"] || ""}]\n#{text}"}],
        m["timestamp"]
      )
    end
  end

  defp user_block(%{"type" => "text", "text" => t}), do: [%{"type" => "text", "text" => t}]

  defp user_block(%{"type" => "image"} = b),
    do: [%{"type" => "image", "media_type" => b["mimeType"], "data" => b["data"]}]

  defp user_block(_), do: []

  defp push(out, _role, [], _ts), do: out

  defp push(out, role, content, ts) do
    m = %{"id" => msg_id(), "role" => role, "content" => content}
    [if(t = iso(ts), do: Map.put(m, "timestamp", t), else: m) | out]
  end

  defp msg_id do
    "message_#{System.system_time(:millisecond)}_#{System.unique_integer([:positive, :monotonic]) |> Integer.to_string() |> String.pad_leading(6, "0")}#{hex(4)}"
  end

  defp hex(n), do: :crypto.strong_rand_bytes(n) |> Base.encode16(case: :lower)

  @doc false
  def tool_id(id) do
    case id |> to_string_safe() |> String.replace(~r/[^a-zA-Z0-9_-]/, "_") |> String.slice(0, 64) do
      "" -> "toolu_" <> hex(6)
      s -> s
    end
  end

  defp to_string_safe(nil), do: ""
  defp to_string_safe(v), do: to_string(v)

  defp iso(t) when is_integer(t), do: t |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
  defp iso(t) when is_float(t), do: iso(trunc(t))

  defp iso(t) when is_binary(t) do
    case DateTime.from_iso8601(t) do
      {:ok, d, _} -> DateTime.to_iso8601(d)
      _ -> nil
    end
  end

  defp iso(_), do: nil

  @doc false
  def text_of(c) when is_binary(c), do: c

  def text_of(c) when is_list(c) do
    c
    |> Enum.map(fn
      %{"type" => "text", "text" => t} -> t
      %{"type" => "image"} = b -> "[image #{b["mimeType"] || ""}]"
      _ -> ""
    end)
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n")
  end

  def text_of(_), do: ""

  @doc "A new jcode session id in jcode's shape."
  def new_session_id, do: "session_pi_#{System.system_time(:millisecond)}_#{hex(8)}"

  @doc "Write `<home>/sessions/<sid>.json` seeded with pi's conversation from `pi_topic.file`. Returns the message count."
  def seed_session(home, sid, %{file: file}, cwd, name) do
    messages = file |> context_messages() |> to_jcode_messages()
    now = DateTime.utc_now() |> DateTime.to_iso8601()

    session = %{
      "id" => sid,
      "parent_id" => nil,
      "title" => name,
      "custom_title" => name,
      "created_at" => now,
      "updated_at" => now,
      "messages" => messages,
      "working_dir" => cwd,
      "saved" => true,
      "save_label" => name,
      "status" => "Active"
    }

    write_atomic(Path.join([home, "sessions", "#{sid}.json"]), JSON.encode!(session))
    length(messages)
  end

  @doc false
  def write_atomic(file, data) do
    File.mkdir_p!(Path.dirname(file))
    tmp = file <> ".tmp"
    Raw.write!(:secret, tmp, data)
    File.chmod!(tmp, 0o600)
    Raw.rename!(:secret, tmp, file)
  end
end
