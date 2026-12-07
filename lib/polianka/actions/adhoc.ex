defmodule Polianka.Actions.Adhoc do
  @moduledoc """
  `hub_action` asks as `adhoc` request records (records mode `"new"`), the actions server's half.

    * a request that would open a card instead writes the request (`submit/3`, in a task: no store call in the
      server) and its reply is `Requests.reply/1` of the record;
    * the record's owner (`Polianka.Records.Requests.Adhoc`, topic node) opens the card here (`open_card/2`,
      idempotent per request id, approve/reject only); an answer on it is a decision written on the record
      (`Polianka.Actions.Cards.answer/3` + `Polianka.Actions.Server.answer/3`), never a run;
    * on approval the owner calls `run_approved/3`: one run per request id (the run and the queued entry carry
      `"request"`), a second call finds it; the run's end writes `Requests.result/6` (in a task).

  One identity end to end: the request id. On reconnect the owner asks again and finds the same card or run; on
  relaunch (server restart) runs and cards come back from the saved state; a run lost with its state is reported
  failed, never started again (the record's step `"started"`).
  """

  require Logger

  import Polianka.Actions.Ctx
  alias Polianka.Actions.{Cards, Decl, Mirror, Runs}
  alias Polianka.Records.Requests
  alias Polianka.Records.Requests.Adhoc, as: Rec

  @kind "adhoc"
  @record_ms 5_000

  @doc "The records store of this topic's requests: `deps.requests_store` (tests), else the topic's store if it runs."
  def store(%{deps: deps, topic: topic}) do
    cond do
      is_map(deps) and deps[:requests_store] ->
        deps[:requests_store]

      is_binary(topic) and Registry.lookup(Polianka.Topic.StoreRegistry, topic) != [] ->
        Polianka.Topic.Stores.via(topic)

      true ->
        nil
    end
  rescue
    _ in ArgumentError -> nil
  end

  @doc """
  Write the ask as a request record when the topic's `adhoc` mode is `"new"`, from a task (store calls never run
  in the server). Returns `{:ok, record}`, `:old` (mode old or shadow, or no store) or `{:error, reason}`.
  """
  def submit(store, topic, c) do
    run_io(fn ->
      if Requests.mode(store, @kind, topic) == "new" do
        data = %{
          "action" => "hub_action",
          "name" => c.name,
          "args" => c.values,
          "summary" => c.summary,
          "why" => c.why,
          "decl_hash" => Decl.decl_hash(c.decl),
          "session" => c.sid,
          "session_name" => c.w.name,
          "mode" => c.w.mode
        }

        Rec.submit(store, "session:" <> to_string(c.sid), topic, new_id("adh"), data)
      else
        :old
      end
    end)
  end

  @doc "Write `fun`'s store calls in a task with a timeout: `{:error, reason}` on a crash, exit or timeout."
  def run_io(fun) do
    t = Task.Supervisor.async_nolink(tasks(), fn -> fun.() end)

    case Task.yield(t, @record_ms) || Task.shutdown(t, :brutal_kill) do
      {:ok, res} -> res
      {:exit, why} -> {:error, {:exit, why}}
      nil -> {:error, :timeout}
    end
  end

  defp tasks do
    if Process.whereis(Polianka.Tasks), do: Polianka.Tasks, else: raise("Polianka.Tasks is not running")
  end

  @doc "The card of request record `ask` (opened once; a second call finds it). `{:ok | {:error, why}, st}`."
  def open_card(st, ask) do
    d = ask.data

    cond do
      Enum.any?(st.cards, fn {_, c} -> c["request"] == ask.id end) ->
        {:ok, st}

      decl = read(st).actions[d["name"]] ->
        w = who(st, d["session"]) || %{name: d["session_name"], mode: d["mode"], manager: false}
        extra = %{"request" => ask.id}
        {_reply, st} = Cards.open_card(st, d["session"], w, decl, d["args"] || %{}, d["summary"], d["why"] || "", extra)
        {:ok, st}

      true ->
        {{:error, "the declaration of #{d["name"]} is gone or invalid in .pi/hub.json"}, st}
    end
  end

  @doc "The request went final: its card, if still open, goes from Lili's list."
  def close_card(st, rid) do
    case Enum.find(st.cards, fn {_, c} -> c["request"] == rid and c["status"] == "open" end) do
      {id, c} ->
        emit(st, "ask.cancelled", c["session"], %{"ask" => id, "reason" => "the request ended"}, "card closed")
        %{st | cards: Map.put(st.cards, id, Map.put(c, "status", "closed"))} |> save()

      nil ->
        st
    end
  end

  @doc """
  Run approved request record `ask` once. `{:started, info}` (running or queued), `{:ok, result}` (ended ok),
  `{:error, why}` (ended otherwise, refused, or its run is gone). Returns `{reply, st}`.
  """
  def run_approved(st, ask, _effect_key) do
    rid = ask.id
    run = Enum.find(st.runs, &(&1["request"] == rid))
    queued = Enum.find(st.queued, &(&1["request"] == rid))

    cond do
      run && run["ended_at"] == nil -> {{:started, %{"run" => run["id"]}}, st}
      run -> {ended_reply(run), st}
      queued -> {{:started, %{"queued" => queued["id"]}}, st}
      ask.data["step"] == "started" -> {{:error, "its run is gone (the actions state was lost); outcome unknown"}, st}
      true -> start(st, ask)
    end
  end

  defp ended_reply(run) do
    if Mirror.verdict(run) == "done",
      do: {:ok, %{"run" => run["id"], "outcome" => run["outcome"]}},
      else: {:error, run["line"] || "run #{run["id"]} #{run["outcome"]}"}
  end

  defp start(st, ask) do
    d = ask.data
    sid = d["session"]
    w = who(st, sid) || %{name: d["session_name"], mode: d["mode"], manager: false}
    card = Enum.find_value(st.cards, fn {id, c} -> if c["request"] == ask.id, do: id end)
    reqs = [%{"sid" => sid, "name" => w.name, "ask" => card}]
    decl = read(st).actions[d["name"]]

    refuse = fn why -> {{:error, why}, Runs.not_run(st, reqs, d["summary"], why, sid)} end

    cond do
      decl == nil -> refuse.("the declaration is gone or invalid in .pi/hub.json")
      Decl.decl_hash(decl) != d["decl_hash"] -> refuse.("its declaration changed after it was asked")
      not Decl.mode_allowed?(decl, w.mode) -> refuse.("it is not available to #{w.mode || "this session"} any more")
      true -> start_valid(st, ask, {sid, w, decl, reqs}, refuse)
    end
  end

  defp start_valid(st, ask, {sid, w, decl, reqs}, refuse) do
    case Decl.validate_args(decl, ask.data["args"]) do
      {:error, es} -> refuse.(Enum.join(es, "; "))
      {:ok, values} -> dispatch(st, ask, {sid, w, decl, values, reqs})
    end
  end

  defp dispatch(st, ask, {sid, w, decl, values, reqs}) do
    how = "request #{ask.id}, #{how(ask)}"
    tag = %{"request" => ask.id}
    live = live_run(st, decl.name)
    behind = if live, do: live, else: st.held && Runs.hold()

    if behind do
      {q, st} = Runs.enqueue(st, sid, w, decl, values, Decl.summary_of(decl, values), how, hd(reqs)["ask"], behind, nil)
      st = %{st | queued: Enum.map(st.queued, &if(&1["id"] == q["id"], do: Map.merge(&1, tag), else: &1))} |> save()
      {{:started, %{"queued" => q["id"]}}, st}
    else
      {run, st} = Runs.start(st, sid, decl, values, how, hd(reqs)["ask"], reqs, tag)
      note(st, sid, "[polianka action] #{run["summary"]} approved (#{how(ask)}); running now (#{run["id"]}).", false)
      {{:started, %{"run" => run["id"]}}, st}
    end
  end

  defp how(ask), do: String.replace_prefix(to_string(ask.data["by"] || ask.reason || "approved"), "accepted by ", "")

  @doc "A run ended: a run of a request writes the request's result (in a task; the owner's next pass is the backstop)."
  def ended(%{topic: topic} = st, %{"request" => rid} = run) when is_binary(rid) do
    case store(st) do
      nil ->
        :ok

      s ->
        verdict = Mirror.verdict(run)
        result = %{"run" => run["id"], "outcome" => run["outcome"]}
        line = run["line"] || verdict

        Task.Supervisor.start_child(tasks(), fn ->
          case Requests.result(s, Requests.owner(topic), {@kind, rid}, verdict, result, line) do
            {:ok, _} -> Logger.info("actions adhoc #{rid}: run #{run["id"]} #{verdict}")
            e -> Logger.warning("actions adhoc #{rid}: result of run #{run["id"]} not written: #{inspect(e)}")
          end
        end)

        :ok
    end
  rescue
    e -> Logger.warning("actions adhoc #{rid}: #{Exception.message(e)}")
  end

  def ended(_st, _run), do: :ok
end
