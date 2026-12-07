defmodule Polianka.TopicLink.HomeRec do
  @moduledoc """
  Owner of the `topic_home` record on a topic node (lane H, spec c10 rule 10 and the `HANDOFF_WAIT` rule of
  `recs.qnt`): where a topic runs, and the handoff when it moves from machine A to machine B.

  The wanted half (`id` = topic, written by Lili or the hub) says `data: %{"home" => host, "from" => previous_host}`;
  every move is a new version. The seen half is written by the topic node of whichever machine acts, always at the
  wanted version it read, with `data: %{"home" => that_host}`:

    * not the home, and the `from` of this version (the old home): block starts, stop every session once, and when
      nothing runs or starts any more write seen `"released"` (`canRelease`). Until then seen `"pending"`.
    * the home: start only once the old home's `"released"` is in the seen half at this version (or there is no old
      home). Then allow starts and write seen `"running"`. Waiting writes nothing, so the old home's answer is never
      overwritten.
    * any other machine: block starts and stop anything that still runs there; write nothing.
    * wanted `"ending"`: the home stops everything and writes seen `"gone"`.

  `may_start?/2` is the start gate (`Polianka.Topic.Owner.start_allowed?/1`): in mode `new` a machine may start the
  topic only while the stored seen says it runs here at the current wanted version. It reads the local store, so it
  works with the hub down and survives a restart that dropped the node-local marks.

  Modes (`Polianka.Records.Switch`, kind `topic_home`): `old` does nothing, `shadow` decides and records what it
  would do against today's gate (`Polianka.Records.Shadow`) without acting or writing, `new` acts and writes.

  State (runner `:state`): `%{host:, world:, store:}`; `world` is a `Polianka.TopicLink.HomeWorld` module or
  `{module, arg}` (then every callback gets `arg` first); defaults: this host, `HomeWorld`, `Polianka.EventStore`.
  """
  use Polianka.Records.Reconciler

  require Logger

  alias Polianka.Migrate.Flip
  alias Polianka.Records.{Reconciler, Record, Shadow, Store, Switch}
  alias Polianka.TopicLink.{Catalog, HomeBackfill, HomeWorld}

  @kind "topic_home"

  @doc "The record kind this reconciler owns."
  def kind, do: @kind

  @impl true
  def fetch({@kind, topic}, state), do: {:ok, world(state, :facts, [topic])}

  @impl true
  def reconcile(%{wanted: nil}, _actual, _state), do: :skip
  def reconcile(_pair, {:error, why}, _state), do: {:error, "cannot read sessions: " <> why}

  def reconcile(%{wanted: w} = pair, {:ok, facts}, state) do
    case mode(state, w.id) do
      "new" -> act(pair, facts, state)
      "shadow" -> shadow(pair, facts, state)
      _old -> :skip
    end
  end

  @impl true
  def finish(_item, :skip, _ctx), do: {:ok, :unchanged}
  def finish(_item, {:wait, _reason}, _ctx), do: {:ok, :unchanged}
  def finish(item, result, ctx), do: Reconciler.write_result(item, result, ctx)

  @doc """
  The pure decision for one pass: `{action, result}` where `action` is `:allow`, `:block` or `:stop` (what
  the machine must do) and `result` the `Polianka.Records.Reconciler` result to record. No side effects.
  """
  def decide(%{wanted: w, seen: s}, facts, me) do
    data = w.data || %{}
    idle? = facts.daemons == 0 and facts.starting == 0 and not facts.child
    ctx = %{w: w, s: s, facts: facts, me: me, idle?: idle?, home: data["home"], from: data["from"]}

    cond do
      Record.ending?(w) -> ending(ctx)
      ctx.home == me -> new_home(ctx)
      ctx.from == me -> old_home(ctx)
      idle? -> {:block, :skip}
      true -> {:stop, :skip}
    end
  end

  defp ending(%{home: me, me: me, idle?: true}),
    do: {:block, {:seen, "gone", "topic ended, nothing runs on #{me}", mine(me)}}

  defp ending(%{home: me, me: me} = c), do: stop_once(c.w, c.s, c.facts, me, "topic ended")
  defp ending(_c), do: {:block, :skip}

  defp new_home(%{w: w, s: s, me: me} = c) do
    cond do
      not ready?(w, s, me) -> {:block, {:wait, "waiting for #{c.from} to release the topic"}}
      closed?(w) -> closed_home(c)
      seen_at?(w, s, "running", me) -> {:allow, :skip}
      true -> {:allow, {:seen, "running", "runs on #{me}", mine(me)}}
    end
  end

  defp old_home(%{w: w, s: s, me: me, home: home} = c) do
    cond do
      seen_at?(w, s, "released", me) or Enum.any?(~w(running closed pending), &seen_at?(w, s, &1, home)) ->
        {:block, :skip}

      c.idle? ->
        {:block, {:seen, "released", "stopped on #{me} for the move to #{home}", mine(me)}}

      true ->
        stop_once(w, s, c.facts, me, "moving to #{home}")
    end
  end

  # close_topic: the home stops everything once and writes seen "closed"; nothing starts until a reopen
  defp closed_home(%{w: w, s: s, me: me} = c) do
    cond do
      seen_at?(w, s, "closed", me) -> {:block, :skip}
      c.idle? -> {:block, {:seen, "closed", "topic closed, nothing runs on #{me}", mine(me)}}
      true -> stop_once(w, s, c.facts, me, "topic closed")
    end
  end

  defp closed?(w), do: (w.data || %{})["open"] == false

  # the new home may start: no old home, it is the old home itself (a cancelled move), or the old home released
  # this version, or this machine already wrote this version (running, closed, or stopping for a close: it was ready)
  defp ready?(w, s, me) do
    from = (w.data || %{})["from"]

    from in [nil, me] or seen_at?(w, s, "released", from) or
      Enum.any?(~w(running closed pending), &seen_at?(w, s, &1, me))
  end

  defp seen_at?(w, s, state, host),
    do: s != nil and s.seen_version == w.version and s.state == state and (s.data || %{})["home"] == host

  # rule 5: the stop is started once per wanted version; the pending seen remembers it
  defp stop_once(w, s, facts, me, why) do
    n = facts.daemons + facts.starting
    note = Map.merge(mine(me), %{"stopping" => w.version})
    started? = s != nil and s.state == "pending" and (s.data || %{})["stopping"] == w.version
    action = if started?, do: :block, else: :stop
    {action, {:pending, "#{why}: stopping #{n} session(s) on #{me}", note}}
  end

  defp mine(me), do: %{"home" => me}

  defp act(pair, facts, state) do
    {action, result} = decide(pair, facts, host(state))
    topic = pair.wanted.id

    case action do
      :allow -> world(state, :allow, [topic])
      :block -> world(state, :block, [topic])
      :stop -> stop(state, topic)
    end

    result
  end

  defp stop(state, topic) do
    world(state, :block, [topic])
    world(state, :stop, [topic])
  end

  # shadow: decide, compare "may start here" with today's gate, act on nothing, write nothing
  defp shadow(pair, facts, state) do
    {action, _result} = decide(pair, facts, host(state))
    topic = pair.wanted.id
    old = %{start_allowed: Polianka.Topic.Owner.local?(topic)}
    Shadow.compare(@kind, topic, old, %{start_allowed: action == :allow})
    :skip
  end

  @doc """
  The start gate for `topic` on `host` (default this machine) in mode `new`: true only while the seen half says the
  topic runs here at the current wanted version. Modes `old` and `shadow`, or no wanted record: true (today's
  rules decide). A store that cannot be read: true (today's behaviour; the marks still gate). A store that is not up
  yet (`:noproc`, a node starting before its event store registers) is not ready: true, the old path, logged once
  at debug rather than as a failed read.
  """
  def may_start?(topic, opts \\ []) do
    # where the topic's records live: the core store on the hub, topic.db on a topic node (the link pulls this
    # owner-addressed kind there); a default of Polianka.EventStore left every node gate on the old path
    store = Keyword.get_lazy(opts, :store, fn -> Polianka.Topic.Store.name(topic) end)
    me = Keyword.get(opts, :host) || Flip.host()

    if Switch.mode(store, @kind, topic) == "new" do
      case Store.pair(store, @kind, topic) do
        %{wanted: nil} -> true
        %{wanted: w, seen: s} -> gate?(w, s, me)
      end
    else
      true
    end
  rescue
    e ->
      msg = Exception.message(e)

      if no_store?(msg),
        do: store_not_ready(topic, msg),
        else: Logger.warning("topic_home gate for #{topic} could not read the store: #{msg}")

      true
  catch
    :exit, why ->
      if no_store?(inspect(why)), do: store_not_ready(topic, inspect(why))
      true
  end

  # the store is not up yet: the gate falls back to the old path; said once per node (debug), not per call
  defp store_not_ready(topic, why) do
    key = {__MODULE__, :store_not_ready_logged}

    unless :persistent_term.get(key, false) do
      :persistent_term.put(key, true)
      Logger.debug("topic_home gate for #{topic}: store not ready (#{why}), old path")
    end

    :ok
  end

  # runs here at this version, or was just reopened here: the seen still says "closed" or "running" by this
  # machine at an older version and the reopen left no old home to wait for. The latter lets the attach that
  # reopened the topic start it before the node's next pass.
  defp gate?(w, s, me) do
    d = w.data || %{}

    not Record.ending?(w) and not closed?(w) and d["home"] == me and
      (seen_at?(w, s, "running", me) or (d["from"] == nil and reopened?(s, me)))
  end

  defp reopened?(s, me), do: s != nil and s.state in ["closed", "running"] and (s.data || %{})["home"] == me

  @doc """
  `close_topic` in mode `new`: a new wanted version with `"open" => false` (an unfinished move fails; its old
  home still releases before the home counts as closed). `"from"` is dropped once the home passed its handoff.
  The home stops the topic and writes seen `"closed"`; `may_start?/2` is false until `open/3`. Not `Polianka.Records.Store.finish/5`: ending cannot be undone and a topic reopens. No-op (`:ok`)
  in modes `old` and `shadow`, with no record, an ending record or an already closed one, and when no records
  store runs (`:noproc`).
  """
  def close(store, writer, topic), do: set_open(store, writer, topic, false)

  @doc "Reopen a closed topic (the next attach): a new wanted version with `\"open\" => true`. No-op otherwise."
  def open(store, writer, topic), do: set_open(store, writer, topic, true)

  defp set_open(store, writer, topic, open?) do
    with "new" <- Switch.mode(store, @kind, topic),
         %{wanted: %Record{} = w, seen: s} <- Store.pair(store, @kind, topic),
         false <- Record.ending?(w),
         true <- closed?(w) == open? do
      home = (w.data || %{})["home"]
      # keep the old home only while the home has not passed its handoff at this version (it still must release)
      passed? = seen_at?(w, s, "running", home) or seen_at?(w, s, "closed", home)
      merge = Map.merge(%{"open" => open?}, if(passed?, do: %{"from" => nil}, else: %{}))

      case Store.want(store, writer, @kind, topic, %{merge: merge, expect: w.version}) do
        {:ok, _} -> :ok
        {:error, why} -> {:error, why}
      end
    else
      _ -> :ok
    end
  rescue
    e -> if no_store?(Exception.message(e)), do: :ok, else: {:error, Exception.message(e)}
  catch
    :exit, why -> if no_store?(inspect(why)), do: :ok, else: {:error, why}
  end

  # no records store running (a node or a test without the event store): nothing to close or open, quietly
  defp no_store?(text), do: String.contains?(text, ":noproc")

  @doc """
  The stored home of `topic` once `topic_home` is switched `new` for it: the wanted `"home"`, or nil (mode `old` or
  `shadow`, no record, an ending record, or a store that cannot be read; callers keep today's answer).
  """
  def home(store, topic) do
    with "new" <- Switch.mode(store, @kind, topic),
         %Record{} = w <- Store.get(store, @kind, topic, "wanted"),
         false <- Record.ending?(w) do
      (w.data || %{})["home"]
    else
      _ -> nil
    end
  catch
    kind, reason -> Polianka.Safe.fallback(:home_rec_home, kind, reason, nil)
  end

  @doc """
  The hub's verdict on a topic node's `hello` (`Polianka.TopicLink.Hub`), c13 rule 5: the link mode comes from
  `Polianka.Records.Switch.link_mode/4` with the hello's caps, so a node that cannot read `topic_home` stays `old`.

    * `old`: today's `Polianka.TopicLink.Catalog.reconcile/4`.
    * `shadow`: today's verdict, and a difference with the records' verdict is logged (`Polianka.Records.Shadow`).
    * `new`: accept iff the hello's home is the wanted home (or the old home of a handoff the new home has not
      finished: it must still reach the hub to report `"released"`); any other home is `not_home`. An accepted
      home is mirrored into the owner catalog so a rollback finds it current (the old home of a handoff is not: the
      catalog moves when the move is done). No wanted record (a topic created on
      a node, not backfilled yet): today's verdict.

  Returns `:accept` or `{:nack, reason, text}`.
  """
  def hello_verdict(store, topic, hello, last_seq) do
    case Switch.link_mode(store, @kind, topic, hello["caps"]) do
      "new" ->
        case records_verdict(store, topic, hello) do
          :none -> Catalog.reconcile(store, topic, hello, last_seq)
          :accept -> mirror(store, topic, hello["home"])
          :handing_over -> :accept
          nack -> nack
        end

      "shadow" ->
        old = Catalog.reconcile(store, topic, hello, last_seq)
        new = records_verdict(store, topic, hello)
        if new != :none, do: Shadow.compare(@kind, topic, %{hello: verdict_tag(old)}, %{hello: verdict_tag(new)})
        old

      _ ->
        Catalog.reconcile(store, topic, hello, last_seq)
    end
  end

  defp records_verdict(store, topic, hello) do
    case Store.pair(store, @kind, topic) do
      %{wanted: %Record{} = w, seen: s} ->
        if Record.ending?(w), do: :none, else: home_verdict(w, s, hello["home"])

      _ ->
        :none
    end
  end

  defp home_verdict(w, s, host) do
    d = w.data || %{}
    handing_over? = d["from"] == host and not seen_at?(w, s, "running", d["home"])

    cond do
      host == d["home"] -> :accept
      is_binary(host) and handing_over? -> :handing_over
      true -> {:nack, "not_home", "this topic lives on #{d["home"]}"}
    end
  end

  defp verdict_tag({:nack, reason, _}), do: reason
  defp verdict_tag(:handing_over), do: :accept
  defp verdict_tag(v), do: v

  defp mirror(store, topic, host) do
    case HomeBackfill.mirror(store, topic, to: host) do
      {:ok, _} -> :accept
      {:error, _} -> {:nack, "unsupported", "the hub could not record the owner"}
    end
  end

  defp mode(state, topic), do: Switch.mode(store(state), @kind, topic)

  defp store(state), do: (is_map(state) && state[:store]) || Polianka.EventStore
  defp host(state), do: (is_map(state) && state[:host]) || Flip.host()

  defp world(state, fun, args) do
    case (is_map(state) && state[:world]) || HomeWorld do
      {mod, arg} -> apply(mod, fun, [arg | args])
      mod -> apply(mod, fun, args)
    end
  end
end
