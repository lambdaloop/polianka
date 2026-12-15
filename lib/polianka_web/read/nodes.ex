defmodule PoliankaWeb.Read.Nodes do
  @moduledoc """
  Node-level reads (transcript, asks, commands, feed, media) behind `PoliankaWeb.Read`.
  """
  alias PoliankaWeb.Read
  alias PoliankaWeb.Read.Select
  alias PoliankaWeb.Read.Topics

  @pair_span 400
  @ask_keep ~w(id node session status takeaway answer options cancel_reason body created_at)
  @ask_body_max 1_500

  # ------------------------------------------------------------------ nodes

  @doc "Session row of `nid` (model, thinking, status, cost_usd, mode, parent, topic, ...)."
  @spec node(PoliankaWeb.Read.nid(), PoliankaWeb.Read.opts()) :: PoliankaWeb.Read.result(PoliankaWeb.Read.row())
  def node(nid, opts \\ []), do: session_row(nid, Read.timeout(opts), true)

  # A cached topic that no longer holds the session row is forgotten, and the node is resolved once more.
  defp session_row(nid, t, again?) do
    with {:ok, tid} <- Topics.topic_of(nid, t) do
      case Read.row(tid, "sessions", nid, t) do
        {:ok, %{} = s} -> {:ok, s}
        {:ok, nil} -> missing(nid, t, again?)
        {:error, :not_found} -> missing(nid, t, again?)
        other -> other
      end
    end
  end

  defp missing(nid, t, true) do
    Topics.forget_node(nid)
    session_row(nid, t, false)
  end

  defp missing(_nid, _t, false), do: {:error, :not_found}

  @doc """
  A page of the transcript of `nid`, oldest first. `before:` an ord cursor (exclusive; nil = newest page),
  `limit:` (default 100, max 500). Returns `%{entries: [entry], cursor: ord_of_oldest | nil}`; `cursor` is nil
  when there is nothing older. Entry: `%{"node", "entry_id", "ord", "ts", "kind", "role", "body"}`.
  """
  @spec transcript(PoliankaWeb.Read.nid(), PoliankaWeb.Read.opts()) ::
          PoliankaWeb.Read.result(%{entries: [PoliankaWeb.Read.entry()], cursor: number | nil})
  def transcript(nid, opts \\ []) do
    t = Read.timeout(opts)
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

    with {:ok, rows} <- Read.q(sql, params, t) do
      more = length(rows) > limit

      entries =
        rows |> Enum.take(limit) |> Enum.map(fn [d] -> d |> JSON.decode!() |> clean_entry() end) |> Enum.reverse()

      cursor = if more and entries != [], do: hd(entries)["ord"], else: nil
      {ext_results, ext_calls} = outside_pairs(nid, entries, t)
      {:ok, %{entries: entries, cursor: cursor, ext_results: ext_results, ext_calls: ext_calls}}
    end
  end

  @doc """
  Tool call/result pairs a page window cuts in two (parallel calls sit right before their results, so a page
  edge often lands between them): `{%{call_id => result entry}` for the page's calls whose result is stored
  after the page, `[call_id]` of the page's results whose call is stored before it`}`. The page folds a result
  into its call row by call id, so a pair stays together however the window falls (TS 809fca4).
  """
  @spec outside_pairs(PoliankaWeb.Read.nid(), [PoliankaWeb.Read.entry()], timeout) ::
          {%{optional(String.t()) => PoliankaWeb.Read.entry()}, [String.t()]}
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
      look = fn kind, need, a, b, cmp -> look_entries(nid, kind, need, {a, b, cmp}, t) end

      ext_res =
        look.("tool_result", MapSet.difference(calls, results), hi, hi + @pair_span, :after)
        |> Map.new(&{cid.(&1), &1})

      ext_calls =
        look.("tool_call", MapSet.difference(results, calls), lo - @pair_span, lo, :before)
        |> Enum.map(cid)
        |> Enum.uniq()

      {ext_res, ext_calls}
    end
  end

  # the stored transcript entries of `kind` whose call id is in `need`, with ord inside the {a, b, cmp} window
  defp look_entries(nid, kind, need, {a, b, cmp}, t) do
    need
    |> Enum.sort()
    |> Enum.chunk_every(200)
    |> Enum.flat_map(fn part ->
      ph = Enum.map_join(1..length(part), ",", &"?#{&1 + 4}")

      sql =
        "SELECT data FROM entities WHERE kind = 'transcript_entry' AND topic = ?1 AND json_extract(data, '$.kind') = ?2 " <>
          "AND json_extract(data, '$.ord') #{cmp_sql(cmp)} AND json_extract(data, '$.body.tool.call_id') IN (#{ph}) " <>
          "ORDER BY json_extract(data, '$.ord')"

      case Read.q(sql, [nid, kind, a, b | part], t) do
        {:ok, rows} -> Enum.map(rows, fn [d] -> d |> JSON.decode!() |> clean_entry() end)
        _ -> []
      end
    end)
  end

  defp cmp_sql(:after), do: "> ?3 AND json_extract(data, '$.ord') <= ?4"
  defp cmp_sql(:before), do: ">= ?3 AND json_extract(data, '$.ord') < ?4"

  @doc "Open asks addressed by `nid` (oldest first)."
  @spec open_asks(PoliankaWeb.Read.nid(), PoliankaWeb.Read.opts()) :: PoliankaWeb.Read.result([PoliankaWeb.Read.row()])
  def open_asks(nid, opts \\ []) do
    t = Read.timeout(opts)

    with {:ok, tid} <- Topics.topic_of(nid, t),
         {:ok, asks} <- Read.rows(tid, "asks", t) do
      {:ok,
       asks
       |> Enum.filter(&(&1["status"] == "open" and (&1["node"] == nid or &1["session"] == nid)))
       |> Read.by_created()}
    end
  end

  @doc """
  Commands of a session (hub rows 90/103), newest first: `Topic` query `commands`. Default: queued and sent.
  Opts: `status` (a list, `["all"]` for every status) and `ids` (command or idem_keys, so a pending
  message is found in any status: an accepted one leaves the queue at once).
  """
  @spec commands(PoliankaWeb.Read.nid(), PoliankaWeb.Read.opts()) :: PoliankaWeb.Read.result([PoliankaWeb.Read.row()])
  def commands(nid, opts \\ []) do
    t = Read.timeout(opts)
    q = %{"node" => nid} |> put_query("status", opts[:status]) |> put_query("ids", opts[:ids])

    with {:ok, tid} <- Topics.topic_of(nid, t),
         {:ok, %{"commands" => cs}} <- Read.safe_call(fn -> Polianka.Topic.call(tid, {:query, "commands", q}, t) end) do
      {:ok, Enum.map(cs, &Map.put(&1, "topic", tid))}
    end
  end

  defp put_query(q, _k, nil), do: q
  defp put_query(q, k, v), do: Map.put(q, k, v)

  @doc "Marks a session seen up to its topic's newest event (hub row 82); `{:ok, %{\"prev\", \"seen\"}}`."
  def mark_seen(nid, opts \\ []) do
    t = Read.timeout(opts)

    with {:ok, tid} <- Topics.topic_of(nid, t),
         do: Read.safe_call(fn -> Polianka.Topic.call(tid, {:mark_seen, nid}, t) end)
  end

  @doc "Asks of a topic (all states, newest first). `state:` \"open\" to filter."
  @spec asks(PoliankaWeb.Read.tid(), PoliankaWeb.Read.opts()) :: PoliankaWeb.Read.result([PoliankaWeb.Read.row()])
  def asks(tid, opts \\ []) do
    with {:ok, l} <- Topics.topic_table(tid, "asks", opts) do
      l = if s = opts[:state], do: Enum.filter(l, &(&1["status"] == s)), else: l
      {:ok, l |> Read.by_created() |> Enum.reverse()}
    end
  end

  @doc "One ask by id within a known topic (`topic:` opt) or via its node (`node:` opt)."
  @spec ask(String.t(), PoliankaWeb.Read.opts()) :: PoliankaWeb.Read.result(PoliankaWeb.Read.row())
  def ask(aid, opts) do
    t = Read.timeout(opts)

    tid =
      case {opts[:topic], opts[:node]} do
        {tid, _} when is_binary(tid) -> {:ok, tid}
        {_, nid} when is_binary(nid) -> machine_or_topic_of(nid, t)
        _ -> {:error, :not_found}
      end

    with {:ok, tid} <- tid, {:ok, asks} <- ask_rows(tid, opts, t) do
      Read.find(asks, aid)
    end
  end

  # on a machine serving the topic's pages the asks are the node's rows (this BEAM's copy of the topic is stale)
  defp ask_rows(tid, opts, t) do
    case opts[:store] == nil && Select.machine_topic(tid) do
      x when x in [nil, false] -> Read.rows(tid, "asks", t)
      tid -> Select.table(tid, "asks", [])
    end
  end

  defp machine_or_topic_of(nid, t) do
    case Select.machine(nid) do
      nil -> Topics.topic_of(nid, t)
      tid -> {:ok, tid}
    end
  end

  @doc """
  Topic feed: posts, newest first; each gets `"kind"` ("result" | "post"), `"claim"` and its result row under `"result"`.
  `before:` created_at cursor (exclusive), `limit:` (default 50). `%{items: [post row], cursor}`.
  """
  @spec feed(PoliankaWeb.Read.tid(), PoliankaWeb.Read.opts()) ::
          PoliankaWeb.Read.result(%{items: [PoliankaWeb.Read.row()], cursor: String.t() | nil})
  def feed(tid, opts \\ []) do
    t = Read.timeout(opts)
    limit = Keyword.get(opts, :limit, 50)
    before = Keyword.get(opts, :before)

    with {:ok, posts} <- Read.rows(tid, "posts", t), {:ok, results} <- Read.rows(tid, "results", t) do
      by_id = Map.new(results, &{&1["id"], &1})

      items =
        posts
        |> Enum.filter(&(&1["topic"] == tid))
        |> Enum.filter(&before_cursor?(&1, before))
        |> Enum.sort_by(&post_key/1, :desc)

      page =
        items
        |> Enum.take(limit)
        |> Enum.map(fn p ->
          r = by_id[p["result_id"]]

          p
          |> Map.put("result", r)
          |> Map.put("kind", if(r, do: "result", else: "post"))
          |> Map.put("claim", r && r["claim"])
        end)

      cursor = if length(items) > limit, do: cursor_of(List.last(page)), else: nil
      {:ok, %{items: page, cursor: cursor}}
    end
  end

  defp post_key(p), do: {p["created_at"] || "", p["event_rowid"] || 0}

  # the cursor is "<created_at>#<rowid>" so posts sharing the boundary's created_at are neither
  # repeated nor skipped; a bare created_at (older callers) still means "strictly older"
  @doc false
  def cursor_of(p), do: "#{elem(post_key(p), 0)}##{elem(post_key(p), 1)}"

  @doc false
  def before_cursor?(_p, nil), do: true

  def before_cursor?(p, before) do
    case String.split(before, "#", parts: 2) do
      [at, rowid] ->
        case Integer.parse(rowid) do
          {n, ""} -> post_key(p) < {at, n}
          _ -> (p["created_at"] || "") < at
        end

      [at] ->
        (p["created_at"] || "") < at
    end
  end

  @doc """
  Artifacts of a topic (attachments of its posts/results), newest first:
  `[%{"name", "sha", "url" ("/blob/<sha>"), "mime", "kind", "bytes", "caption", "preview_sha", "post", "result_id", "node", "created_at"}]`.
  """
  @spec media(PoliankaWeb.Read.tid(), PoliankaWeb.Read.opts()) :: PoliankaWeb.Read.result([map])
  def media(tid, opts \\ []) do
    t = Read.timeout(opts)

    with {:ok, posts} <- Read.rows(tid, "posts", t), {:ok, atts} <- Read.rows(tid, "attachments", t) do
      by_post = posts |> Enum.filter(&(&1["topic"] == tid)) |> Map.new(&{&1["id"], &1})

      items =
        for a <- atts, p = by_post[a["post"]], is_binary(a["blob"]) do
          meta = a["meta"] || %{}

          %{
            "name" => meta["name"] || a["caption"] || (a["local_path"] && Path.basename(a["local_path"])) || a["blob"],
            "sha" => a["blob"],
            "url" => "/blob/" <> a["blob"],
            "mime" => a["mime"],
            "kind" => a["kind"],
            "bytes" => a["bytes"],
            "caption" => a["caption"],
            "preview_sha" => a["preview_blob"],
            "post" => a["post"],
            "result_id" => p["result_id"],
            "node" => p["node"],
            "created_at" => p["created_at"]
          }
        end

      {:ok, Enum.sort_by(items, &(&1["created_at"] || ""), :desc)}
    end
  end

  @doc false
  # the report page only reads these ask fields; the body of an answered ask is cut (it is collapsed history)
  def slim_ask(%{} = a) do
    a = Map.take(a, @ask_keep)

    if a["status"] == "answered" do
      case a["body"] do
        b when is_binary(b) and byte_size(b) > @ask_body_max ->
          Map.put(a, "body", String.slice(b, 0, @ask_body_max) <> "…")

        %{} = b ->
          Map.new(a, fn
            {"body", _} -> {"body", Map.new(b, fn {k, v} -> {k, cut(v)} end)}
            kv -> kv
          end)

        _ ->
          a
      end
    else
      a
    end
  end

  def slim_ask(a), do: a

  defp cut(v) when is_binary(v) and byte_size(v) > @ask_body_max, do: String.slice(v, 0, @ask_body_max) <> "…"
  defp cut(v), do: v

  @doc false
  # jcode's model-facing `[context-ref: m…]` labels never reach the page (older entries were stored with them).
  # Every string in the entry is cleaned, not just `text`: claim summaries, tables, tool args and intents too.
  def clean_entry(%{} = e), do: Polianka.ContextRef.strip_deep(e)

  def clean_entry(e), do: e
end
