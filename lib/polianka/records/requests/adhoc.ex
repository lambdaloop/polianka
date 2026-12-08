defmodule Polianka.Records.Requests.Auth do
  @moduledoc """
  Who may make an `adhoc` request run (issue 11; NoUnauthorizedRun, NoLiliForDeclared).

  Authority never comes from the request's data (the asker writes it). The owner asks its effects for the policy of
  the ask (`fx.policy/1`, from the topic's declarations, standing grants and approval mode):

    * `:auto` runs; `{:grant, id}` runs for the asking session; `:manager` (a declared ask: the topic's approval
      mode leaves it to its manager) runs when the manager itself asks, else waits for a manager decision;
    * `:lili` waits for Lili (a card). Lili's own ask always runs.

  A decision counts only from `lili`, or from `manager:<sid>` when the policy is `:manager`. A manager decision on
  a `:lili` ask is ignored: that is the mutation `BUG_MANAGER_ANY` of the model, which the regression test catches.
  """

  alias Polianka.Records.Record

  @type policy :: :auto | {:grant, String.t()} | :manager | :lili

  @doc "`{:run, by}` when the ask runs without a decision, else `:wait`."
  def self_run(%Record{writer: w}, policy) do
    case {Record.role(w), policy} do
      {"lili", _} -> {:run, "lili"}
      {_, :auto} -> {:run, "auto"}
      {"session", {:grant, id}} when is_binary(id) and id != "" -> {:run, "grant " <> id}
      {"manager", :manager} -> {:run, "manager"}
      _ -> :wait
    end
  end

  @doc "True when `writer` may decide an ask under `policy`."
  def may_decide?(writer, policy) do
    case Record.role(writer) do
      "lili" -> true
      "manager" -> policy == :manager
      _ -> false
    end
  end

  @doc "True when a Lili card is the way to decide (only `:lili` asks; never a declared one)."
  def needs_card?(policy), do: policy == :lili
end

