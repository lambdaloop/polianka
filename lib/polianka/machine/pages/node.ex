defmodule Polianka.Machine.Pages.Node do
  @moduledoc """
  The topic node's side of a machine's pages endpoint (spec c15, lane L2): the `page` verb of its `cli.sock`
  (`Polianka.TopicNode.CliSocket`). The endpoint runs in the machine agent's BEAM, which never opens a topic's
  `topic.db` (the node holds it under an exclusive lock): every page read and send of a homed topic is one call
  here, answered from the node's own store (`Polianka.Topic.Stores.via/1`, never the hub's default store) and tables (`Polianka.Machine.Pages.call/3` is the caller).

  The request carries one operation as base64 ETF, decoded `:safe`; only the operations below run, always on this
  node's topic:

    * `{:home, fun, nid, opts}`: a home read (`PoliankaWeb.Read.Home`, `fun` in `funs/0`): `{:ok, seq, v}` or
      `{:error, seq, why}`, `seq` the view seq it reflects
    * `{:topic, fun, args}`: a topic page read of this topic (`PoliankaWeb.Read.HomeTopic`, `fun` in `funs/0`,
      `args` after the topic id, options last): `{:ok, v}` or `{:error, why}`
    * `{:q, sql, params}`: one read-only query of the store (`SELECT`/`WITH`)
    * `{:serves, host}`: the topic was not moved off `host`
    * `{:has_session, nid}`: the session belongs to this topic
    * `:mark`: `{view seq, last event seq}`, the change hint a machine polls
    * `{:cursor_start, nid}`, `{:pull, cursor}`: the page cursor (`Polianka.Pages.PageCursor`) and its delta
    * `{:index, host}`: `%{serves, cards}` for the machine index
    * `{:send_on, nid, opts}`, `{:send, nid, text, opts}`: a page send (`Polianka.Pages.Send`); the node writes
    * `{:answer, aid, answer, opts}`: a page answer to an ask of this topic (`PoliankaWeb.Actions.Sessions`), read and
      recorded here, so a start card answered on a machine starts its session
    * `{:pick_version, rid, v, opts}`: Lili's pick of one version of a claim, recorded here
    * `{:archive_topic, stop, actor, via}`, `{:unarchive_topic, actor, via}`: archive or unarchive this topic
    * `{:topic_move_preview, to}`, `{:topic_move, to, hash}`, `{:topic_move_undo}`, `{:topic_move_request, to, hash}`,
      `{:topic_move_browse, dir, others}`, `{:topic_registry_follow}`: check, move, move back, ask access for or browse
      folders around this topic's folder, or point the machine's index.json at it (`PoliankaWeb.Actions.Admin`), so the move's event lands in the topic's own database
      (`PoliankaWeb.ExtHttp.Ops`), written here because the machine cannot write `topic.db`
  """
  alias Polianka.Machine.Pages
  alias Polianka.Pages.{PageCursor, Send, Views}
  alias PoliankaWeb.Actions.{Admin, Sessions, TopicMove}
  alias PoliankaWeb.ExtHttp.Ops
  alias PoliankaWeb.Read.{Home, HomeTopic}

  # a session's transcript rows (indexed by kind, topic), else the event that makes it this topic's (a spawn, or a
  # manager's hello: a commit or watch event it wrote here from another topic does not)
  @entry_sql "SELECT 1 FROM entities WHERE kind = 'transcript_entry' AND topic = ?1 LIMIT 1"
  @event_sql "SELECT 1 FROM events WHERE node = ?1 AND type IN ('session.spawned', 'topic.hello') LIMIT 1"
  @op_modules [
    Home,
    HomeTopic,
    PageCursor,
    Send,
    Views,
    PoliankaWeb.SessionLive.Transcript,
    PoliankaWeb.Actions.Sessions,
    PoliankaWeb.ExtHttp.Ops,
    PoliankaWeb.Actions.Admin
  ]

  @doc "Answer one `page` request (`call` the base64 ETF operation) for topic `id`, as the cli.sock reply map."
  def verb(call, id) when is_binary(call) and is_binary(id) do
    # `:safe` refuses atoms not in the table yet; on an interactive (dev) node the modules naming the option
    # atoms (`idem_key:`, `mode:`, the cursor struct) may not be loaded on the first call
    Enum.each(@op_modules, &Code.ensure_loaded!/1)
    op = call |> Base.decode64!() |> :erlang.binary_to_term([:safe])
    %{"ok" => true, "term" => Base.encode64(:erlang.term_to_binary(run(op, id, Polianka.Topic.Stores.via(id))))}
  rescue
    e -> %{"ok" => false, "error" => Exception.message(e)}
  end

  @writes [:answer, :pick_version, :archive_topic, :unarchive_topic] ++
            [:topic_move_preview, :topic_move, :topic_move_undo, :topic_move_request, :topic_move_browse] ++
            [:topic_registry_follow]

  @doc false
  def run({:home, fun, nid, opts}, id, st) when is_binary(nid) and is_list(opts) do
    true = fun in Home.funs()
    seq = seq(st)

    case apply(Home, fun, [nid, Keyword.merge(clean(opts), topic: id, store: st)]) do
      {:ok, v} -> {:ok, seq, v}
      {:error, why} -> {:error, seq, why}
    end
  end

  def run({:topic, fun, args}, id, st) when is_list(args), do: topic(fun, args, id, st)

  def run({:q, sql, params}, _id, st) when is_binary(sql) and is_list(params) do
    true = read_only?(sql)
    Views.q(st, sql, params)
  end

  def run({:serves, host}, id, st), do: Pages.serves_in?(st, id, host)
  def run({:has_session, nid}, _id, st) when is_binary(nid), do: has?(st, @entry_sql, nid) or has?(st, @event_sql, nid)

  def run(:mark, id, st), do: mark(id, st)

  def run({:cursor_start, nid}, id, st) when is_binary(nid), do: PageCursor.start(st, id, nid)

  def run({:pull, %PageCursor{topic: id} = c}, id, st),
    do: PoliankaWeb.SessionLive.Transcript.pull_here(%{c | store: st})

  def run({:index, host}, id, st), do: %{serves: Pages.serves_in?(st, id, host), cards: cards(id)}

  def run({:send_on, nid, opts}, id, st) when is_binary(nid), do: Send.on?(nid, here(opts, id, st))

  def run({:send, nid, text, opts}, id, st) when is_binary(nid) and is_binary(text) and is_list(opts),
    do: Send.send(nid, text, Keyword.merge(clean(opts), topic: id, store: st))

  def run(op, id, st) when elem(op, 0) in @writes, do: write(op, id, st)

  defp mark(id, st) do
    view = with {:ok, n} <- Views.seq(st), do: n
    {:ok, [[ev]]} = Views.q(st, "SELECT coalesce(max(seq), 0) FROM events WHERE topic = ?1", [id])
    {view, ev}
  end

  defp write({:answer, aid, answer, opts}, id, st) when is_binary(aid),
    do: Sessions.answer_here(aid, answer, here(opts, id, st))

  defp write({:pick_version, rid, v, opts}, id, st) when is_binary(rid) and is_integer(v),
    do: Sessions.pick_version_here(rid, v, here(opts, id, st))

  defp write({:archive_topic, stop, actor, via}, id, _st) when stop in [true, false, nil],
    do: Ops.archive_here(id, stop, actor, via)

  defp write({:unarchive_topic, actor, via}, id, _st), do: Ops.unarchive_here(id, actor, via)

  defp write({:topic_move_preview, to}, id, _st) when is_binary(to), do: Admin.topic_move_preview(id, to, here: true)
  defp write({:topic_move, to, hash}, id, _st) when is_binary(to), do: Admin.topic_move(id, to, hash, here: true)
  defp write({:topic_move_undo}, id, _st), do: Admin.topic_move_undo(id, here: true)
  defp write({:topic_registry_follow}, id, _st), do: Admin.topic_registry_follow(id, here: true)

  defp write({:topic_move_browse, dir, others}, id, _st),
    do: TopicMove.browse(id, dir, here: true, others: others)

  defp write({:topic_move_request, to, hash}, id, _st) when is_binary(to),
    do: PoliankaWeb.Actions.TopicMove.request(id, to, hash, here: true)

  defp here(opts, id, st), do: Keyword.merge(clean(opts), topic: id, store: st)

  # what a machine passes is options only: the topic and store are this node's
  defp clean(opts), do: Keyword.drop(opts, [:store, :machine, :topic])

  defp topic(fun, args, id, st) do
    true = fun in HomeTopic.funs()
    {rest, opts} = split_opts(args)
    apply(HomeTopic, fun, [id | rest] ++ [Keyword.merge(clean(opts), topic: id, store: st)])
  end

  defp split_opts(args) do
    case List.last(args) do
      opts when is_list(opts) -> {Enum.drop(args, -1), opts}
      _ -> {args, []}
    end
  end

  defp read_only?(sql), do: Regex.match?(~r/\A\s*(SELECT|WITH)\b/i, sql) and not String.contains?(sql, ";")

  defp has?(st, sql, nid), do: match?({:ok, [_]}, Views.q(st, sql, [nid]))

  defp seq(st) do
    case Views.seq(st) do
      {:ok, n} -> n
      _ -> nil
    end
  catch
    kind, reason -> Polianka.Safe.fallback(:node_seq, kind, reason, nil)
  end

  # the topic's open asks, from the node's tables
  defp cards(id) do
    case Polianka.Topic.Tables.select(id, "asks", []) do
      {:ok, rows} -> rows |> Enum.filter(&(&1["status"] == "open")) |> PoliankaWeb.Read.by_created()
      _ -> []
    end
  end
end
