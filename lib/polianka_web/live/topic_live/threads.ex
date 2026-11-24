defmodule PoliankaWeb.TopicLive.Threads do
  @moduledoc """
  Threads (lines of work) of a topic, derived on read so nothing needs setting. A session's predecessor is,
  in order: the session its spawn `thread` names; its parent when that is not the manager; the earlier
  session whose name is the longest prefix of its own ("claim-card-b" follows "claim-card"); else the
  earlier session its task text names most often (names that more than 15% of the sessions mention are
  too generic to link; at least 3 always count). A thread is a predecessor chain's root and everything that follows it.
  """
  import PoliankaWeb.HomeLive.Pages, only: [g: 2]

  @doc "Display name of a session: title, else name, else a short id; never blank."
  def name(s) do
    Enum.find([g(s, :title), g(s, :name)], &(is_binary(&1) and String.trim(&1) != "")) ||
      "session " <> String.slice(to_string(g(s, :id)), -6, 6)
  end

  @doc "Predecessor id per session id (missing = starts a thread)."
  def preds(sessions, manager) do
    ss = Enum.sort_by(sessions, &(g(&1, :created_at) || ""))
    ids = MapSet.new(ss, &g(&1, :id))
    by_name = ss |> Enum.reject(&(g(&1, :id) == manager)) |> Enum.map(&{key(&1), &1}) |> Enum.reject(&(elem(&1, 0) == ""))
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
      is_binary(explicit) and explicit != "" &&
        Enum.find_value(others, fn o -> if g(o, :id) == explicit or key(o) == String.downcase(explicit), do: g(o, :id) end)

    cond do
      named ->
        named

      g(s, :parent) not in [nil, manager] and MapSet.member?(ids, g(s, :parent)) ->
        g(s, :parent)

      true ->
        prefix =
          others
          |> Enum.filter(fn o -> ko = key(o); ko != "" and (ko == k or String.starts_with?(k, ko <> "-")) end)
          |> Enum.max_by(&String.length(key(&1)), fn -> nil end)

        if prefix do
          g(prefix, :id)
        else
          t = task(s)

          others
          |> Enum.flat_map(fn o ->
            case mentions[key(o)] do
              {re, cnt} when cnt <= max(n * 0.15, 3) -> (k != key(o) and Regex.match?(re, t) && [{length(Regex.scan(re, t)), g(o, :created_at) || "", g(o, :id)}]) || []
              _ -> []
            end
          end)
          |> Enum.max(fn -> nil end)
          |> case do
            {_, _, id} -> id
            nil -> nil
          end
        end
    end
  end

  defp key(s), do: String.downcase(String.trim(to_string(g(s, :name) || "")))
  defp task(s), do: to_string(g(s, :task_excerpt) || "")

  @doc """
  Threads of a topic, last change first: `%{id, name, sessions (newest first), at, state}`. The manager is
  left out. `last` maps session id to its last change; `answer` maps session id to its latest answer line.
  """
  def build(sessions, manager, last \\ %{}, answer \\ %{}) do
    sessions = Enum.filter(sessions, &is_map/1)
    p = preds(sessions, manager)
    by_id = Map.new(sessions, &{g(&1, :id), &1})
    root = fn id -> walk(id, p, MapSet.new()) end

    sessions
    |> Enum.reject(&(g(&1, :id) == manager))
    |> Enum.group_by(&root.(g(&1, :id)))
    |> Enum.map(fn {rid, ss} ->
      at = fn s -> last[g(s, :id)] || g(s, :last_activity_at) || g(s, :created_at) || "" end
      ss = Enum.sort_by(ss, at, :desc)
      ans = Enum.find_value(ss, &answer[g(&1, :id)])
      %{id: rid, name: name(by_id[rid]), sessions: ss, at: at.(hd(ss)), answer: ans, state: state(ss)}
    end)
    |> Enum.sort_by(& &1.at, :desc)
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
