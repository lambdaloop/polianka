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
  alias Polianka.Edge.Runtime.Hosts
  alias Polianka.Edge.Runtime.Roots
  alias Polianka.Edge.Runtime.Sessions
  @live ~w(starting live)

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

          {:error, e} when e in [:not_human, :unknown_option] ->
            Logger.warning("edge runtime: action answer #{a["ask"]} rejected: #{e}")

          _ ->
            deliver_answer(m, s, root, ask, text, a, kids)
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
    begin = fn ->
      handler? = ask["irreversible_class"] in ["access", "action"]
      # the session may be gone (restart): an exit falls back to the root route / a message
      case if(handler? and is_pid(root), do: :route, else: catch_exit(fn -> answer_ref(m, s["id"], text, ask) end)) do
        :ok ->
          :ok

        # TS deliverAnswer: routed by the topic root (manager: follow-up/steer, child, held, handlers)
        _ when is_pid(root) ->
          Polianka.Root.Server.deliver_answer(root, ask, text, a, %{
            children: kids,
            manager_idle: Roots.idle?(m, s["id"])
          })

        _ ->
          case catch_exit(fn -> m.send_message(s["id"], text) end) do
            :error -> Logger.error("edge runtime: answer to #{ask["id"]} for #{s["id"]} lost: session not reachable")
            r -> r
          end
      end
    end

    begin.()
  end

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
