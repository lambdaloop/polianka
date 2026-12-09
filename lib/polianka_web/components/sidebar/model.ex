defmodule PoliankaWeb.Sidebar.Model do
  @moduledoc """
  Pure sidebar model: session rows, topic tree, state words, money and the Active box rows.
  """
  alias PoliankaWeb.Components.Data
  alias PoliankaWeb.HomeLive.Pages

  @running ~w(working waiting_watch starting)
  @live_st ~w(running starting working waiting_ask needs_you)
  @no_root_ms 600_000

  def sessions(tid) do
    case Pages.read(:topic, [tid, [slim: true]]) do
      {:ok, %{sessions: ss0} = m} ->
        ss = Enum.filter(ss0, &(Data.g(&1, :archived_at) in [nil, ""]))
        offline = topic_offline?(tid, m[:topic])

        # watches + sub-agents + swarm workers + bg tasks (TS jobs.badge)
        ws =
          case Pages.read(:watches, [tid]) do
            {:ok, l} when is_list(l) -> l
            _ -> []
          end

        jobs = PoliankaWeb.Read.Jobs.badges(ss0, not offline, ws, PoliankaWeb.Read.Jobs.live_subagents(tid))
        reps = reported(tid)

        {m[:manager], Enum.map(ss, &session_row(&1, jobs, reps, offline))}

      _ ->
        {nil, []}
    end
  end

  defp session_row(s, jobs, reps, offline) do
    id = Data.g(s, :id)
    jb = Map.get(jobs, to_string(id))
    stamps = Map.get(reps, to_string(id))

    Map.merge(s, %{
      "_jobs" => (jb && jb.n) || 0,
      "_jb" => jb,
      "_offline" => offline,
      "_report" => stamps != nil,
      "_rev" =>
        Enum.find_value(stamps || [], fn
          {:revn, n} -> n
          _ -> nil
        end),
      "_unread" =>
        PoliankaWeb.Unread.state(
          id,
          Data.g(s, :last_turn_at),
          str(Data.g(s, :status)) in @running,
          stamps || []
        )
    })
  end

  @doc """
  Whether a topic's sessions show as paused. A running topic server is the truth (a
  connected root or an up native edge); the projection's `online` column can be a stale
  quit replayed after the newer hello (TS a8a3413), so it is only used when no topic
  server runs.
  """
  def topic_offline?(tid, row) do
    case live_online(tid) do
      nil -> Data.g(row || %{}, :online) in [0, false]
      online -> not online
    end
  end

  defp live_online(tid) do
    case Polianka.Topic.whereis(tid) do
      pid when is_pid(pid) ->
        try do
          case GenServer.call(pid, :info, 25) do
            {:ok, %{online: o}} -> o
            {:ok, %{connected: c}} -> c
            _ -> nil
          end
        catch
          :exit, _ -> nil
        end

      _ ->
        nil
    end
  end

  # Sessions with output (TS outputs.reportable): `%{nid => [{:item | :rev, iso}]}` for a report, result, post,
  # ask or intent. The stamps are the report changes `PoliankaWeb.Unread` compares with the last visit.
  defp reported(tid) do
    for {tb, key, kind, at} <- [
          {"reports", :session, :rev, :updated_at},
          {"results", :node, :item, :created_at},
          {"posts", :node, :item, :created_at},
          {"asks", :node, nil, nil},
          {"intents", :node, nil, nil}
        ],
        {:ok, l} when is_list(l) <- [report_rows(tid, tb)],
        r <- l,
        counts?(tb, r),
        v = Data.g(r, key) || Data.g(r, :session),
        reduce: %{} do
      acc ->
        stamp =
          cond do
            tb == "reports" ->
              [{:rev, str(Data.g(r, at))}, {:revn, Data.g(r, :rev)}]

            kind ->
              [{kind, str(Data.g(r, at))}]

            true ->
              []
          end

        Map.update(acc, to_string(v), stamp, &(stamp ++ &1))
    end
  end

  # a result's own post and an ask the manager answers are no output of the session for Lili
  defp counts?("posts", r), do: Data.g(r, :result_id) in [nil, ""]
  defp counts?("asks", r), do: not Polianka.Projection.Inbox.manager_routed?(r)
  defp counts?(_, _), do: true

  defp str(nil), do: ""
  defp str(v) when is_binary(v), do: v
  defp str(v), do: to_string(v)

  @doc "A row is live (shows working) while its turn runs, a job it waits on runs, or it is starting up."
  def live?(s) do
    st = disp(s)

    st not in ["complete"] and
      (st in @running or jobs(s) > 0 or str(Data.g(s, :status)) in @running)
  end

  @doc "Display status of a session row (TS display_status)."
  def disp(s) do
    st =
      case str(Data.g(s, :status)) do
        "waiting_ask" -> "needs_you"
        "" -> "idle"
        st -> st
      end

    if Data.g(s, :_offline) == true and st not in ~w(stopped complete), do: "paused", else: st
  end

  defp jobs(s), do: Data.g(s, :_jobs) || 0

  # nil | :report | :ended (PoliankaWeb.Unread): report changed, or a turn ended, since it was last opened
  defp unread_kind(s), do: (Data.g(s, :_unread) || %{})[:kind]

  @doc """
  The one state word on a session row, most urgent first: `{class, label}` for
  ask (waiting on you) > report (new/changed report) > ended (turn ended, not looked at) >
  failed > working > done > paused > idle.
  """
  def state_word(n) do
    cond do
      # a ✔ session is finished: no ask, report or ended mark, never in the Active box
      Map.get(n, :done) == true -> {"done", "done"}
      n.status == "needs_you" -> {"ask", "ask"}
      Map.get(n, :unread) == :report -> {"report", "report"}
      Map.get(n, :unread) == :ended -> {"ended", "ended"}
      n.status == "errored" -> {"failed", "failed"}
      n.live -> {"working", "working"}
      n.done -> {"done", "done"}
      n.status == "paused" -> {"idle", "paused"}
      true -> {"idle", "idle"}
    end
  end

  # ------------------------------------------------------------------ dots, filters

  @day_us 86_400_000_000
  @recent_n 5

  @doc """
  The status dot at a row's right edge: `:move` (needs you, filled orange), `:stuck` (red ring),
  `:rest` (hollow ring) or nil (working, finished, paused or not known: no dot, never a wrong one).
  """
  def dot_kind(%{done: true}), do: nil
  def dot_kind(%{status: "needs_you"}), do: :move
  def dot_kind(%{status: "errored"}), do: :stuck
  def dot_kind(%{live: true}), do: nil
  def dot_kind(%{status: st}) when st in ["idle", "stopped"], do: :rest
  def dot_kind(_), do: nil

  @doc """
  The colour of a row's left dot: `:done` (green), `:ask` (amber, waiting on you), `:errored` (red),
  `:working` (blue) or `:idle` (grey). The dot is drawn hollow while `has_jobs?/1`.
  """
  def left_kind(%{done: true}), do: :done
  def left_kind(%{status: "needs_you"}), do: :ask
  def left_kind(%{status: "errored"}), do: :errored
  def left_kind(%{live: true}), do: :working
  def left_kind(_), do: :idle

  @doc "An open session with running jobs: it is in the Jobs filter and its left dot is hollow."
  def has_jobs?(%{done: true}), do: false
  def has_jobs?(s), do: PoliankaWeb.Components.Jobs.of(s) != nil

  @doc "Needs you: a session that waits on you or is stuck."
  def need_you?(n), do: dot_kind(n) in [:move, :stuck]

  @doc "Open session not opened for a day or more (a session younger than a day is not unvisited)."
  def unvisited?(%{done: true}, _now), do: false

  def unvisited?(n, now_us) do
    seen = max(Map.get(n, :opened) || 0, PoliankaWeb.Unread.us(Map.get(n, :created)))
    seen > 0 and now_us - seen >= @day_us
  end

  @doc "Ids of the last #{@recent_n} opened open sessions, most recent first."
  def recent_ids(side) do
    side
    |> Enum.flat_map(&flatten(&1.kids))
    |> Enum.reject(&(&1.done or (Map.get(&1, :opened) || 0) <= 0))
    |> Enum.sort_by(&(-&1.opened))
    |> Enum.take(@recent_n)
    |> Enum.map(&to_string(&1.id))
  end

  @doc """
  What the filter pills, the Watching box and the running-jobs panel need, from the model and the prefs:
  `%{recent: MapSet, star: n, need: n, old: n, jobs: n, running: [%{s, topic, jb}], recent_n: n}`.
  `running` lists the open sessions with running jobs; `jobs` is its length.
  """
  def side_view(side, prefs, now_us \\ System.os_time(:microsecond)) do
    rows = for t <- side, s <- flatten(t.kids), do: {t, s}
    recent = recent_ids(side)
    star = MapSet.new(prefs.starred)

    open = Enum.reject(rows, fn {_, s} -> s.done end)
    running = for {t, s} <- open, has_jobs?(s), do: %{s: s, topic: t, jb: PoliankaWeb.Components.Jobs.of(s)}

    %{
      recent: MapSet.new(recent),
      star: Enum.count(rows, fn {_, s} -> MapSet.member?(star, to_string(s.id)) end),
      # a manager that waits on you counts too: its row is the topic row
      need:
        Enum.count(open, fn {_, s} -> need_you?(s) end) +
          Enum.count(side, &(&1.status in ["needs_you", "errored"])),
      old: Enum.count(open, fn {_, s} -> unvisited?(s, now_us) end),
      jobs: length(running),
      running: running,
      recent_n: length(recent)
    }
  end

  @doc "Whole days apart: the day label of a completed session (`\"Nov 26\"`), from its last activity."
  def day_label(%{at: at, created: created}) do
    case DateTime.from_iso8601(to_string(at || created || "")) do
      {:ok, d, _} -> Calendar.strftime(d, "%b %-d")
      _ -> "Earlier"
    end
  end

  def day_label(n), do: day_label(Map.merge(%{at: nil, created: nil}, n))

  @doc """
  The sessions the Active box lists, across every topic: `%{s, topic, cls}` with `cls` one of
  ask > report/ended (unseen) > working, in that order (stable inside a class).
  """
  def active_rows(side) do
    rank = %{"ask" => 0, "report" => 1, "ended" => 1, "working" => 2}

    for t <- side,
        s <- flatten(t.kids),
        not Map.get(s, :done, false),
        {cls, _} = state_word(s),
        Map.has_key?(rank, cls) do
      %{s: s, topic: t.name, cls: cls}
    end
    |> Enum.sort_by(&Map.fetch!(rank, &1.cls))
  end

  @doc "Counts for the Active box header: `{ask, unseen, working}` (each session counted once)."
  def active_counts(rows) do
    f = Enum.frequencies_by(rows, & &1.cls)
    {Map.get(f, "ask", 0), Map.get(f, "report", 0) + Map.get(f, "ended", 0), Map.get(f, "working", 0)}
  end

  @doc "The grey second line of an Active box row."
  def sub_line(%{s: s, cls: cls}) do
    case cls do
      "ask" -> "waiting on you"
      "report" -> "report#{if s[:rep_rev], do: " v#{s.rep_rev}"} · #{max(s[:rep_new] || 0, 1)} new"
      "ended" -> "turn ended #{ago_phrase(s[:turn_at])}"
      _ -> s[:now] || "working"
    end
  end

  defp ago_phrase(ts) do
    case Pages.ago(ts) do
      "" -> "recently"
      "now" -> "just now"
      a -> a <> " ago"
    end
  end

  def model_topic(t, mgr, ss) do
    tid = Data.g(t, :id)
    mrow = Enum.find(ss, &(Data.g(&1, :id) == mgr))
    rest = Enum.reject(ss, &(Data.g(&1, :id) == mgr))
    by_parent = group_by_parent(rest)
    kids = build(by_parent, :top, 2)
    mgr_n = mrow && node(mrow, by_parent, 1, nil)

    t
    |> topic_head(mgr, mrow)
    |> Map.merge(topic_counts(kids, mrow, mgr_n, by_parent))
    |> Map.merge(%{
      kids: kids,
      newest: newest_created([mrow | rest]),
      rel_stale: rel_stale(t, rest, DateTime.utc_now(), not topic_offline?(tid, t))
    })
  end

  defp group_by_parent(rest) do
    ids = MapSet.new(rest, &Data.g(&1, :id))

    Enum.group_by(rest, fn s ->
      p = Data.g(s, :parent)
      if p && MapSet.member?(ids, p), do: p, else: :top
    end)
  end

  defp newest_created(rows) do
    rows
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&str(Data.g(&1, :created_at)))
    |> Enum.max(fn -> "" end)
  end

  defp topic_head(t, mgr, mrow) do
    tid = Data.g(t, :id)

    %{
      id: tid,
      key: "t:#{tid}",
      kind: "topic",
      name: Data.g(t, :title) || Data.g(t, :slug) || tid,
      href: "/t/#{tid}",
      alt: mgr && "/n/#{mgr}",
      manager: mgr,
      status: (mrow && disp(mrow)) || "idle",
      online: Data.g(t, :online),
      attention: Data.g(t, :attention),
      cost: Data.g(t, :cost_usd),
      at: (mrow && at(mrow)) || Data.g(t, :updated_at),
      level: 1
    }
  end

  defp topic_counts(kids, mrow, mgr_n, by_parent) do
    all = flatten(kids)
    cnt = fn f -> Enum.count(all, f) + if(mgr_n && f.(mgr_n), do: 1, else: 0) end

    %{
      n: length(all),
      n_done: Enum.count(all, & &1.done),
      need: Enum.count(all, &(&1.status == "needs_you")) + if(mrow && disp(mrow) == "needs_you", do: 1, else: 0),
      n_unseen: cnt.(&(&1.unread == :report)),
      unread: mgr_n && mgr_n.unread,
      fail: Enum.count(all, &(&1.status == "errored")),
      running: Enum.filter(all, & &1.live) ++ manager_live(mrow, by_parent),
      hot: Enum.any?(all, &(&1.live or &1.status == "needs_you"))
    }
  end

  @doc """
  B31 (TS c5159ab no_root): an offline topic whose root left for more than 10 minutes while
  non-root sessions are still marked live looks stale: `{kind, tip}` or nil. Online version skew
  ("stale"/"older") is reported by the topic page head.
  """
  def rel_stale(t, rest, now \\ DateTime.utc_now(), online \\ nil) do
    live = Enum.filter(rest, &(str(Data.g(&1, :status)) in @live_st))
    # the live topic server (connected root or an up native edge) is the truth; the projection column can lag
    online = if is_nil(online), do: Data.g(t, :online) in [1, true], else: online

    if not online and live != [] and old?(Data.g(t, :updated_at), now) do
      {"no_root", "Root offline with #{length(live)} live session(s): relaunch the topic to resume them"}
    end
  end

  defp old?(at, now) do
    case DateTime.from_iso8601(str(at)) do
      {:ok, d, _} -> DateTime.diff(now, d, :millisecond) > @no_root_ms
      _ -> false
    end
  end

  defp manager_live(nil, _), do: []

  defp manager_live(m, by_parent) do
    n = node(m, by_parent, 1, nil)
    if n.live, do: [%{n | kids: []}], else: []
  end

  defp build(by_parent, key, level) do
    by_parent
    |> Map.get(key, [])
    |> Enum.sort_by(&{disp(&1) == "complete", invert(str(Data.g(&1, :created_at)))})
    |> Enum.map(&node(&1, by_parent, level, nil))
  end

  # sort newest first inside an ascending sort_by
  defp invert(s), do: s |> String.to_charlist() |> Enum.map(&(-&1))

  defp node(s, by_parent, level, _tid) do
    id = Data.g(s, :id)
    st = disp(s)
    kids = build(by_parent, id, level + 1)
    {now, kind} = now(s, st, jobs(s))

    %{
      id: id,
      key: "s:#{id}",
      kind: "session",
      name: Data.g(s, :name) || Data.g(s, :title) || id,
      topic: Data.g(s, :topic),
      href: "/n/#{id}",
      status: st,
      done: st == "complete",
      jobs: jobs(s),
      jb: Data.g(s, :_jb),
      report:
        Data.g(s, :_report) == true and
          Data.g(s, :is_root) not in [true, 1],
      unread: unread_kind(s),
      declared_done: st != "complete" and Data.g(s, :declared_done_at) not in [nil, ""],
      rep_new: (Data.g(s, :_unread) || %{})[:n] || 0,
      rep_rev: Data.g(s, :_rev),
      turn_at: Data.g(s, :last_turn_at),
      created: Data.g(s, :created_at),
      opened: PoliankaWeb.Unread.opened(id),
      live: live?(s),
      hot: (st != "complete" and (st in @running or jobs(s) > 0 or st == "needs_you")) or Enum.any?(kids, & &1.hot),
      now: now,
      now_kind: kind,
      at: at(s),
      cost: Data.g(s, :rollup_cost) || Data.g(s, :cost_usd),
      kids: kids,
      level: level
    }
  end

  # the row says which model runs (or will run): the served/planned one, else jcode's default, never "?"
  @doc false
  def model_tag(s) do
    m =
      case blank(Data.g(s, :model)) do
        nil -> "default model"
        m -> m |> to_string() |> String.split("/") |> List.last()
      end

    case blank(Data.g(s, :thinking)) do
      nil -> m
      t -> "#{m} · #{t}"
    end
  end

  @doc "An allowed access change waits for the session's sandbox relaunch (projection: sandbox.access_pending)."
  def access_pending?(s) do
    case Data.g(s, :sandbox) do
      %{} = m -> m["access_pending"] == true or m[:access_pending] == true
      b when is_binary(b) and b != "" -> match?({:ok, %{"access_pending" => true}}, JSON.decode(b))
      _ -> false
    end
  end

  defp at(s),
    do:
      Data.g(s, :last_activity_at) || Data.g(s, :updated_at) ||
        Data.g(s, :created_at)

  @doc false
  def now(s, st, jobs) do
    d = blank(Data.g(s, :status_detail))
    raw = str(Data.g(s, :status))

    cond do
      label = held_label(s, d, st) ->
        {label, "wait"}

      st == "needs_you" ->
        {"waiting on you", "wait"}

      st == "errored" ->
        {Enum.join(Enum.reject(["failed", d], &is_nil/1), " · "), "fail"}

      raw == "starting" ->
        {"working", "live"}

      raw == "working" ->
        {d || "working", "live"}

      raw == "waiting_watch" or jobs > 0 ->
        {d || "waiting on a job", "live"}

      true ->
        {one_line(Data.g(s, :last_update)) || blank(Data.g(s, :outcome)) ||
           d, "take"}
    end
  end

  # what a session is held on: its access request, or its own approval card waiting on the manager
  defp held_label(s, d, st) do
    cond do
      access_pending?(s) -> "access pending"
      d == "waiting on manager" and st not in ["needs_you", "errored", "complete"] -> d
      true -> nil
    end
  end

  defp one_line(v) when is_binary(v) and v != "" do
    l = v |> String.split("\n", parts: 2) |> hd() |> String.trim()
    if String.length(l) > 160, do: String.slice(l, 0, 159) <> "…", else: blank(l)
  end

  defp one_line(_), do: nil

  defp blank(v) when v in [nil, ""], do: nil
  defp blank(v) when is_binary(v), do: v |> String.split("\n") |> hd() |> String.slice(0, 160)
  defp blank(v), do: to_string(v)

  def flatten(nodes), do: Enum.flat_map(nodes, &[&1 | flatten(&1.kids)])

  @doc "Money like TS: '' / '<$0.01' / '$0.42' / '$4.1' / '$123'."
  def money(v) when is_number(v) and v > 0 do
    cond do
      v < 0.01 -> "<$0.01"
      v < 1 -> "$" <> :erlang.float_to_binary(v / 1, decimals: 2)
      v < 100 -> "$" <> :erlang.float_to_binary(v / 1, decimals: 1)
      true -> "$#{round(v)}"
    end
  end

  def money(_), do: ""

  @doc "Like money/1 but `zero` instead of '' for a missing or zero amount (the header cost button always shows something)."
  def money(v, zero) do
    case money(v) do
      "" -> zero
      s -> s
    end
  end

  # the report stamps read a few columns of five tables: the node ships only those (an old node ships whole rows)
  defp report_rows(tid, tb) do
    case Pages.read(:table, [tid, tb, [fields: report_fields(tb)]]) do
      {:ok, l} when is_list(l) -> {:ok, l}
      {:error, why} when is_binary(why) or why == :unavailable -> Pages.read(:table, [tid, tb])
      other -> other
    end
  end

  defp report_fields("reports"), do: ~w(session rev updated_at)
  defp report_fields("asks"), do: ~w(node session route access irreversible_class id reopened gate)
  defp report_fields("posts"), do: ~w(node session created_at result_id)
  defp report_fields("results"), do: ~w(node session created_at)
  defp report_fields(_), do: ~w(node session)
end