defmodule Polianka.Records.Requests.Adhoc do
  @moduledoc """
  Owner reconciler for `adhoc` requests: hub actions, write_files, edit_doc, revert_commit (issue 11;
  NoUnauthorizedRun, NoLiliForDeclared, StaleCardNeverBlocks).

  The ask is a request written by the asker (`session:<sid>`, `manager:<sid>`, `lili`); `data`: `action` (one of
  the fixed ops of `World`), `args`. Deciding is separate from running: a decider writes a child request
  `"<id>:ok:<writer>"` (`decide/5`, data `verdict` accept|reject, parent `"adhoc:<id>"`), so every half keeps one
  writer and nobody can take another decider's id. The owner (`node:<topic>`) computes the policy itself
  (`Polianka.Records.Requests.Auth`), runs the ask only when allowed, and until then waits `accepted` with the
  card (`:lili`) or the manager ask (`:manager`) noted in `data`.

  Running is two passes (rule 10): first the step `run` is written (`running`, `data.by`), then the effect runs
  with the request's `effect_key`, so a crash mid-run reruns the same once-only effect, never a second one.
  The card goes when the ask goes final: in the owner's pass, on sender cancel and on topic close (`closed/2`).

  Effects (`state.fx`, default `Polianka.Records.Requests.Adhoc.World`): `policy/1`, `run/2`, `open_card/1`,
  `ask_manager/1`, `close_card/1`.
  """

  use Polianka.Records.Reconciler

  require Logger

  alias Polianka.Records.{Reconciler, Record, Requests, Store}
  alias Polianka.Records.Requests.Auth

  @kind "adhoc"
  @final ~w(done failed cancelled)

  def kind, do: @kind
  def decision_id(id, writer), do: id <> ":ok:" <> writer

  @doc "Ask for an action. `data`: action, args."
  def submit(store, writer, topic, id, data, opts \\ []),
    do: Requests.submit(store, writer, @kind, id, Keyword.merge([topic: topic, data: data], opts))

  @doc """
  Decide an ask as `writer`: `:accept` or `:reject`. The decision id starts with `decision_id(id, writer)`; when
  someone else already wrote that id (squatting), the next free `"<decision_id>:<n>"` is used. `verdict/3` counts
  a decision only when its id starts with its own writer's decision id, so a squatted id decides nothing.
  """
  def decide(store, writer, topic, id, verdict) when verdict in [:accept, :reject] do
    fields = [
      topic: topic,
      parent: @kind <> ":" <> id,
      data: %{"decides" => id, "verdict" => Atom.to_string(verdict)}
    ]

    Enum.reduce_while(1..4, {:error, :id_taken}, fn n, _acc ->
      did = if n == 1, do: decision_id(id, writer), else: decision_id(id, writer) <> ":#{n}"

      case Requests.submit(store, writer, @kind, did, fields) do
        {:error, :id_taken} = e -> {:cont, e}
        other -> {:halt, other}
      end
    end)
  end

  defp own_decision?(%Record{id: did, writer: w}, ask_id), do: String.starts_with?(did, decision_id(ask_id, w))

  @impl true
  def fetch(_key, _state), do: {:ok, :deferred}

  @impl true
  # edge commands filled from the command log (`Requests.Fill`) are answered by the edge, never run or carded here
  def reconcile(%Record{data: %{"via" => "cmd_log"}}, _actual, _state), do: :unchanged

  # by construction: a card is opened only for a `:lili` ask (`Auth.needs_card?/1`, NoLiliForDeclared) and closed in
  # the pass that makes the ask final, on cancel and on topic close (`closed/2`, StaleCardNeverBlocks)
  def reconcile(%Record{} = r, _actual, state) do
    Polianka.Records.Monitors.watch(["NoLiliForDeclared", "StaleCardNeverBlocks"])

    if Requests.acting?(state, @kind, r.topic),
      do: r |> pass(fx(state), Requests.store_of(state)) |> close_card(r, fx(state)),
      else: :unchanged
  end

  defp fx(state), do: Requests.fx(state, __MODULE__.World)

  # the card goes with the ask: closed in the same pass that makes the ask final (StaleCardNeverBlocks)
  defp close_card({:advance, s, why}, ask, fx), do: close_card({:advance, s, why, nil}, ask, fx)

  defp close_card({:advance, s, _, _} = res, ask, fx) when s in @final, do: tap(res, fn _ -> closed(ask, fx) end)
  defp close_card({:error, _} = res, ask, fx), do: tap(res, fn _ -> closed(ask, fx) end)
  defp close_card(res, _ask, _fx), do: res

  @doc "Close the card of a final (or finishing) ask, if it has one. Called by the owner and by `Requests` on cancel/close."
  def closed(%Record{data: %{"card" => c}} = ask, fx) when is_binary(c), do: fx.close_card(ask)
  def closed(_ask, _fx), do: :ok

  # a decision record: the owner notes it (done) and wakes the ask in finish/3
  defp pass(%Record{data: %{"decides" => _}}, _fx, _store), do: {:advance, "done", "decision recorded"}

  # step run was written by this owner (data.by): run the effect once, keyed by effect_key
  defp pass(%Record{state: "running", data: %{"step" => "run", "by" => by}} = ask, fx, _store), do: run(ask, fx, by)

  # the effect started and ends later (`{:started, info}`): ask again; the same effect_key finds the same run
  defp pass(%Record{state: "running", data: %{"step" => "started", "by" => by}} = ask, fx, _store), do: run(ask, fx, by)

  defp pass(%Record{} = ask, fx, store) do
    policy = fx.policy(ask)

    case {verdict(store, ask, policy), Auth.self_run(ask, policy)} do
      {{:reject, by}, _} -> {:advance, "cancelled", "rejected by " <> by}
      {{:accept, by}, _} -> start(ask, "accepted by " <> by)
      {:none, {:run, by}} -> start(ask, by)
      {:none, :wait} -> wait(ask, policy, fx)
    end
  end

  defp start(_ask, by), do: {:advance, "running", "running: " <> by, %{"step" => "run", "by" => by}}

  defp run(ask, fx, by) do
    case fx.run(ask, ask.data["effect_key"]) do
      {:ok, result} -> {:advance, "done", by, %{"result" => result}}
      {:error, e} -> {:error, "run failed: " <> to_string(e)}
      # running elsewhere: noted once; the effect's end writes the result, the next pass is the backstop
      {:started, info} -> started(ask, by, info)
      # the effect's host is not there now (restart, detach): nothing ran, the next pass asks again
      {:retry, why} -> tap(:unchanged, fn _ -> Logger.info("records adhoc #{ask.id}: run later: #{why}") end)
    end
  end

  defp started(%Record{data: %{"step" => "started"}}, _by, _info), do: :unchanged
  defp started(_ask, by, info), do: {:advance, "running", "started: " <> by, %{"step" => "started", "started" => info}}

  defp wait(%Record{state: s}, _policy, _fx) when s in ~w(accepted running), do: :unchanged

  defp wait(ask, policy, fx) do
    if Auth.needs_card?(policy),
      do: waiting(ask, fx.open_card(ask), {"waiting for lili", %{"card" => ask.id}}),
      else: waiting(ask, fx.ask_manager(ask), {"waiting for manager", %{"asked" => "manager", "card" => ask.id}})
  end

  defp waiting(_ask, :ok, {why, data}), do: {:advance, "accepted", why, data}
  defp waiting(_ask, {:error, e}, _), do: {:error, "card not opened: " <> to_string(e)}

  defp waiting(ask, {:retry, why}, _) do
    Logger.info("records adhoc #{ask.id}: card later: #{why}")
    :unchanged
  end

  @doc "The verdict on `ask` from an authorized decider under `policy`: `{:accept | :reject, writer}` or `:none`."
  def verdict(store, %Record{} = ask, policy) do
    store
    |> Store.list(kinds: [@kind], half: "request", parent: Record.ref(ask))
    |> Enum.filter(&decides?(&1, ask, policy))
    |> Enum.sort_by(& &1.seq)
    |> case do
      [%Record{writer: w, data: %{"verdict" => "accept"}} | _] -> {:accept, w}
      [%Record{writer: w} | _] -> {:reject, w}
      [] -> :none
    end
  end

  defp decides?(%Record{} = d, ask, policy) do
    d.data["decides"] == ask.id and d.state != "cancelled" and own_decision?(d, ask.id) and
      Auth.may_decide?(d.writer, policy)
  end

  @impl true
  def finish(item, result, ctx) do
    res = Reconciler.write_result(item, result, ctx)

    with {:ok, %Record{data: %{"decides" => ask_id}, state: "done"}} <- res,
         do: wake_ask(ctx.store, ctx.writer, ask_id)

    res
  end

  # accepted -> running is a store write on the ask, so its runner pass comes right after the decision; the pass
  # then checks the decider again: a decision the policy does not allow leaves the ask `running` with no `run`
  # step, still waiting (only the step `run` runs anything)
  defp touch(store, writer, ask_id),
    do: Store.advance(store, writer, @kind, ask_id, "running", %{reason: "decided again"})

  defp wake_ask(store, writer, ask_id) do
    case Store.get(store, @kind, ask_id, "request") do
      %Record{state: "accepted"} -> Store.advance(store, writer, @kind, ask_id, "running", %{reason: "decided"})
      # an earlier decision woke it but did not count: wake it again (running -> running), the pass decides
      %Record{state: "running", data: %{"step" => "run"}} -> :ok
      %Record{state: "running"} -> touch(store, writer, ask_id)
      _ -> :ok
    end
  end
