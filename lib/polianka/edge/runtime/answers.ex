defmodule Polianka.Edge.Runtime.Answers do
  @moduledoc false
  # Moved verbatim from Runtime (step 03): the checks below are disabled for the moved code, split planned in step 16.
  # credo:disable-for-this-file Credo.Check.Readability.MaxLineLength
  # credo:disable-for-this-file Credo.Check.Refactor.CyclomaticComplexity
  # credo:disable-for-this-file Credo.Check.Refactor.ABCSize
  # credo:disable-for-this-file Credo.Check.Refactor.Nesting
  # credo:disable-for-this-file Credo.Check.Refactor.FunctionArity
  # credo:disable-for-this-file Credo.Check.Readability.WithSingleClause
  # credo:disable-for-this-file Credo.Check.Refactor.CondStatements
  # credo:disable-for-this-file Credo.Check.Refactor.MatchInCondition
  # credo:disable-for-this-file Credo.Check.Readability.PreferImplicitTry
  import Polianka.Edge.Runtime.Mirror, only: [row: 2, rows: 1]
  alias Polianka.Edge.Handoff
  alias Polianka.Harness.H
  require Logger
  alias Polianka.Edge.Runtime.Prompts
  import Polianka.Edge.Runtime.Util
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.{AccessAudit, AccessIntents}
  alias Polianka.Edge.Runtime.Hosts
  alias Polianka.Edge.Runtime.Roots
  alias Polianka.Edge.Runtime.Sessions
  @live ~w(starting live)
  # an access or action answer waits this long for the topic's root to start (the root start itself has 30 s)
  @root_wait_ms 35_000

  @doc false
  def safe_info(m, id),
    do:
      (try do
         m.info(id)
       catch
         _, _ -> nil
       end)

  # a hint only (a log line, a scope read, a periodic check): never wait long on a busy session server; nil when it
  # does not answer within ms (default 250 ms)
  @doc false
  def quick_info(m, id, ms \\ 250) do
    if Code.ensure_loaded?(m) and function_exported?(m, :info, 2),
      do:
        (try do
           m.info(id, ms)
         catch
           _, _ -> nil
         end),
      else: safe_info(m, id)
  end

  @doc false
  def broker_card?(st, id) when is_binary(id) do
    String.starts_with?(id, "br") and
      try do
        Polianka.Broker.get(st.o[:broker] || Polianka.Broker, id) != nil
      catch
        :exit, _ -> false
      end
  end

  def broker_card?(_, _), do: false

  @doc false
  def answer_ask(c, a, st) do
    with_live(c, st, fn s ->
      text = Prompts.answer_text(a)
      m = Runtime.mod(st)
      root = st.roots[s["topic"]]
      ask = Map.merge(%{"id" => a["ask"], "session" => s["id"]}, a["ask_record"] || %{})
      kids = routing_children(rows(st), s["topic"])
      # an action card is owned by the topic's Actions.Server (its outcome is the one message);
      # any other ask (not open there) takes the normal answer path
      actions = Hosts.actions(s["topic"])
      # a missing actor is never a human approval (a delegated answer carries args.actor "manager")
      by =
        if(Sessions.delegated?(a) and not Sessions.human_actor?(c),
          do: "manager",
          else: c["actor"] || a["actor"] || a["by"] || "unknown"
        )

      by = if by == "lili", do: "human", else: by

      Runtime.run(st, fn ->
        case is_pid(actions) && action_answer(actions, a, by) do
          :ok ->
            :ok

          {:error, e} when e in [:not_human, :unknown_option, :decision_not_written] ->
            Logger.warning("edge runtime: action answer #{a["ask"]} rejected: #{e}")

          _ ->
            # the store closes this ask below: the actions server's copy must stop counting it as waiting
            if is_pid(actions), do: Polianka.Actions.Server.card_closed(actions, a["ask"])
            answer_or_hold(st, m, s, root, ask, text, a, kids)
        end
      end)
    end)
  end

  @doc false
  def action_answer(pid, a, by) do
    Polianka.Actions.Server.answer(pid, a["ask"], %{
      "by" => by,
      "via" => a["via"],
      "option" => a["option"] || a["answer"],
      "text" => a["text"]
    })
  catch
    :exit, _ -> :error
  end

  @doc """
  C31 (TS restartPending): the topic's sessions for `AskRouting`, each with `restart_pending`
  while an access change waits for its turn to end (the answer is held until the restart).
  """
  def routing_children(sessions, topic),
    do:
      sessions
      |> Map.values()
      |> Enum.filter(&(&1["topic"] == topic))
      |> Map.new(&{&1["id"], %{"restart_pending" => &1["access_pending_restart"] == true}})

  @doc false
  def deliver_answer(m, s, root, ask, text, a, kids) do
    if handler_kind?(ask),
      do: route_handler(m, s, root, ask, text, a, kids),
      else: route_text(m, s, root, ask, text, a, kids)
  end

  @hold_poll_ms 2_000
  @hold_max_ms 24 * 60 * 60 * 1000

  # an access or action answer is written down first (AccessIntents), marked delivered once a root took it and settled
  # applied or failed by apply_root_handler: an answer given while the topic is detached, or cut off by an edge restart,
  # is replayed by replay_intents/1 instead of lost.
  # With no root that can start (its topic's jcode is not attached yet) it is held and applied when a root comes up:
  # the hold polls the edge for the topic's root until one is live or it expires
  defp answer_or_hold(st, m, s, root, ask, text, a, kids) do
    if handler_kind?(ask) do
      AccessIntents.record(%{"ask" => ask, "text" => text, "a" => a, "topic" => s["topic"], "session" => s["id"]})
      root = handler_root(st, s, root, ask)
      deliver = &take_intent(deliver_answer(m, s, &1, ask, text, a, kids), ask)

      if live_root?(root),
        do: deliver.(root),
        else: hold_answer(Map.get(st, :server), s["topic"], ask, deliver, name: {AccessIntents, ask["id"]})
    else
      deliver_answer(m, s, root, ask, text, a, kids)
    end
  end

  # the root took the answer (anything but a refusal): the intent is delivered, its grant is applied later
  defp take_intent(r, ask) do
    unless r == :error or match?({:error, _}, r), do: AccessIntents.delivered(ask["id"])
    r
  end

  @doc """
  The topic edge started or its jcode attached: hand every answered-but-not-applied access card of this topic to a
  root (held until one is live, like a fresh answer). A card whose session is gone or older than a day is settled as
  failed and reported in the audit log.
  Returns the number of intents replayed.
  """
  def replay_intents(st) do
    m = Runtime.mod(st)

    Enum.count(AccessIntents.pending(st.topic), fn i ->
      ask = i["ask"] || %{}
      s = row(st, i["session"])
      stale? = System.os_time(:second) - (i["at"] || 0) > div(@hold_max_ms, 1000)

      cond do
        s == nil or stale? ->
          AccessAudit.failed(i["session"], ask["id"], if(s == nil, do: "session gone", else: "answer older than a day"))
          false

        true ->
          kids = routing_children(rows(st), st.topic)
          deliver = &take_intent(deliver_answer(m, s, &1, ask, i["text"], i["a"] || %{}, kids), ask)
          hold_answer(Map.get(st, :server), st.topic, ask, deliver, name: {AccessIntents, ask["id"]}) == :ok
      end
    end)
  end

  @doc false
  def hold_answer(edge, topic, ask, deliver, opts \\ []) do
    poll = Keyword.get(opts, :poll_ms, @hold_poll_ms)
    max = Keyword.get(opts, :max_ms, @hold_max_ms)
    name = Keyword.get(opts, :name)

    Logger.warning(
      "edge runtime: #{ask["irreversible_class"]} answer to #{ask["id"]} held: no live root for topic #{inspect(topic)} yet; it is applied when the topic's jcode attaches"
    )

    Task.Supervisor.start_child(Polianka.Tasks, fn ->
      # one hold per card: a replay finds the live hold of the same card and leaves it be
      if name == nil or :global.register_name(name, self()) == :yes,
        do: await_root(edge, topic, ask, deliver, 0, poll, max)
    end)

    :ok
  end

  defp await_root(edge, topic, ask, deliver, waited, poll, max) do
    case root_now(edge, topic) do
      pid when is_pid(pid) ->
        deliver.(pid)

      _ when waited >= max ->
        Logger.error(
          "edge runtime: #{ask["irreversible_class"]} answer to #{ask["id"]} dropped: no root for topic #{inspect(topic)} in #{div(max, 1000)} s"
        )

        {:error, :no_root}

      _ ->
        receive do
        after
          poll -> :ok
        end

        await_root(edge, topic, ask, deliver, waited + poll, poll, max)
    end
  end

  defp root_now(edge, topic) do
    if is_pid(edge) do
      case catch_exit(fn -> GenServer.call(edge, {:root_for_answer, topic}, @root_wait_ms) end) do
        pid when is_pid(pid) -> pid
        _ -> nil
      end
    end
  end

  # an access or action answer goes to the topic root's handlers only; without a live root it is refused and
  # logged, never sent to the session as plain text (that is how an approved grant was lost before)
  defp route_handler(m, s, root, ask, text, a, kids) do
    if live_root?(root) do
      route_root(m, s, root, ask, text, a, kids)
    else
      Logger.error(
        "edge runtime: #{ask["irreversible_class"]} answer to #{ask["id"]} for #{s["id"]} not delivered: no live root for topic #{inspect(s["topic"])}"
      )

      {:error, :no_root}
    end
  end

  defp route_text(m, s, root, ask, text, a, kids) do
    case catch_exit(fn -> answer_ref(m, s["id"], text, ask) end) do
      :ok ->
        :ok

      _ when is_pid(root) ->
        route_root(m, s, root, ask, text, a, kids)

      _ ->
        case catch_exit(fn -> m.send_message(s["id"], text) end) do
          :error -> Logger.error("edge runtime: answer to #{ask["id"]} for #{s["id"]} lost: session not reachable")
          r -> r
        end
    end
  end

  # TS deliverAnswer: the root routes it (manager: follow-up/steer, child, held, handlers); a refusal or a root
  # that died is logged, never silent
  defp route_root(m, s, root, ask, text, a, kids) do
    ctx = %{children: kids, manager_idle: Roots.idle?(m, s["id"])}

    case catch_exit(fn -> Polianka.Root.Server.deliver_answer(root, ask, text, a, ctx) end) do
      {:error, e} ->
        Logger.error("edge runtime: root refused answer #{ask["id"]} for #{s["id"]}: #{inspect(e)}")
        {:error, e}

      :error ->
        Logger.error("edge runtime: root for answer #{ask["id"]} for #{s["id"]} is down")
        {:error, :root_down}

      route ->
        route
    end
  end

  # an access or action answer needs a live root: when the topic's root is not live, the edge starts it (or waits
  # for its start) and the answer goes to that root; nil when no root can start
  defp handler_root(st, s, root, ask) do
    if handler_kind?(ask) and not live_root?(root),
      do: root_for_answer(st, s["topic"]),
      else: root
  end

  defp root_for_answer(st, topic) do
    case Map.get(st, :server) do
      edge when is_pid(edge) ->
        case catch_exit(fn -> GenServer.call(edge, {:root_for_answer, topic}, @root_wait_ms) end) do
          pid when is_pid(pid) -> pid
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp handler_kind?(ask), do: ask["irreversible_class"] in ["access", "action"]

  defp live_root?(root), do: is_pid(root) and Process.alive?(root)

  # bugs.md #6: the answer names its card (and the tool call the card came from), so it resolves only
  # that pending question; a host module without answer/3 (test fakes) keeps the old call
  @doc false
  def answer_ref(m, sid, text, ask) do
    Code.ensure_loaded(m)

    if function_exported?(m, :answer, 3),
      do: m.answer(sid, text, ask["call_id"] || ask["id"]),
      else: m.answer(sid, text)
  end

  # ------------------------------------------------------------ helpers

  @doc false
  def with_live(c, st, f) do
    sid = sid(c)

    case row(st, sid) do
      nil ->
        {err("unknown session #{inspect(sid)}"), st}

      %{"status" => s} when s not in @live ->
        {err("session #{sid} is #{s}"), st}

      s ->
        f.(s)
        {ok(%{"session" => sid}), st}
    end
  end

  @doc false
  def catch_exit(f) do
    f.()
  catch
    :exit, _ -> :error
  end

  @doc false
  def handoff_step(st, sid, f) do
    case row(st, sid) do
      %{} = s ->
        h0 = Handoff.get(s)
        {h, acts} = f.(h0)

        if h == h0 and acts == [],
          do: st,
          else: Enum.reduce(acts, Runtime.update(st, sid, %{"handoff" => h}), &handoff_act(&2, sid, &1))

      _ ->
        st
    end
  end

  @doc false
  def handoff_act(st, sid, {:resolved, outcome}) do
    Runtime.publish(st, row(st, sid), "session.handoff", %{"outcome" => outcome})
    st
  end

  def handoff_act(st, sid, {:prep, text}) do
    m = Runtime.mod(st)
    if Roots.live?(st, sid), do: Runtime.run(st, fn -> Runtime.custom_send(m, sid, text, true) end)
    st
  end

  def handoff_act(st, sid, {:switch, note, quality}) do
    s = row(st, sid)
    h = Handoff.get(s)
    k = (h["k"] || 0) + 1
    m = Runtime.mod(st)

    if Roots.live?(st, sid) do
      kick = Handoff.kickoff(s["name"] || sid, sid, k, note)

      Runtime.run(st, fn ->
        m.request(sid, H.clear())
        m.send_message(sid, kick)
      end)
    end

    Runtime.publish(st, s, "session.handoff", %{
      "outcome" => "done",
      "k" => k,
      "note" => note,
      "quality" => quality,
      "trigger" => h["trigger"],
      "approved" => h["approved"]
    })

    Runtime.update(st, sid, %{"handoff" => Handoff.finished(h)})
  end

  # a message for a session: ordered per session and retried while its server is briefly gone
  # (relaunch, hot reload); fire-and-forget run/2 lost these on :noproc
  @doc false
  def deliver(st, sid, f, opts \\ []) do
    if st.o[:deliver] == :inline or Polianka.Edge.Delivery.deliver(sid, f, opts) == :no_supervisor,
      do: Runtime.run(st, f)

    :ok
  end
end
