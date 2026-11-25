defmodule PoliankaWeb.Read do
  @moduledoc """
  Read side of the LiveView hub (docs/phase3.md, lane L3d). Every function returns
  `{:ok, value} | {:error, reason}` and is bounded by a timeout (default 2 s, `timeout:` opt):
  a slow read is `{:error, :timeout}`, never an exit in the caller.

  Data sources:
    * projection rows of a topic, from its `Polianka.Topic.Server` (`{:rows, table}`). Imported topics have
      no running server: one is started on demand under `Polianka.Topics` (`ensure_topic/2`). A start that
      takes longer than the timeout keeps going in the background; the caller gets `{:error, :timeout}`
      and the next call finds the server up.
    * transcript entries: entities of kind `"transcript_entry"` (topic = node id) in the event store.

  Shapes: projection rows are string-keyed maps exactly as the hub's SQLite rows (`row["status"]`), with
  JSON columns decoded. `topics/1` returns atom-keyed summaries (see `t:topic_summary/0`).

  Errors: `:timeout`, `:not_found` (unknown topic/node), `:errored` (topic over its restart budget),
  `{:store, term}`.
  """
  alias Polianka.Topic
  alias Polianka.EventStore.Reader

  @timeout 2_000
  @models_ttl_ms 60_000

  @type row :: %{optional(String.t()) => term}
  @type tid :: String.t()
  @type nid :: String.t()
  @type opts :: keyword
  @type result(t) :: {:ok, t} | {:error, term}

  @type topic_summary :: %{
          id: tid,
          slug: String.t() | nil,
          title: String.t() | nil,
          attention: integer,
          updated_at: String.t() | nil,
          archived: boolean,
          online: boolean,
          status: String.t() | nil,
          cost_usd: number,
          root_session: nid | nil,
          loading: boolean
        }

  @type entry :: %{
          optional(String.t()) => term
        }

  # ------------------------------------------------------------------ topics

  @doc "All topics (home page), newest activity first. Topics whose server is still starting come back with `loading: true`."
  @spec topics(opts) :: result([topic_summary])
  def topics(opts \\ []) do
    t = timeout(opts)

    with {:ok, tids} <- store_topics(t) do
      list =
        tids
        |> Task.async_stream(fn tid -> {tid, topic_row(tid, t)} end,
          timeout: t + 500,
          on_timeout: :kill_task,
          max_concurrency: 16,
          ordered: true
        )
        |> Enum.zip(tids)
        |> Enum.flat_map(fn
          {{:ok, {tid, {:ok, row}}}, _} -> [remember_summary(tid, summary(tid, row))]
          {{:ok, {_tid, {:error, :not_found}}}, _} -> []
          {{:ok, {tid, {:error, _}}}, _} -> [stale_or_loading(tid)]
          {{:exit, _}, tid} -> [stale_or_loading(tid)]
        end)
        |> Enum.sort_by(&(&1.updated_at || ""), :desc)

      {:ok, list}
    end
  end

  @doc "One topic: `%{topic: row, sessions: [session row], manager: root nid | nil}`."
  @spec topic(tid, opts) :: result(%{topic: row, sessions: [row], manager: nid | nil})
  def topic(tid, opts \\ []) do
    t = timeout(opts)

    with {:ok, row} <- topic_row(tid, t),
         {:ok, sessions} <- (if opts[:slim], do: slim_rows(tid, "sessions", t), else: rows(tid, "sessions", t)) do
      upd = last_updates(tid, t)

      sessions =
        sessions
        |> Enum.filter(&(&1["topic"] == tid))
        |> Enum.map(fn s ->
          case upd[s["id"]] do
            nil -> s
            {take, ts} -> Map.merge(s, %{"last_update" => take, "last_update_at" => ts})
          end
        end)

      Enum.each(sessions, &remember_node(&1["id"], tid))
      {:ok, %{topic: row, sessions: sessions, manager: row["root_session"]}}
    end
  end

  @doc "Just the manager (root session) id of a topic: reads the topic row only, no sessions table copy."
  @spec manager(tid, opts) :: result(%{manager: nid | nil})
  def manager(tid, opts \\ []) do
    with {:ok, row} <- topic_row(tid, timeout(opts)), do: {:ok, %{manager: row["root_session"]}}
  end

  # ------------------------------------------------------------------ nodes

  @doc "Session row of `nid` (model, thinking, status, cost_usd, mode, parent, topic, ...)."
  @spec node(nid, opts) :: result(row)
  def node(nid, opts \\ []) do
    t = timeout(opts)

    with {:ok, tid} <- topic_of(nid, t),
         {:ok, s} <- row(tid, "sessions", nid, t) do
      if is_map(s), do: {:ok, s}, else: {:error, :not_found}
    end
  end

  @doc """
  A page of the transcript of `nid`, oldest first. `before:` an ord cursor (exclusive; nil = newest page),
  `limit:` (default 100, max 500). Returns `%{entries: [entry], cursor: ord_of_oldest | nil}`; `cursor` is nil
  when there is nothing older. Entry: `%{"node", "entry_id", "ord", "ts", "kind", "role", "body"}`.
  """
  @spec transcript(nid, opts) :: result(%{entries: [entry], cursor: number | nil})
  def transcript(nid, opts \\ []) do
    t = timeout(opts)
    limit = opts |> Keyword.get(:limit, 100) |> max(1) |> min(500)
    before = Keyword.get(opts, :before)

    {sql, params} =
      if before do
        {"SELECT data FROM entities WHERE kind = 'transcript_entry' AND topic = ?1 AND json_extract(data, '$.ord') < ?2 " <>
           "ORDER BY json_extract(data, '$.ord') DESC LIMIT ?3", [nid, before, limit + 1]}
      else
        {"SELECT data FROM entities WHERE kind = 'transcript_entry' AND topic = ?1 " <>
           "ORDER BY json_extract(data, '$.ord') DESC LIMIT ?2", [nid, limit + 1]}
      end

    with {:ok, rows} <- q(sql, params, t) do
      more = length(rows) > limit
      entries = rows |> Enum.take(limit) |> Enum.map(fn [d] -> d |> JSON.decode!() |> clean_entry() end) |> Enum.reverse()
      cursor = if more and entries != [], do: hd(entries)["ord"], else: nil
      {ext_results, ext_calls} = outside_pairs(nid, entries, t)
      {:ok, %{entries: entries, cursor: cursor, ext_results: ext_results, ext_calls: ext_calls}}
    end
  end

  @pair_span 400

  @doc """
  Tool call/result pairs a page window cuts in two (parallel calls sit right before their results, so a page
  edge often lands between them): `{%{call_id => result entry}` for the page's calls whose result is stored
  after the page, `[call_id]` of the page's results whose call is stored before it`}`. The page folds a result
  into its call row by call id, so a pair stays together however the window falls (TS 809fca4).
  """
  @spec outside_pairs(nid, [entry], timeout()) :: {%{optional(String.t()) => entry}, [String.t()]}
  def outside_pairs(_nid, [], _t), do: {%{}, []}

  def outside_pairs(nid, entries, t) do
    lo = hd(entries)["ord"]
    hi = List.last(entries)["ord"]
    cid = fn e -> get_in(e, ["body", "tool", "call_id"]) end
    ids = fn k -> for e <- entries, e["kind"] == k, c = cid.(e), is_binary(c), into: MapSet.new(), do: c end
    calls = ids.("tool_call")
    results = ids.("tool_result")

    if not is_number(lo) or not is_number(hi) do
      {%{}, []}
    else
      look = fn kind, need, a, b, cmp ->
        need
        |> Enum.sort()
        |> Enum.chunk_every(200)
        |> Enum.flat_map(fn part ->
          ph = Enum.map_join(1..length(part), ",", &"?#{&1 + 4}")
          sql =
            "SELECT data FROM entities WHERE kind = 'transcript_entry' AND topic = ?1 AND json_extract(data, '$.kind') = ?2 " <>
              "AND json_extract(data, '$.ord') #{cmp_sql(cmp)} AND json_extract(data, '$.body.tool.call_id') IN (#{ph}) " <>
              "ORDER BY json_extract(data, '$.ord')"

          case q(sql, [nid, kind, a, b | part], t) do
            {:ok, rows} -> Enum.map(rows, fn [d] -> d |> JSON.decode!() |> clean_entry() end)
            _ -> []
          end
        end)
      end

      ext_res =
        look.("tool_result", MapSet.difference(calls, results), hi, hi + @pair_span, :after)
        |> Map.new(&{cid.(&1), &1})

      ext_calls = look.("tool_call", MapSet.difference(results, calls), lo - @pair_span, lo, :before) |> Enum.map(cid) |> Enum.uniq()
      {ext_res, ext_calls}
    end
  end

  defp cmp_sql(:after), do: "> ?3 AND json_extract(data, '$.ord') <= ?4"
  defp cmp_sql(:before), do: ">= ?3 AND json_extract(data, '$.ord') < ?4"

  @doc "Open asks addressed by `nid` (oldest first)."
  @spec open_asks(nid, opts) :: result([row])
  def open_asks(nid, opts \\ []) do
    t = timeout(opts)

    with {:ok, tid} <- topic_of(nid, t),
         {:ok, asks} <- rows(tid, "asks", t) do
      {:ok, asks |> Enum.filter(&(&1["status"] == "open" and (&1["node"] == nid or &1["session"] == nid))) |> by_created()}
    end
  end

  @doc """
  Commands of a session (hub rows 90/103), newest first: `Topic` query `commands`. Default: queued and sent.
  Opts: `status` (a list, `["all"]` for every status) and `ids` (command or idem keys, so a pending
  message is found in any status: an accepted one leaves the queue at once).
  """
  @spec commands(nid, opts) :: result([row])
  def commands(nid, opts \\ []) do
    t = timeout(opts)
    q = %{"node" => nid} |> put_query("status", opts[:status]) |> put_query("ids", opts[:ids])

    with {:ok, tid} <- topic_of(nid, t),
         {:ok, %{"commands" => cs}} <- safe_call(fn -> Polianka.Topic.call(tid, {:query, "commands", q}, t) end) do
      {:ok, Enum.map(cs, &Map.put(&1, "topic", tid))}
    end
  end

  @doc "Projected bubble state rows (`message_status`) of a session, optionally only for command `ids`."
  @spec message_status(nid, opts) :: result([row])
  def message_status(nid, opts \\ []) do
    t = timeout(opts)
    q = put_query(%{"node" => nid}, "ids", opts[:ids])

    with {:ok, tid} <- topic_of(nid, t),
         {:ok, %{"message_status" => rows}} <- safe_call(fn -> Polianka.Topic.call(tid, {:query, "message_status", q}, t) end) do
      {:ok, rows}
    end
  end

  defp put_query(q, _k, nil), do: q
  defp put_query(q, k, v), do: Map.put(q, k, v)

  @doc "Marks a session seen up to its topic's newest event (hub row 82); `{:ok, %{\"prev\", \"seen\"}}`."
  def mark_seen(nid, opts \\ []) do
    t = timeout(opts)
    with {:ok, tid} <- topic_of(nid, t), do: safe_call(fn -> Polianka.Topic.call(tid, {:mark_seen, nid}, t) end)
  end

  defp safe_call(f) do
    f.()
  catch
    :exit, r -> {:error, {:exit, r}}
  end

  @doc "Asks of a topic (all states, newest first). `state:` \"open\" to filter."
  @spec asks(tid, opts) :: result([row])
  def asks(tid, opts \\ []) do
    with {:ok, l} <- topic_table(tid, "asks", opts) do
      l = if s = opts[:state], do: Enum.filter(l, &(&1["status"] == s)), else: l
      {:ok, l |> by_created() |> Enum.reverse()}
    end
  end

  @doc "One ask by id within a known topic (`topic:` opt) or via its node (`node:` opt)."
  @spec ask(String.t(), opts) :: result(row)
  def ask(aid, opts) do
    t = timeout(opts)

    tid =
      case {opts[:topic], opts[:node]} do
        {tid, _} when is_binary(tid) -> {:ok, tid}
        {_, nid} when is_binary(nid) -> topic_of(nid, t)
        _ -> {:error, :not_found}
      end

    with {:ok, tid} <- tid, {:ok, asks} <- rows(tid, "asks", t) do
      find(asks, aid)
    end
  end

  @doc """
  Topic feed: posts, newest first; each gets `"kind"` ("result" | "post"), `"claim"` and its result row under `"result"`.
  `before:` created_at cursor (exclusive), `limit:` (default 50). `%{items: [post row], cursor}`.
  """
  @spec feed(tid, opts) :: result(%{items: [row], cursor: String.t() | nil})
  def feed(tid, opts \\ []) do
    t = timeout(opts)
    limit = Keyword.get(opts, :limit, 50)
    before = Keyword.get(opts, :before)

    with {:ok, posts} <- rows(tid, "posts", t), {:ok, results} <- rows(tid, "results", t) do
      by_id = Map.new(results, &{&1["id"], &1})

      items =
        posts
        |> Enum.filter(&(&1["topic"] == tid))
        |> Enum.filter(&(before == nil or (&1["created_at"] || "") < before))
        |> Enum.sort_by(&{&1["created_at"] || "", &1["event_rowid"] || 0}, :desc)

      page =
        items
        |> Enum.take(limit)
        |> Enum.map(fn p ->
          r = by_id[p["result_id"]]
          p |> Map.put("result", r) |> Map.put("kind", if(r, do: "result", else: "post")) |> Map.put("claim", r && r["claim"])
        end)
      cursor = if length(items) > limit, do: List.last(page)["created_at"], else: nil
      {:ok, %{items: page, cursor: cursor}}
    end
  end

  @doc """
  Artifacts of a topic (attachments of its posts/results), newest first:
  `[%{"name", "sha", "url" ("/blob/<sha>"), "mime", "kind", "bytes", "caption", "preview_sha", "post", "result_id", "node", "created_at"}]`.
  """
  @spec media(tid, opts) :: result([map])
  def media(tid, opts \\ []) do
    t = timeout(opts)

    with {:ok, posts} <- rows(tid, "posts", t), {:ok, atts} <- rows(tid, "attachments", t) do
      by_post = posts |> Enum.filter(&(&1["topic"] == tid)) |> Map.new(&{&1["id"], &1})

      items =
        for a <- atts, p = by_post[a["post"]], is_binary(a["blob"]) do
          meta = a["meta"] || %{}

          %{"name" => meta["name"] || a["caption"] || (a["local_path"] && Path.basename(a["local_path"])) || a["blob"],
            "sha" => a["blob"], "url" => "/blob/" <> a["blob"], "mime" => a["mime"], "kind" => a["kind"],
            "bytes" => a["bytes"], "caption" => a["caption"], "preview_sha" => a["preview_blob"], "post" => a["post"],
            "result_id" => p["result_id"], "node" => p["node"], "created_at" => p["created_at"]}
        end

      {:ok, Enum.sort_by(items, &(&1["created_at"] || ""), :desc)}
    end
  end

  @doc "Results of a topic, newest first, each with `\"node_name\"`. `status:` filter."
  @spec results(tid, opts) :: result([row])
  def results(tid, opts \\ []) do
    with {:ok, l} <- topic_table(tid, "results", opts), {:ok, ss} <- rows(tid, "sessions", timeout(opts)) do
      names = Map.new(ss, &{&1["id"], &1["name"]})
      l = if s = opts[:status], do: Enum.filter(l, &(&1["status"] == s)), else: l
      l = Enum.map(l, &Map.put(&1, "node_name", names[&1["node"]]))
      {:ok, Enum.sort_by(l, &(&1["created_at"] || ""), :desc)}
    end
  end

  @doc "Ledger entries of a topic (newest first). `status:` filter (\"active\", \"proposed\", ...)."
  @spec ledger(tid, opts) :: result([row])
  def ledger(tid, opts \\ []) do
    with {:ok, l} <- topic_table(tid, "ledger_entries", opts) do
      l = if s = opts[:status], do: Enum.filter(l, &(&1["status"] == s)), else: l
      {:ok, Enum.sort_by(l, &{&1["ts"] || "", &1["event_rowid"] || 0}, :desc)}
    end
  end

  @doc "Watches of a topic (newest first)."
  @spec watches(tid, opts) :: result([row])
  def watches(tid, opts \\ []) do
    with {:ok, l} <- topic_table(tid, "watches", opts), do: {:ok, Enum.sort_by(l, &(&1["created_at"] || ""), :desc)}
  end

  @doc """
  Report of session `nid`: `%{report: reports row | nil, title, summary (= subtitle), blocks: [report_blocks rows by pos]}`
  plus what the report page derives its feed from (TS `outputs.derive`): `node`, `sessions` (the topic's), `posts`,
  `results`, `attachments`, `asks`, `intents`, `worktrees`, `build_gates`, `revisions`, `reported` (session.reported
  payloads, newest first) and `chat` (last 6 user / assistant_text transcript entries, oldest first).
  """
  @spec report(nid, opts) :: result(map)
  def report(nid, opts \\ []) do
    t = timeout(opts)

    with {:ok, tid} <- topic_of(nid, t),
         {:ok, reps} <- rows(tid, "reports", t),
         {:ok, blocks} <- rows(tid, "report_blocks", t) do
      rep = Enum.find(reps, &(&1["session"] == nid))
      mine = fn table, key -> rep_rows(tid, table, t) |> Enum.filter(&(&1[key] == nid)) end
      posts = mine.("posts", "node")
      ids = MapSet.new(posts, & &1["id"])
      results = mine.("results", "node")
      rids = MapSet.new(results, & &1["post"])
      {:ok,
       %{
         report: rep,
         title: rep && rep["title"],
         summary: rep && rep["subtitle"],
         blocks: blocks |> Enum.filter(&(&1["session"] == nid)) |> Enum.sort_by(&(&1["pos"] || 0)),
         topic: tid,
         topic_name: rep_rows(tid, "topics", t) |> Enum.find_value(&(&1["id"] == tid && &1["name"])),
         node: (case row(tid, "sessions", nid, t) do {:ok, %{} = s} -> s; _ -> nil end),
         sessions: (case slim_rows(tid, "sessions", t) do {:ok, l} when is_list(l) -> l; _ -> [] end),
         reports: Enum.map(reps, & &1["session"]),
         posts: posts,
         results: results,
         attachments: rep_rows(tid, "attachments", t) |> Enum.filter(&(MapSet.member?(ids, &1["post"]) or MapSet.member?(rids, &1["post"]))),
         asks: rep_rows(tid, "asks", t) |> Enum.filter(&(&1["node"] == nid or &1["session"] == nid)) |> Enum.map(&slim_ask/1),
         intents: mine.("intents", "node"),
         worktrees: mine.("worktrees", "node"),
         build_gates: mine.("build_gates", "node"),
         revisions: mine.("report_revisions", "session") |> Enum.sort_by(&(&1["rev"] || 0), :desc),
         reported: reported(nid, t),
         checks: checks(nid, t),
         task: spawn_task(nid, t),
         topic_results: rep_rows(tid, "results", t),
         topic_posts: rep_rows(tid, "posts", t),
         ledger: rep_rows(tid, "ledger_entries", t) |> Enum.filter(&(&1["by_node"] == nid and &1["type"] in ~w(agreement assumption))),
         watches: rep_rows(tid, "watches", t) |> Enum.filter(&(&1["owner"] == nid)),
         chat: rep_chat(nid, t)
       }}
    end
  end

  @ask_keep ~w(id node session status takeaway answer options cancel_reason body created_at)
  @ask_body_max 1_500

  @doc false
  # the report page only reads these ask fields; the body of an answered ask is cut (it is collapsed history)
  def slim_ask(%{} = a) do
    a = Map.take(a, @ask_keep)

    if a["status"] == "answered" do
      case a["body"] do
        b when is_binary(b) and byte_size(b) > @ask_body_max -> Map.put(a, "body", String.slice(b, 0, @ask_body_max) <> "…")
        %{} = b -> Map.new(a, fn {"body", _} -> {"body", Map.new(b, fn {k, v} -> {k, cut(v)} end)}; kv -> kv end)
        _ -> a
      end
    else
      a
    end
  end

  def slim_ask(a), do: a

  defp cut(v) when is_binary(v) and byte_size(v) > @ask_body_max, do: String.slice(v, 0, @ask_body_max) <> "…"
  defp cut(v), do: v

  @doc "Topic Overview raw data (spec 2.3): sessions (with last update), results, posts, attachments, worktrees, reports, now blocks, decisions."
  def overview(tid, opts \\ []) do
    t = timeout(opts)

    with {:ok, %{sessions: ss}} <- topic(tid, opts) do
      {:ok,
       %{
         sessions: ss,
         results: rep_rows(tid, "results", t),
         posts: rep_rows(tid, "posts", t),
         attachments: rep_rows(tid, "attachments", t),
         worktrees: rep_rows(tid, "worktrees", t),
         reports: rep_rows(tid, "reports", t),
         blocks: rep_rows(tid, "report_blocks", t) |> Enum.filter(&(&1["kind"] == "now")),
         ledger: rep_rows(tid, "ledger_entries", t) |> Enum.filter(&(&1["type"] in ~w(agreement assumption))),
         themes: rep_rows(tid, "ledger_entries", t) |> Enum.filter(&(&1["type"] == "thread")),
         spawns: spawns(tid, t)
       }}
    end
  end

  # Session id -> %{"task", "thread"} from the topic's spawn events (session rows carry no task text).
  defp spawns(tid, t) do
    sql =
      "SELECT json_extract(payload, '$.session.id'), json_extract(payload, '$.spawn.task'), " <>
        "json_extract(payload, '$.spawn.thread') FROM events WHERE type = 'session.spawned' AND topic = ?1"

    case q(sql, [tid], t) do
      {:ok, rows} -> for [id, task, th] <- rows, is_binary(id), into: %{}, do: {id, %{"task" => task, "thread" => th}}
      _ -> %{}
    end
  end

  defp rep_rows(tid, table, t) do
    case rows(tid, table, t) do
      {:ok, l} when is_list(l) -> l
      _ -> []
    end
  end

  @doc """
  Test runs of a session (spec 8.7), newest first: tool results whose text a fixed parser reads as a test
  summary (pytest, cargo, ExUnit), with the command or intent of their call. `[%{"at", "cmd", "outcome", "failed"}]`.
  """
  def checks(nid, t \\ 2_000) do
    sql =
      "SELECT data FROM entities WHERE kind = 'transcript_entry' AND topic = ?1 AND json_extract(data, '$.kind') = 'tool_result' " <>
        "AND (json_extract(data, '$.body.text') LIKE '%passed%' OR json_extract(data, '$.body.text') LIKE '%failed%' " <>
        "OR json_extract(data, '$.body.text') LIKE '%failures%') ORDER BY json_extract(data, '$.ord') DESC LIMIT 300"

    with {:ok, rows} <- q(sql, [nid], t) do
      res =
        for [d] <- rows, e = JSON.decode!(d), o = PoliankaWeb.SessionLive.Notes.test_outcome(get_in(e, ["body", "text"])) do
          {e, o}
        end

      cids = for {e, _} <- res, c = get_in(e, ["body", "tool", "call_id"]), is_binary(c), uniq: true, do: c
      calls = check_calls(nid, cids, t)

      for {e, o} <- res do
        cid = get_in(e, ["body", "tool", "call_id"])
        %{"at" => e["ts"], "cmd" => check_cmd(calls[cid], get_in(e, ["body", "tool", "name"])), "outcome" => o, "failed" => o =~ "failed"}
      end
    else
      _ -> []
    end
  end

  defp check_calls(_nid, [], _t), do: %{}

  defp check_calls(nid, cids, t) do
    cids
    |> Enum.chunk_every(200)
    |> Enum.flat_map(fn part ->
      ph = Enum.map_join(1..length(part), ",", &"?#{&1 + 1}")
      sql = "SELECT data FROM entities WHERE kind = 'transcript_entry' AND topic = ?1 AND json_extract(data, '$.kind') = 'tool_call' " <>
              "AND json_extract(data, '$.body.tool.call_id') IN (#{ph})"

      case q(sql, [nid | part], t) do
        {:ok, rows} -> for [d] <- rows, e = JSON.decode!(d), do: {get_in(e, ["body", "tool", "call_id"]), get_in(e, ["body", "tool", "args"])}
        _ -> []
      end
    end)
    |> Map.new()
  end

  @doc "A short label for a test run: the test command line, else the call's intent, else the tool name."
  def check_cmd(args, name) when is_map(args) do
    src = Enum.find_value(["command", "code", "cmd"], &(is_binary(args[&1]) && args[&1])) || ""
    line = src |> String.split("\n") |> Enum.find(&(&1 =~ ~r/\b(mix test|pytest|cargo test|pixi run \S*test)/))
    l = (line && Regex.run(~r/(mix test|pytest|cargo test|pixi run \S*test)[^'"|;&\n]*/, line)) || nil
    s = (l && String.trim(hd(l))) || args["intent"] || to_string(name || "tool")
    if String.length(s) > 70, do: String.slice(s, 0, 69) <> "…", else: s
  end

  def check_cmd(_, name), do: to_string(name || "tool")

  @doc "A session's turn reports (session.reported payloads, `at` filled from the event), newest first."
  def reported(nid, t \\ 2_000) do
    case q("SELECT ts, payload FROM events WHERE type = 'session.reported' AND node = ?1 ORDER BY rowid DESC", [nid], t) do
      {:ok, rows} ->
        for [ts, p] <- rows do
          p = if is_binary(p), do: (case JSON.decode(p) do {:ok, m} when is_map(m) -> m; _ -> %{} end), else: p || %{}
          Map.put_new(p, "at", ts)
        end

      _ ->
        []
    end
  end

  @doc """
  A spawned session's task card: the full task text and the spawn's done_when/access, from its
  `session.spawned` event (nil when the session was not spawned with a task).
  """
  def spawn_task(nid, t \\ 2_000) when is_binary(nid) do
    sql =
      "SELECT payload, ts FROM events WHERE type = 'session.spawned' AND " <>
        "json_extract(payload, '$.session.id') = ?1 ORDER BY rowid LIMIT 1"

    case q(sql, [nid], t) do
      {:ok, [[p | ts] | _]} ->
        p = if is_binary(p), do: (case JSON.decode(p) do {:ok, m} when is_map(m) -> m; _ -> %{} end), else: p || %{}
        sp = if is_map(p["spawn"]), do: p["spawn"], else: %{}
        s = if is_map(p["session"]), do: p["session"], else: %{}
        task = sp["task"] || p["task_excerpt"]

        if task in [nil, ""],
          do: nil,
          else: %{"task" => to_string(task), "done_when" => List.wrap(sp["done_when"]), "access" => sp["access"],
                  "mode" => s["mode"], "role" => s["role"], "model" => s["model"], "title" => s["title"], "at" => List.first(ts)}

      _ ->
        nil
    end
  end

  defp rep_chat(nid, t) do
    sql =
      "SELECT data FROM entities WHERE kind = 'transcript_entry' AND topic = ?1 AND " <>
        "json_extract(data, '$.kind') IN ('user', 'assistant_text') ORDER BY json_extract(data, '$.ord') DESC LIMIT 6"

    case q(sql, [nid], t) do
      {:ok, rows} -> rows |> Enum.map(fn [d] -> d |> JSON.decode!() |> clean_entry() end) |> Enum.reverse()
      _ -> []
    end
  end

  @doc false
  # jcode's model-facing `[context-ref: m…]` labels never reach the page (older entries were stored with them)
  def clean_entry(%{} = e) do
    e = if is_binary(e["text"]), do: Map.update!(e, "text", &Polianka.ContextRef.strip/1), else: e
    case e["body"] do
      %{"text" => t} = b when is_binary(t) -> Map.put(e, "body", Map.put(b, "text", Polianka.ContextRef.strip(t)))
      _ -> e
    end
  end
  def clean_entry(e), do: e

  @doc """
  Model picker data for `nid`: `%{models: [catalog entry], current: model, thinking: level, effort, error: nil | msg}`.
  The catalog is the session's own `get_available_models` rpc answer (a jcode child: its host; else the root
  registry), cached per session for #{div(@models_ttl_ms, 1000)} s
  (`refresh: true` bypasses the cache). Offline topic or no answer within the timeout: last cached list (or [])
  with `error` set; never fails the whole read.
  """
  @spec models(nid, opts) :: result(%{models: [map], current: String.t() | nil, thinking: String.t() | nil, effort: term, error: String.t() | nil})
  def models(nid, opts \\ []) do
    t = timeout(opts)

    with {:ok, s} <- node(nid, opts) do
      tid = s["topic"]
      # a refresh makes jcode re-discover every provider (about 5 s): it gets a longer wait
      t = if opts[:refresh] == true, do: max(t, 15_000), else: max(t, 5_000)
      {models, err} = catalog(tid, nid, opts[:refresh] == true, t)
      {:ok, %{models: models, current: s["model"], thinking: s["thinking"], effort: s["effort"], error: err}}
    end
  end

  @doc "Raw projection rows of `table` restricted to topic `tid` (escape hatch for pages)."
  @spec table(tid, String.t(), opts) :: result([row])
  def table(tid, table, opts \\ []), do: topic_table(tid, table, opts)

  # ------------------------------------------------------------------ plumbing (also used by Actions)

  @doc false
  def timeout(opts), do: Keyword.get(opts, :timeout, @timeout)

  @doc "Projection rows of a topic's table (starts the topic on demand)."
  @spec rows(tid, String.t(), timeout) :: result([row])
  def rows(tid, table, t \\ @timeout) do
    with {:ok, _} <- ensure_topic(tid, t) do
      case Topic.rows(tid, table, t) do
        {:ok, l} -> {:ok, l}
        {:error, :no_topic} -> {:error, :not_found}
        e -> e
      end
    end
  end

  @doc "Like `rows/3` without the big columns pages do not show (effective_access, access, sandbox, prompt)."
  @spec slim_rows(tid, String.t(), timeout) :: result([row])
  def slim_rows(tid, table, t \\ @timeout) do
    with {:ok, _} <- ensure_topic(tid, t), do: no_topic(Topic.slim_rows(tid, table, t))
  end

  @doc "One projection row by primary key (`{:ok, nil}` when absent), without copying the table."
  @spec row(tid, String.t(), term, timeout) :: result(row | nil)
  def row(tid, table, key, t \\ @timeout) do
    with {:ok, _} <- ensure_topic(tid, t), do: no_topic(Topic.row(tid, table, key, t))
  end

  defp no_topic({:error, :no_topic}), do: {:error, :not_found}
  defp no_topic(r), do: r

  @doc """
  Make sure the topic's server runs. Unknown topics (no events in the store) are `:not_found` and never
  get a server. A start slower than `t` continues in the background (`{:error, :timeout}`).
  """
  @spec ensure_topic(tid, timeout) :: result(pid)
  def ensure_topic(tid, t \\ @timeout) when is_binary(tid) do
    case Topic.whereis(tid) do
      pid when is_pid(pid) ->
        {:ok, pid}

      nil ->
        cond do
          Process.whereis(Polianka.Topics) == nil -> {:error, :no_core}
          true -> start_topic(tid, t)
        end
    end
  end

  defp start_topic(tid, t) do
    parent = self()
    ref = make_ref()

    # unlinked: a slow replay keeps going after the caller gave up
    {pid, mref} =
      spawn_monitor(fn ->
        r =
          case Reader.last_seq(Topic.store_name(), tid) do
            n when is_integer(n) and n > 0 -> Topic.ensure_started(tid)
            0 -> {:error, :not_found}
            e -> {:error, {:store, e}}
          end

        send(parent, {ref, r})
      end)

    receive do
      {^ref, r} ->
        Process.demonitor(mref, [:flush])
        r

      {:DOWN, ^mref, :process, ^pid, why} ->
        {:error, {:start_failed, why}}
    after
      t ->
        Process.demonitor(mref, [:flush])
        {:error, :timeout}
    end
  end

  @doc "Topic id of a node (cached; falls back to the store's events)."
  @spec topic_of(nid, timeout) :: result(tid)
  def topic_of(nid, t \\ @timeout) when is_binary(nid) do
    case cached_topic(nid) do
      nil ->
        case q("SELECT topic FROM events WHERE node = ?1 LIMIT 1", [nid], t) do
          {:ok, [[tid]]} ->
            remember_node(nid, tid)
            {:ok, tid}

          {:ok, []} ->
            {:error, :not_found}

          e ->
            e
        end

      tid ->
        {:ok, tid}
    end
  end

  @node_cache :polianka_web_node_topic
  @node_cache_max 100_000
  @doc false
  def remember_node(nil, _), do: :ok

  def remember_node(nid, tid) do
    # node -> topic cache in ETS (created by Polianka.Application); cleared when it grows past the cap
    if :ets.info(@node_cache, :size) > @node_cache_max, do: :ets.delete_all_objects(@node_cache)
    :ets.insert(@node_cache, {nid, tid})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc false
  def init_cache do
    if :ets.whereis(@node_cache) == :undefined,
      do: :ets.new(@node_cache, [:named_table, :public, :set, read_concurrency: true, write_concurrency: true])

    # page-level caches (sidebar model, session page snapshots): see PoliankaWeb.Sidebar / SessionLive
    if :ets.whereis(:polianka_web_page_cache) == :undefined,
      do: :ets.new(:polianka_web_page_cache, [:named_table, :public, :set, read_concurrency: true, write_concurrency: true])

    PoliankaWeb.Sidebar.restore()
    :ok
  end

  defp cached_topic(nid) do
    case :ets.lookup(@node_cache, nid) do
      [{_, tid}] -> tid
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp topic_row(tid, t) do
    with {:ok, l} <- rows(tid, "topics", t), do: find(l, tid)
  end

  defp topic_table(tid, table, opts) do
    with {:ok, l} <- rows(tid, table, timeout(opts)), do: {:ok, Enum.filter(l, &(&1["topic"] in [tid, nil]))}
  end

  # Latest post/result/stop takeaway per session (the TS sidebar status line).
  # Best effort: a store error leaves the sessions without it.
  # Indexed (events_topic_update), so this is sub-millisecond; it gets at most 1 s and
  # on a slow store the last good map is reused, so a page never waits on it.
  defp last_updates(tid, t) do
    sql =
      "SELECT e.node, e.takeaway, e.ts FROM events e JOIN (SELECT node, MAX(rowid) AS m FROM events " <>
        "WHERE topic = ?1 AND type IN ('post.created','result.created','session.stopped') " <>
        "AND takeaway IS NOT NULL AND node IS NOT NULL GROUP BY node) x ON e.rowid = x.m"

    case q(sql, [tid], min(t, 1_000)) do
      {:ok, rows} ->
        m = Map.new(rows, fn [node, take, ts] -> {node, {take, ts}} end)
        page_cache_put({:last_updates, tid}, m)
        m

      _ ->
        page_cache_get({:last_updates, tid}) || %{}
    end
  end

  # The topic id list changes rarely: serve it from a 30 s cache so page loads don't
  # queue on the store writer, and when the store is slow or wedged fall back to the
  # last good list plus the running topic servers instead of an empty page.
  @topics_ttl_ms 30_000
  defp store_topics(t) do
    now = System.monotonic_time(:millisecond)

    case page_cache_get(:topic_ids) do
      {tids, at} when now - at < @topics_ttl_ms ->
        {:ok, Enum.uniq(tids ++ running_topics())}

      cached ->
        case q(Polianka.EventStore.Reader.topics_sql(), [], t) do
          {:ok, rows} ->
            tids = Enum.map(rows, &hd/1)
            page_cache_put(:topic_ids, {tids, now})
            {:ok, tids}

          e ->
            known = Enum.uniq(cached_ids(cached) ++ running_topics())
            if known == [], do: e, else: {:ok, known}
        end
    end
  end

  defp cached_ids({tids, _}), do: tids
  defp cached_ids(_), do: []

  defp running_topics do
    Registry.select(Polianka.Registry, [{{{:topic, :"$1"}, :_, :_}, [], [:"$1"]}])
  rescue
    _ -> []
  end

  defp remember_summary(tid, sum) do
    page_cache_put({:topic_summary, tid}, sum)
    sum
  end

  defp stale_or_loading(tid) do
    case page_cache_get({:topic_summary, tid}) do
      %{} = sum -> Map.put(sum, :stale, true)
      _ -> loading(tid)
    end
  end

  defp page_cache_get(k) do
    case :ets.lookup(:polianka_web_page_cache, {__MODULE__, k}) do
      [{_, v}] -> v
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp page_cache_put(k, v) do
    :ets.insert(:polianka_web_page_cache, {{__MODULE__, k}, v})
  rescue
    ArgumentError -> false
  end

  @doc """
  One tool call of `nid` by entry id, with its result (matched by call id, newest) or nil: the full view of a
  tool card (TS web/toolfull.py `/frag/toolcall/<node>/<entry_id>`). `{:error, :not_found}` unless it is a tool_call.
  """
  def tool_call(nid, eid, opts \\ []) do
    t = timeout(opts)

    with {:ok, [[d]]} <- q("SELECT data FROM entities WHERE kind = 'transcript_entry' AND id = ?1", ["#{nid}/#{eid}"], t),
         %{"kind" => "tool_call"} = e <- d |> JSON.decode!() |> clean_entry() do
      cid = get_in(e, ["body", "tool", "call_id"])

      res =
        with true <- is_binary(cid),
             {:ok, [[r] | _]} <-
               q("SELECT data FROM entities WHERE kind = 'transcript_entry' AND topic = ?1 AND json_extract(data, '$.kind') = 'tool_result' " <>
                   "AND json_extract(data, '$.body.tool.call_id') = ?2 ORDER BY json_extract(data, '$.ord') DESC LIMIT 1", [nid, cid], t) do
          r |> JSON.decode!() |> clean_entry()
        else
          _ -> nil
        end

      {:ok, e, res}
    else
      {:error, _} = err -> err
      _ -> {:error, :not_found}
    end
  end

  defp q(sql, params, t) do
    case Reader.q(Topic.store_name(), sql, params, t) do
      {:ok, rows} -> {:ok, rows}
      {:error, :timeout} -> {:error, :timeout}
      {:error, e} -> {:error, {:store, e}}
      e -> {:error, {:store, e}}
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, r -> {:error, {:store, r}}
  end

  defp find(l, id) do
    case Enum.find(l, &(&1["id"] == id)) do
      nil -> {:error, :not_found}
      r -> {:ok, r}
    end
  end

  defp by_created(l), do: Enum.sort_by(l, &(&1["created_at"] || ""))

  defp summary(tid, r) do
    %{
      id: tid,
      slug: r["name"],
      title: r["title"],
      attention: r["attention"] || 0,
      updated_at: r["last_event_at"] || r["updated_at"],
      archived: r["archived"] in [1, true],
      online: live_online(tid),
      status: r["rollup_status"],
      cost_usd: r["cost_usd"] || 0,
      root_session: r["root_session"],
      loading: false
    }
  end

  # Online means a root (ext/edge host) is connected to the topic server now, as in
  # the TS hub. The imported topics.online column is a stale snapshot.
  defp live_online(tid) do
    case Polianka.Topic.whereis(tid) do
      pid when is_pid(pid) ->
        try do
          match?({:ok, %{connected: true}}, GenServer.call(pid, :info, 300))
        catch
          :exit, _ -> false
        end

      _ ->
        false
    end
  end

  defp loading(tid) do
    %{id: tid, slug: nil, title: nil, attention: 0, updated_at: nil, archived: false, online: false, status: nil,
      cost_usd: 0, root_session: nil, loading: true}
  end

  # ---- model catalog (per topic, :persistent_term; written at most once a minute per topic)

  @doc "J62: the session's runtime pushed a new catalog; the next picker read refetches (marked at most every 5 s)."
  def models_stale(nid) do
    key = {__MODULE__, :models_stale, nid}
    now = System.monotonic_time(:millisecond)
    case :persistent_term.get(key, nil) do
      at when is_integer(at) and now - at < 5_000 -> :ok
      _ -> :persistent_term.put(key, now)
    end
  end

  @doc """
  The picker's instant list: the last catalog fetched for `nid` (any age), else the last one fetched for any
  session, with the row's model and thinking. No rpc and no topic call: `{:ok, nil}` when nothing is cached.
  """
  def models_cached(nid) do
    case :persistent_term.get({__MODULE__, :models_nid, nid}, nil) || :persistent_term.get({__MODULE__, :models_last}, nil) do
      {_, models} when is_list(models) and models != [] -> {:ok, %{models: models, error: nil}}
      _ -> {:ok, nil}
    end
  end

  defp catalog(tid, nid, refresh, t) do
    key = {__MODULE__, :models, tid, nid}
    now = System.monotonic_time(:millisecond)
    cached = :persistent_term.get(key, nil)
    stale = :persistent_term.get({__MODULE__, :models_stale, nid}, nil)
    refresh = refresh or (is_integer(stale) and match?({at, _} when at < stale, cached))

    case cached do
      {at, models} when not refresh and now - at < @models_ttl_ms ->
        {models, nil}

      _ ->
        last = if cached, do: elem(cached, 1), else: []

        case PoliankaWeb.Actions.list_models(tid, refresh, t, nid) do
          {:ok, models} ->
            :persistent_term.put(key, {now, models})
            # the picker's instant list (models_cached/1); rewritten only when the catalog changed
            for k <- [{__MODULE__, :models_nid, nid}, {__MODULE__, :models_last}],
                not match?({_, ^models}, :persistent_term.get(k, nil)),
                do: :persistent_term.put(k, {now, models})
            {models, nil}

          {:error, :offline_node} ->
            {last, "Topic offline: model switching needs the topic online."}

          {:error, e} ->
            {last, "Could not list models (#{format_err(e)})."}
        end
    end
  end

  defp format_err(e) when is_binary(e), do: e
  defp format_err(e) when is_atom(e), do: Atom.to_string(e)
  defp format_err(e), do: inspect(e)

  # ------------------------------------------------------------------ hub pages lane (settings, pair, archive, api)

  @doc "Workstations (host tokens): the writable ext_hosts.db rows plus hub.db aliases it does not override."
  @spec workstations() :: result([map])
  def workstations do
    p = PoliankaWeb.ExtHttp.HostStore.path()
    _ = PoliankaWeb.ExtHttp.HostStore.check("__probe__")

    rows =
      with true <- File.exists?(p),
           {:ok, db} <- Exqlite.Sqlite3.open(p, mode: :readonly) do
        try do
          {:ok, st} = Exqlite.Sqlite3.prepare(db, "SELECT alias, hostname, created_at, revoked_at FROM hosts ORDER BY alias")
          {:ok, rs} = Exqlite.Sqlite3.fetch_all(db, st)
          Exqlite.Sqlite3.release(db, st)
          Enum.map(rs, fn [a, h, c, r] -> %{"alias" => a, "hostname" => h, "created_at" => c, "revoked_at" => r, "source" => "paired"} end)
        after
          Exqlite.Sqlite3.close(db)
        end
      else
        _ -> []
      end

    have = MapSet.new(rows, & &1["alias"])

    legacy =
      Polianka.Topic.HostAuth.hosts()
      |> Map.values()
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(have, &1))
      |> Enum.map(&%{"alias" => &1, "hostname" => nil, "created_at" => nil, "revoked_at" => nil, "source" => "hub.db"})

    {:ok, Enum.sort_by(rows ++ legacy, & &1["alias"])}
  rescue
    e -> {:error, Exception.message(e)}
  end

  @doc "Pending pairing requests (newest first)."
  def pairings_pending, do: {:ok, PoliankaWeb.ExtHttp.HostStore.pending()}

  @doc "The latest pairing request for a code (nil when unknown)."
  def pairing(code), do: {:ok, PoliankaWeb.ExtHttp.HostStore.find(code)}

  @doc "Archived topics (summaries), for the archive page."
  def archived_topics(opts \\ []) do
    with {:ok, ts} <- topics(opts), do: {:ok, Enum.filter(ts, & &1.archived)}
  end

  @doc "One topic's projection row (string keys), including `settings`."
  def topic_settings_row(tid, opts \\ []) do
    with {:ok, ts} <- table(tid, "topics", opts) do
      case Enum.find(ts, &(&1["id"] == tid)) do
        nil -> {:error, :not_found}
        r -> {:ok, r}
      end
    end
  end

  @doc "A result by id: scans topics for its row. opts `topic:` narrows the scan."
  def result(rid, opts \\ []) do
    tids =
      case opts[:topic] do
        nil -> case topics(opts) do {:ok, ts} -> Enum.map(ts, & &1.id); _ -> [] end
        t -> [t]
      end

    Enum.find_value(tids, {:error, :not_found}, fn tid ->
      case table(tid, "results", opts) do
        {:ok, rs} -> case Enum.find(rs, &(&1["id"] == rid)) do nil -> nil; r -> {:ok, Map.put_new(r, "topic", tid)} end
        _ -> nil
      end
    end)
  end

  @doc "About: core.db size and the newest backup (file stats only, never opens core.db)."
  def about do
    data = Polianka.Config.get(:data_dir)
    bdir = Polianka.Config.get(:backup_dir)
    db = Path.join(data, "core.db")

    size =
      Enum.reduce([db, db <> "-wal"], 0, fn f, acc ->
        case File.stat(f) do {:ok, %{size: s}} -> acc + s; _ -> acc end
      end)

    last =
      case File.ls(bdir) do
        {:ok, fs} ->
          fs
          |> Enum.map(&Path.join(bdir, &1))
          |> Enum.flat_map(fn f -> case File.stat(f, time: :posix) do {:ok, %{type: :regular, mtime: m}} -> [{m, f}]; _ -> [] end end)
          |> Enum.max(fn -> nil end)

        _ -> nil
      end

    {:ok, %{db_path: db, db_bytes: size, backups_dir: bdir,
            last_backup: last && %{path: elem(last, 1), at: DateTime.from_unix!(elem(last, 0)) |> DateTime.to_iso8601()},
            version: to_string(Application.spec(:polianka, :vsn) || "")}}
  end
end