end

defmodule Polianka.Records.Requests.Adhoc.World do
  @moduledoc """
  Real effects of an ad hoc action. The policy is read from the topic's own config (approval mode, standing
  grants), never from the request. The run is a fixed op table keyed by `data["action"]`; nothing in the request
  names a module or function. An op missing from the table, or not wired yet, fails the request with a reason.
  """

  require Logger

  alias Polianka.Actions.Server
  alias Polianka.Records.Record

  # action -> {module, fun}; called as fun.(ask, effect_key). Old paths are reached below their records gate.
  @ops %{
    "hub_action" => {Server, :run_approved}
  }

  def ops, do: Map.keys(@ops)

  def policy(%Record{topic: topic, writer: w, data: d}) do
    cond do
      grant = grant_for(topic, w, d) -> {:grant, grant}
      manager_mode?(topic) -> :manager
      true -> :lili
    end
  rescue
    e ->
      Logger.warning("records adhoc: policy lookup failed, asking lili: #{Exception.message(e)}")
      :lili
  end

  defp manager_mode?(topic),
    do: Polianka.ApprovalMode.manager_decides?(Polianka.ApprovalMode.for_topic(topic), "action")

  # a standing grant of the topic that covers the asking session; grants with a use budget are left to the old
  # path (their use count lives in the actions runtime), so they never let a request run twice
  defp grant_for(topic, writer, d) do
    with "session" <- Record.role(writer), name when is_binary(name) <- d["action_name"] || d["name"] do
      [_, sid] = String.split(writer, ":", parts: 2)

      topic
      |> Polianka.Broker.Grants.action_grants()
      |> Enum.find_value(fn g ->
        f = g["fields"] || %{}

        if f["max_uses"] == nil and Polianka.Actions.Decl.grant_covers?(g, name, d["args"] || %{}, nil, sid),
          do: g["id"]
      end)
    else
      _ -> nil
    end
  end

  def run(%Record{data: d} = ask, effect_key) do
    with {m, f} <- Map.get(@ops, d["action"], :unknown),
         true <- Code.ensure_loaded?(m) and function_exported?(m, f, 2) do
      apply(m, f, [ask, effect_key])
    else
      :unknown -> {:error, "unknown action #{inspect(d["action"])}"}
      false -> {:error, "action #{d["action"]} has no records run path yet"}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  # one card machinery for both deciders: the actions server routes the card to the manager when the topic's
  # approval mode leaves actions to it (the same rule as policy :manager), else to Lili
  def open_card(%Record{data: %{"action" => "hub_action"}} = r), do: Server.request_card(r)
  def open_card(r), do: {:error, "no card for action #{inspect(r.data["action"])}"}

  def ask_manager(r), do: open_card(r)

  def close_card(%Record{data: %{"action" => "hub_action"}} = r) do
    case Server.close_request_card(r.topic, r.id) do
      :ok -> :ok
      other -> Logger.info("records adhoc #{r.id}: card not closed now: #{inspect(other)}")
    end

    :ok
  end

  def close_card(_r), do: :ok
end
