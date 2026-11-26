defmodule PoliankaWeb.TopicLive.Threads do
  @moduledoc """
  Threads (lines of work) of a topic, derived on read so nothing needs setting. A session's predecessor is,
  in order: the session its spawn `thread` names; its parent when that is not the manager; the earlier
  session whose name is the longest prefix of its own ("claim-card-b" follows "claim-card"); else the
  earlier session its task text names most often (names that more than 15% of the sessions mention are
  too generic to link; at least 3 always count). A chain is a predecessor chain's root and everything that follows it.

  Chains then merge into broad themes (fewer, larger threads): a chain joins the theme a session's spawn `thread`
  names when that is not a session, the topic ledger's `thread` entry that lists one of its sessions
  (`fields.sessions`), or whose `fields.match` regex matches its root's name or task. Unthemed chains stay threads.
  """
  import PoliankaWeb.Components.Data, only: [g: 2]

  @doc "Display name of a session: title, else name, else a short id; never blank."
  def name(s) do
    Enum.find([g(s, :title), g(s, :name)], &(is_binary(&1) and String.trim(&1) != "")) ||
      "session " <> String.slice(to_string(g(s, :id)), -6, 6)
  end

  @doc "Predecessor id per session id (missing = starts a thread)."
  def preds(sessions, manager) do
    ss = Enum.sort_by(sessions, &(g(&1, :created_at) || ""))
    ids = MapSet.new(ss, &g(&1, :id))

    by_name =
      ss |> Enum.reject(&(g(&1, :id) == manager)) |> Enum.map(&{key(&1), &1}) |> Enum.reject(&(elem(&1, 0) == ""))

    n = max(length(by_name), 1)

    mentions =
      for {k, _} <- by_name, String.length(k) > 5, into: %{} do
        re = Regex.compile!("(?<![\\w-])" <> Regex.escape(k) <> "(?![\\w-])", "i")
        {k, {re, Enum.count(ss, &Regex.match?(re, task(&1)))}}
      end

    {map, _} =
      Enum.reduce(ss, {%{}, []}, fn s, {acc, earlier} ->
        id = g(s, :id)
        p = if id == manager, do: nil, else: pred(s, earlier, ids, manager, mentions, n)
        {if(p, do: Map.put(acc, id, p), else: acc), [s | earlier]}
      end)

    map
  end

  defp pred(s, earlier, ids, manager, mentions, n) do
    k = key(s)
    others = Enum.reject(earlier, &(g(&1, :id) == manager))
    explicit = g(s, :thread)

    named =
      (is_binary(explicit) and explicit != "") &&
        Enum.find_value(others, fn o ->
          if g(o, :id) == explicit or key(o) == String.downcase(explicit), do: g(o, :id)
        end)

    cond do
      named ->
        named

      g(s, :parent) not in [nil, manager] and MapSet.member?(ids, g(s, :parent)) ->
        g(s, :parent)

      true ->
        by_prefix(others, k) || by_mention(s, others, k, mentions, n)
    end
  end

  defp by_prefix(others, k) do
    prefix =
      others
      |> Enum.filter(fn o ->
        ko = key(o)
        ko != "" and (ko == k or String.starts_with?(k, ko <> "-"))
      end)
      |> Enum.max_by(&String.length(key(&1)), fn -> nil end)

    prefix && g(prefix, :id)
  end

  defp by_mention(s, others, k, mentions, n) do
    t = task(s)

    others
    |> Enum.flat_map(fn o ->
      case mentions[key(o)] do
        {re, cnt} when cnt <= max(n * 0.15, 3) ->
          ((k != key(o) and Regex.match?(re, t)) && [{length(Regex.scan(re, t)), g(o, :created_at) || "", g(o, :id)}]) ||
            []

        _ ->
          []
      end
    end)
    |> Enum.max(fn -> nil end)
    |> case do
      {_, _, id} -> id
      nil -> nil
    end
  end

  defp key(s), do: String.downcase(String.trim(to_string(g(s, :name) || "")))
  defp task(s), do: to_string(g(s, :task_excerpt) || "")

  @doc """
  Threads of a topic, last change first: `%{id, name, sessions (newest first), at, state}`. The manager is
  left out. `last` maps session id to its last change; `answer` maps session id to its latest answer line.
  """
  def build(sessions, manager, last \\ %{}, answer \\ %{}, themes \\ []) do
    sessions = Enum.filter(sessions, &is_map/1)
    p = preds(sessions, manager)
    by_id = Map.new(sessions, &{g(&1, :id), &1})
    root = fn id -> walk(id, p, MapSet.new()) end
    keys = MapSet.new(sessions, &key/1)
    at = fn s -> last[g(s, :id)] || g(s, :last_activity_at) || g(s, :created_at) || "" end

    sessions
    |> Enum.reject(&(g(&1, :id) == manager))
    |> Enum.group_by(&root.(g(&1, :id)))
    |> Enum.group_by(fn {rid, ss} -> theme_of(by_id[rid], ss, themes, keys) || {:chain, rid} end)
    |> Enum.map(fn {k, chains} ->
      ss = chains |> Enum.flat_map(&elem(&1, 1)) |> Enum.sort_by(at, :desc)
      ans = Enum.find_value(ss, &answer[g(&1, :id)])

      {id, nm} =
        case k do
          {:chain, rid} -> {rid, name(by_id[rid])}
          t -> {"theme:" <> t, t}
        end

      %{
        id: id,
        name: nm,
        theme: not match?({:chain, _}, k),
        sessions: ss,
        link: g(hd(ss), :id),
        at: at.(hd(ss)),
        answer: ans,
        state: state(ss)
      }
    end)
    |> Enum.sort_by(& &1.at, :desc)
  end

  @doc """
  Themes from topic ledger `thread` entries: `%{name, ids, match}` (name from `fields.name` or the text;
  ids from `fields.sessions`; `fields.match` a case-insensitive regex). Retired or superseded entries drop out.
  """
  def themes(ledger) do
    for e <- ledger,
        is_map(e),
        e["type"] == "thread",
        e["status"] in [nil, "active", "confirmed"],
        f = fields(e["fields"]),
        nm = to_string(f["name"] || e["text"] || "") |> String.trim(),
        nm != "" do
      re =
        with m when is_binary(m) and m != "" <- f["match"], {:ok, r} <- Regex.compile(m, "i"), do: r, else: (_ -> nil)

      %{name: nm, ids: MapSet.new(List.wrap(f["sessions"])), match: re}
    end
  end

  defp fields(f) when is_map(f), do: f

  defp fields(f) when is_binary(f),
    do:
      (case JSON.decode(f) do
         {:ok, m} when is_map(m) -> m
         _ -> %{}
       end)

  defp fields(_), do: %{}

  defp theme_of(root, ss, themes, keys) do
    label =
      Enum.find_value(ss, fn s ->
        t = g(s, :thread)

        if is_binary(t) and String.trim(t) != "" and not MapSet.member?(keys, String.downcase(String.trim(t))) and
             not String.starts_with?(t, "s_"),
           do: String.trim(t)
      end)

    named = label && Enum.find_value(themes, &(String.downcase(&1.name) == String.downcase(label) && &1.name))
    listed = Enum.find_value(themes, fn t -> Enum.any?(ss, &MapSet.member?(t.ids, g(&1, :id))) && t.name end)
    txt = if root, do: name(root) <> " " <> task(root), else: ""
    matched = Enum.find_value(themes, &(&1.match && Regex.match?(&1.match, txt) && &1.name))
    named || listed || label || matched
  end

  defp walk(id, p, seen) do
    case p[id] do
      nil -> id
      nx -> if MapSet.member?(seen, nx), do: id, else: walk(nx, p, MapSet.put(seen, id))
    end
  end

  @doc ":waiting | :running | :quiet: a thread moves while any session runs or waits on Lili."
  def state(ss) do
    words = Enum.map(ss, &PoliankaWeb.TopicLive.state_word(g(&1, :status)))

    cond do
      "Waiting on you" in words -> :waiting
      "Running" in words -> :running
      true -> :quiet
    end
  end
end
