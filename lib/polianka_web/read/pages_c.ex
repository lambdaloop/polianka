defmodule PoliankaWeb.Read.PagesC do
  @moduledoc """
  Reads for the pages-C lane: sub-agents page (row 28), admin page (row 34), prompt versions (row 37) and the
  "while you were away" digest (row 56, TS hub digest.py: deterministic, no LLM).

  Topic data goes through `PoliankaWeb.HomeLive.Pages.read/2` (swappable `:test_web_read`); raw events come from the
  event store via `events/3`, swappable with `config :polianka, :test_pages_c_events, fun/3` in tests.
  """
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias PoliankaWeb.HomeLive.Pages
  alias PoliankaWeb.Read.Jobs

  # ------------------------------------------------------------------ sub-agents (row 28)

  @doc "Decorated sub-agent / bg-task / swarm rows of topic `tid`, live first then newest, each with `node_name`."
  def subagents(tid, now \\ nil) do
    with {:ok, %{} = m} <- Pages.read(:topic, [tid, [slim: true]]) do
      online = Jobs.online?(m[:topic] || m["topic"])
      names = Map.new(m[:sessions] || m["sessions"] || [], &{g(&1, :id), g(&1, :title) || g(&1, :name)})
      rows = Jobs.subagents(tid) |> Enum.reject(&(g(&1, :deleted) in [1, true]))
      {:ok, %{topic: m, rows: sort_subs(Enum.map(rows, &decorate(&1, online, names, now)))}}
    end
  end

  defp decorate(r, online, names, now) do
    r = if now, do: Jobs.sub(r, online, now), else: Jobs.sub(r, online)
    Map.put(r, "node_name", names[g(r, :node)] || g(r, :node))
  end

  @doc "Live rows first, then by last activity / start, newest first."
  def sort_subs(rows) do
    Enum.sort_by(rows, &{if(&1["live"], do: 0, else: 1), invert(g(&1, :last_activity_at) || g(&1, :started_at) || "")})
  end

  defp invert(s), do: s |> to_string() |> String.to_charlist() |> Enum.map(&(-&1))

  @doc "Counts for the page head: `%{live, done, failed, total}`."
  def sub_counts(rows) do
    %{
      live: Enum.count(rows, & &1["live"]),
      failed: Enum.count(rows, &(g(&1, :status) in ["failed", "error"])),
      total: length(rows)
    }
  end

  # ------------------------------------------------------------------ prompt versions (row 37: prompts kept)

  @doc """
  Prompt versions across topics, grouped by the sessions' `prompt.template_hash` (TS prompt_versions):
  `[%{hash, label, layers, sessions: [row], first_seen, last_seen}]`, most recently used first.
  """
  def prompts do
    with {:ok, topics} <- Pages.read(:topics, []) do
      sessions =
        Enum.flat_map(topics, fn t ->
          case Pages.read(:topic, [g(t, :id)]) do
            {:ok, %{} = m} -> m[:sessions] || m["sessions"] || []
            _ -> []
          end
        end)

      {:ok, prompt_versions(sessions)}
    end
  end

  @doc "Pure: group session rows by prompt template hash."
  def prompt_versions(sessions) do
    sessions
    |> Enum.map(&{&1, prompt_of(&1)})
    |> Enum.filter(fn {_, p} -> is_binary(p["template_hash"]) end)
    |> Enum.group_by(fn {_, p} -> p["template_hash"] end)
    |> Enum.map(fn {h, l} ->
      ss = Enum.map(l, &elem(&1, 0))
      p = l |> Enum.map(&elem(&1, 1)) |> Enum.find(&is_list(&1["layers"])) || elem(hd(l), 1)
      ts = ss |> Enum.map(&(g(&1, :created_at) || g(&1, :updated_at) || "")) |> Enum.reject(&(&1 == ""))

      %{
        hash: h,
        label: p["label"] || p["record"] || short(h),
        layers: layer_list(p["layers"]),
        sessions: Enum.sort_by(ss, &to_string(g(&1, :name))),
        first_seen: Enum.min(ts, fn -> nil end),
        last_seen: Enum.max(ts, fn -> nil end)
      }
    end)
    |> Enum.sort_by(&(&1.last_seen || ""), :desc)
  end

  defp layer_list(l) when is_list(l), do: Enum.map(l, fn x -> if is_map(x), do: x, else: %{"id" => to_string(x)} end)
  defp layer_list(_), do: []

  def short(h) when is_binary(h), do: String.slice(h, 0, 12)
  def short(_), do: ""

  def prompt_of(s) do
    case g(s, :prompt) do
      %{} = p ->
        p

      b when is_binary(b) ->
        case JSON.decode(b) do
          {:ok, %{} = p} -> p
          _ -> %{}
        end

      _ ->
        %{}
    end
  end

  # ------------------------------------------------------------------ admin (row 34)

  @doc "Admin overview: workstations, pending pairings, users, store info, backup dir."
  def admin do
    %{
      hosts: ok_list(Pages.read(:workstations, [])),
      pairings: ok_list(Pages.read(:pairings_pending, [])),
      users: users(),
      store: store_info()
    }
  end

  defp ok_list({:ok, l}) when is_list(l), do: l
  defp ok_list(_), do: []

  def users do
    case Polianka.Config.get(:test_pages_c_users) do
      l when is_list(l) -> l
      _ -> Polianka.Safe.run(:pages_users, fn -> Polianka.Auth.users() |> Map.keys() |> Enum.sort() end, [])
    end
  end

  defp store_info do
    case Polianka.Config.get(:test_pages_c_store_info) do
      %{} = m ->
        m

      _ ->
        try do
          case Polianka.EventStore.info(Polianka.EventStore, 2_000) do
            %{} = m -> m
            {:ok, %{} = m} -> m
            _ -> %{}
          end
        catch
          _, _ -> %{}
        end
    end
  end

  # ------------------------------------------------------------------ digest (row 56)

  @digest_types ~w(result.created result.reviewed post.created ask.created ask.answered assumption.made
    ledger.appended watch.event watch.guard guard.decision turn.error session.spawned session.stopped
    session.handoff recovery.briefing proposal.created proposal.resolved build.gate topic.offline
    worktree.changed studio.version session.access_changed grant.changed sandbox.changed dev.committed)
  @ledger_types ~w(fact agreement policy dead_end thread)
  @no_take ~w(ask.answered proposal.resolved session.stopped topic.offline)
  @order %{"pinned" => 0, "needs_you" => 1, "results" => 2, "ledger" => 3, "posts" => 4}
  @cap 30
  @digest_events 2_000

  @doc "Seen-marker key of a reader for a topic (HubSettings)."
  def seen_key(user, tid), do: "digest_seen:#{user || "_"}:#{tid}"

  def seen(user, tid), do: PoliankaWeb.HubSettings.get(seen_key(user, tid))

  @doc "Remember that `user` has read topic `tid`'s digest up to event `rowid`."
  def mark_seen(user, tid, rowid) when is_integer(rowid),
    do: PoliankaWeb.HubSettings.put(seen_key(user, tid), rowid)

  @doc "Digest of topic `tid` since `since` (rowid; nil = the reader's marker, else the last 24 h)."
  def digest(tid, user, since \\ nil) do
    since = since || seen(user, tid)

    with {:ok, evs} <- events(tid, since, @digest_events) do
      names =
        case Pages.read(:topic, [tid, [slim: true]]) do
          {:ok, %{} = m} -> Map.new(m[:sessions] || m["sessions"] || [], &{g(&1, :id), g(&1, :title) || g(&1, :name)})
          _ -> %{}
        end

      # the newest @digest_events are read: with more unseen than that the oldest are not listed, say so
      {:ok, Map.put(build(evs, names, since), :truncated, length(evs) >= @digest_events)}
    end
  end

  @doc "Events of topic `tid` after rowid `since` (nil = received in the last 24 h), oldest first."
  def events(tid, since, limit) do
    case Polianka.Config.get(:test_pages_c_events) do
      f when is_function(f, 3) -> f.(tid, since, limit)
      _ -> store_events(tid, since, limit)
    end
  end

  defp store_events(tid, since, limit) do
    alias Polianka.EventStore.{Reader, Sql}
    cols = Enum.join(Sql.event_cols(), ", ")

    {sql, params} =
      if is_integer(since),
        do:
          {"SELECT #{cols} FROM events WHERE topic = ?1 AND rowid > ?2 ORDER BY rowid DESC LIMIT ?3",
           [tid, since, limit]},
        else:
          {"SELECT #{cols} FROM events WHERE topic = ?1 AND received_at >= ?2 ORDER BY rowid DESC LIMIT ?3",
           [tid, day_ago(), limit]}

    try do
      with {:ok, rows} <- Reader.q(Polianka.EventStore, sql, params, 5_000),
           do: {:ok, rows |> Enum.map(&Reader.decode/1) |> Enum.reverse()}
    catch
      _, e -> {:error, inspect(e)}
    end
  end

  defp day_ago, do: DateTime.utc_now() |> DateTime.add(-86_400) |> DateTime.to_iso8601()

  @doc """
  Pure digest (digest.py `digest`): `%{behavior, infra, more, max_rowid, counts, missing_takeaway, since}`.
  Lines: `%{"rowid", "node", "node_name", "kind", "text", "class", "group", "count"}`.
  """
  def build(events, names, since, cap \\ @cap) do
    init = %{
      lines: [],
      asked: %{},
      watch: %{},
      fyi: %{},
      missing: 0,
      counts: %{results: 0, key: 0, asks: 0, open: 0, watch_fail: 0}
    }

    acc = Enum.reduce(events, init, &step(&1, &2, names))
    lines = Enum.reverse(acc.lines)
    hidden = Enum.count(lines, & &1["hidden_fyi"])
    lines = Enum.reject(lines, & &1["hidden_fyi"])
    counts = %{acc.counts | open: Enum.count(lines, &(&1["group"] == "needs_you"))}

    behavior =
      lines |> Enum.reject(&(&1["class"] == "infra")) |> Enum.sort_by(&{@order[&1["group"]] || 4, -&1["rowid"]})

    infra = lines |> Enum.filter(&(&1["class"] == "infra")) |> Enum.sort_by(&(-&1["rowid"]))
    all = behavior ++ infra
    shown = Enum.take(all, cap)
    max_rowid = Enum.max([since || 0 | Enum.map(events, &(&1["rowid"] || 0))])

    %{
      since: since,
      behavior: Enum.reject(shown, &(&1["class"] == "infra")),
      infra: Enum.filter(shown, &(&1["class"] == "infra")),
      more: max(0, length(all) - cap) + hidden,
      max_rowid: max_rowid,
      counts: counts,
      missing_takeaway: acc.missing
    }
  end

  defp include?(%{"type" => t} = e) do
    p = e["payload"] || %{}

    cond do
      t not in @digest_types -> false
      t == "ledger.appended" -> p["kind"] == "entry" and (p["entry"] || %{})["type"] in @ledger_types
      t == "watch.event" -> p["kind"] in ~w(done failed stalled idle expired)
      t == "watch.guard" -> p["state"] == "tripped"
      t == "guard.decision" -> p["decision"] in ~w(blocked observed)
      true -> true
    end
  end

  defp include?(_), do: false

  defp step(e, acc, names) do
    t = e["type"]
    take = e["takeaway"]

    acc = if lid = settled_assumption(e), do: drop_assumption(acc, lid), else: acc

    cond do
      not include?(e) -> acc
      take in [nil, ""] and t not in @no_take -> %{acc | missing: acc.missing + 1}
      true -> line(e, t, acc, names)
    end
  end

  defp line(e, t, acc, names) do
    p = e["payload"] || %{}
    cls = if e["class"] == "infra" or t in ~w(turn.error topic.offline watch.guard), do: "infra", else: e["class"]

    l = %{
      "rowid" => e["rowid"] || 0,
      "node" => e["node"],
      "node_name" => names[e["node"]],
      "kind" => t,
      "text" => blank(e["takeaway"]) || t,
      "class" => cls,
      "group" => "posts",
      "id" => e["id"]
    }

    case t do
      "result.created" -> line_result(acc, l, p)
      "ask.created" -> line_ask(acc, l, p)
      "ask.answered" -> line_answered(acc, l, p)
      "watch.event" -> line_watch(acc, l, p)
      "ledger.appended" -> push(acc, %{l | "group" => "ledger"})
      "assumption.made" -> push(acc, Map.put(l, "lid", p["ledger_id"]))
      "post.created" -> line_post(acc, l, p, e["node"])
      _ -> push(acc, l)
    end
  end

  defp line_result(acc, l, p) do
    key = if (p["result"] || %{})["key"], do: 1, else: 0
    c = %{acc.counts | results: acc.counts.results + 1, key: acc.counts.key + key}
    push(%{acc | counts: c}, %{l | "group" => "results"})
  end

  defp line_ask(acc, l, p) do
    l = %{l | "group" => "needs_you"}
    acc = push(%{acc | counts: %{acc.counts | asks: acc.counts.asks + 1}}, l)
    %{acc | asked: Map.put(acc.asked, p["id"], l["rowid"])}
  end

  defp line_answered(acc, l, p) do
    ans = answer_text(p["answer"] || %{})

    case acc.asked[p["ask"]] do
      nil -> push(acc, %{l | "text" => "answered: " <> ans})
      rid -> %{acc | lines: Enum.map(acc.lines, &answered(&1, rid, ans))}
    end
  end

  defp line_watch(acc, l, p) do
    wid = p["watch"]

    acc =
      if p["kind"] == "failed", do: %{acc | counts: %{acc.counts | watch_fail: acc.counts.watch_fail + 1}}, else: acc

    prev = acc.watch[wid]
    n = if prev, do: prev["count"] + 1, else: 1
    lines = if prev, do: Enum.reject(acc.lines, &(&1["rowid"] == prev["rowid"])), else: acc.lines
    text = if n > 1, do: "#{l["text"]} (×#{n})", else: l["text"]
    l = Map.merge(l, %{"count" => n, "text" => text, "class" => "infra"})
    %{acc | lines: [l | lines], watch: Map.put(acc.watch, wid, l)}
  end

  defp line_post(acc, l, p, node) do
    if p["level"] in ["plan", "scope_change"] do
      push(acc, %{l | "group" => "pinned"})
    else
      n = Map.get(acc.fyi, node, 0) + 1
      l = if p["level"] == "fyi" and n > 2, do: Map.put(l, "hidden_fyi", true), else: l
      push(%{acc | fyi: Map.put(acc.fyi, node, n)}, l)
    end
  end

  # an assumption Lili kept (✓, status confirm), overrode (an entry superseding it) or that was reverted leaves the feed
  defp settled_assumption(%{"type" => "ledger.appended", "payload" => %{} = p}) do
    s = if is_map(p["status"]), do: p["status"], else: p

    cond do
      s["op"] in ~w(confirm revert) and is_binary(s["target"]) -> s["target"]
      p["kind"] == "entry" and is_binary((p["entry"] || %{})["supersedes"]) -> p["entry"]["supersedes"]
      true -> nil
    end
  end

  defp settled_assumption(_), do: nil

  defp drop_assumption(acc, lid),
    do: %{acc | lines: Enum.reject(acc.lines, &(&1["kind"] == "assumption.made" and &1["lid"] == lid))}

  defp push(acc, l), do: %{acc | lines: [l | acc.lines]}

  defp answered(%{"rowid" => rid} = a, rid, ans),
    do: %{a | "text" => "Asked & answered: #{a["text"]} → #{ans}", "group" => "posts"}

  defp answered(a, _, _), do: a

  defp answer_text(ans) when not is_map(ans), do: String.slice(to_string_safe(ans), 0, 60)

  defp answer_text(ans) do
    n = if is_map(ans["answers"]), do: map_size(ans["answers"]), else: 0

    if n > 0,
      do: "#{n} answers",
      else: to_string_safe(ans["option"] || String.slice(to_string_safe(ans["text"] || ""), 0, 60))
  end

  defp to_string_safe(v) when is_binary(v) or is_atom(v) or is_number(v), do: to_string(v)
  defp to_string_safe(v), do: inspect(v)

  defp blank(s) when s in [nil, ""], do: nil
  defp blank(s), do: s
end
