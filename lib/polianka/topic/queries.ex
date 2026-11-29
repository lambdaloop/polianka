defmodule Polianka.Topic.Queries do
  @moduledoc """
  The read queries a topic answers for ext clients (hub query.py): inbox, digest, metrics, ledger, commands,
  seen and search. Pure functions of the topic server state (`st`), called from `Polianka.Topic.Server`.
  """
  alias PoliankaWeb.Read.PagesC
  @max_limit 500
  @rank %{"urgent" => 4, "high" => 3, "normal" => 2, "low" => 1}

  @doc false
  def query(_op, args, _st) when not is_map(args), do: {:error, "invalid_args"}
  def query("inbox", args, st), do: inbox(args, st)
  def query("digest", args, st), do: digest(args, st)
  def query("metrics", args, st), do: metrics(args, st)
  def query("ledger", args, st), do: ledger(args, st)
  def query("commands", args, st), do: commands(args, st)
  def query("message_status", args, st), do: message_status(args, st)
  def query("seen", %{"node" => n}, st) when is_binary(n), do: {:ok, %{"ok" => true, "rowid" => st.seq}}
  def query("seen", _, _), do: {:error, "invalid_args"}
  def query(_, _, _), do: {:error, "not_supported"}

  # `scope` project/all are accepted for the hub client but a topic server only holds its own topic's items
  defp inbox(args, st) do
    state = args["state"] || "open"

    if (args["scope"] || "topic") in ["topic", "project", "all"] do
      items =
        st.proj_mod.rows(st.proj, "inbox_items")
        |> Enum.filter(&(&1["topic"] == st.topic))
        |> Enum.map(&inbox_item/1)
        |> Enum.filter(fn i -> state == "all" or i["state"] == state end)
        |> Enum.sort_by(&{-Map.get(@rank, &1["priority"], 0), -(&1["score"] || 0), &1["created_at"] || ""})
        |> Enum.take(limit(args, 50))

      {:ok, %{"items" => items}}
    else
      {:error, "invalid_args"}
    end
  rescue
    _ -> {:error, "invalid_args"}
  end

  # TS query.py digest: what changed since `since` (rowid; nil = last 24 h)
  defp digest(args, st) do
    since = int_arg(args["since"])
    names = Map.new(st.proj_mod.rows(st.proj, "sessions"), &{&1["id"], &1["title"] || &1["name"]})

    case PagesC.events(st.topic, since, 2_000) do
      {:ok, evs} -> {:ok, PagesC.build(evs, names, since)}
      {:error, e} -> {:error, "digest: #{inspect(e)}"}
    end
  rescue
    _ -> {:error, "invalid_args"}
  end

  # TS query.py metrics: 14 daily counts of this topic (`cost` adds the topic's spend)
  defp metrics(args, st) do
    tabs = Map.new(~w(sessions results asks ledger_entries), &{&1, st.proj_mod.rows(st.proj, &1)})
    data = %{"scope" => "topic:#{st.topic}", "days" => PoliankaWeb.Read.PagesB.series(tabs, 14, Date.utc_today())}

    data =
      if "cost" in List.wrap(args["names"]) do
        t = Enum.find(st.proj_mod.rows(st.proj, "topics"), &(&1["id"] == st.topic)) || %{}
        Map.put(data, "cost", %{"topic" => st.topic, "cost_usd" => t["cost_usd"] || 0})
      else
        data
      end

    {:ok, data}
  rescue
    _ -> {:error, "invalid_args"}
  end

  # TS query.py ledger: raw entries after rowid cursor `since`, oldest first
  defp ledger(args, st) do
    since = int_arg(args["since"]) || 0

    lines =
      st.proj_mod.rows(st.proj, "ledger_entries")
      |> Enum.filter(&((&1["event_rowid"] || 0) > since))
      |> Enum.sort_by(&(&1["event_rowid"] || 0))

    # a page of at most `limit` (default and cap @max_limit): the cursor is the last row returned, so the client
    # continues from it while `more` is true
    {page, rest} = Enum.split(lines, limit(args, @max_limit))

    cursor =
      case List.last(page) do
        nil -> since
        l -> l["event_rowid"]
      end

    {:ok, %{"entries" => page, "cursor" => Integer.to_string(cursor), "more" => rest != []}}
  end

  # hub rows 90/103: the command queue as a read (newest first); `node`, `status` (list), `ids` (command or
  # idem_keys, whatever the status) and `limit` filter. A row keeps what a message bubble reads: its idem_key,
  # the edge's delivery mark, its error, and whether the edge queued it (`queued`, from the edge's reply).
  defp commands(args, st) do
    want = List.wrap(args["status"] || ["queued", "sent"])
    ids = if args["ids"], do: MapSet.new(List.wrap(args["ids"])), else: nil

    cmds =
      st.commands
      |> Map.values()
      |> Enum.filter(
        &((args["node"] == nil or &1["node"] == args["node"]) and (want == ["all"] or &1["status"] in want) and
            (ids == nil or MapSet.member?(ids, &1["id"]) or MapSet.member?(ids, &1["idem_key"])))
      )
      |> Enum.sort_by(&(&1["created_at"] || ""), :desc)
      |> Enum.take(limit(args, 50))
      |> Enum.map(&command_row/1)

    {:ok, %{"commands" => cmds}}
  end

  # projected bubble state per command id (step 07); `node` filters by session, `ids` by command id
  defp message_status(args, st) do
    ids = if args["ids"], do: MapSet.new(List.wrap(args["ids"])), else: nil

    rows =
      st.proj_mod.rows(st.proj, "message_status")
      |> Enum.filter(
        &((args["node"] == nil or &1["session"] == args["node"]) and (ids == nil or MapSet.member?(ids, &1["cmd_id"])))
      )

    {:ok, %{"message_status" => rows}}
  end

  defp command_row(c) do
    c
    |> Map.take([
      "id",
      "node",
      "op",
      "args",
      "status",
      "created_at",
      "sent_at",
      "actor",
      "idem_key",
      "delivered",
      "error",
      "queueable"
    ])
    |> Map.put("queued", get_in(c, ["data", "queued"]) == true)
  end

  # TS query.py search: ranked hits (topic scope by default) from the search index
  @doc false
  def search_query(args, topic, server \\ Polianka.Search) do
    scope = args["scope"] || "topic"

    opts =
      [limit: search_limit(args["limit"]), server: server] ++
        if(scope in ["topic", "project"], do: [topic: topic], else: [])

    case Polianka.Search.search(to_string(args["query"] || ""), opts) do
      {:ok, res} ->
        hits = Enum.map(res[:hits] || res["hits"] || [], &hit/1)
        {:ok, %{"hits" => hits, "total" => res[:total] || res["total"] || length(hits)}}

      {:error, e} ->
        {:error, "search: #{inspect(e)}"}

      other ->
        {:error, "search: #{inspect(other)}"}
    end
  catch
    :exit, _ -> {:error, "search: unavailable"}
  end

  defp search_limit(n) when is_integer(n) and n > 0, do: min(n, 50)
  defp search_limit(_), do: 10

  defp hit(h),
    do:
      Map.new(~w(kind doc_id node topic ts title snippet)a, fn k ->
        {Atom.to_string(k), h[k] || h[Atom.to_string(k)]}
      end)

  defp int_arg(n) when is_integer(n) and n >= 0, do: n

  defp int_arg(s) when is_binary(s),
    do:
      (case Integer.parse(s) do
         {n, ""} when n >= 0 -> n
         _ -> nil
       end)

  defp int_arg(_), do: nil

  defp limit(args, d) do
    case args["limit"] do
      n when is_integer(n) and n > 0 -> min(n, @max_limit)
      _ -> d
    end
  end

  defp inbox_item(r) do
    r =
      Enum.reduce(["why", "suggested", "moved_why"], r, fn k, r ->
        case r[k] do
          v when is_binary(v) ->
            case JSON.decode(v) do
              {:ok, d} -> Map.put(r, k, d)
              _ -> r
            end

          _ ->
            r
        end
      end)

    Map.merge(r, %{"priority" => r["floor_priority"] || r["priority"], "snoozed" => false, "snoozed_until" => nil})
  end
end
