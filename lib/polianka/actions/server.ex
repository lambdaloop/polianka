defmodule Polianka.Actions.Server do
  @moduledoc """
  Topic actions runtime, port of `ext/src/runtime/actionsrt.ts` (D71). One per topic root.

  A session requests a declared action of the topic repo's `.pi/hub.json`; the request either
  joins the live run with the same args, joins a queued one, points at its open card, runs at
  once (`approve: auto`, or a standing human grant covers it), queues behind a live run of the
  same action, or opens an action card (an `ask.created` with `action_req` + `gate`). Lili's
  answer comes back through `answer/3`.

  Restart safety (idempotency): the run record is persisted with `state: "running"` before the
  command starts. A server that comes back (server, node or sandbox restart) finds it still
  running while its child is gone (the runner is linked, MuonTrap kills the command with it) and
  closes it with one final verdict, failed with reason "child gone (...)": it never runs an
  action twice, and the next queued run of that name starts. Requests may carry an idempotency
  `key` (the tool call id); a repeated key gets the first reply back.

  `restart_root` (B63/B68, TS actionsrt.ts): after a good run the `restart_root` dep relaunches
  the topic's manager once (its session daemons hot-swap to a new binary on their own when
  idle, so `restart_hosts` stays a log note). While the manager relaunch is pending
  (`hold/2`), an auto/granted request or an approved card is queued behind the restart and
  starts when it is released, never killed by it; held entries survive a node restart.

  Everything outside the runtime is a dep (all optional, see `@default_deps`):
  `emit.(type, node, payload, takeaway)`, `note.(sid, text, wake?)`, `manager_line.(sid, text)`,
  `post.(attrs, session) -> post id | nil`, `who.(sid) -> %{name, mode, manager} | nil`,
  `grants.() -> [grant]`, `create_grant.(attrs) -> id | nil`, `exec`, `sleep`, `now_ms`, `env`,
  `log`.
  """
  use GenServer
  alias Polianka.Actions.{Adhoc, Cards, Ctx, Decl, HubRelease, Landed, Request, Runs}
  alias Polianka.Persist.Latest
  import Polianka.Actions.Ctx, only: [save: 1]
  require Logger

  @vsn 4

  # vsn 4: gone_grace_ms added (a vsn 3 struct lacks the key; migrate/1 fills its default)
  # vsn 3: struct (vsn 2 was a plain map with the same fields; `wr` is the Latest writer, set by the first save)
  defmodule State do
    @moduledoc false
    @enforce_keys [:repo, :file, :dev_dir, :deps]
    defstruct [
      :repo,
      :file,
      :dev_dir,
      :root_sid,
      :topic,
      :deps,
      :wr,
      runs: [],
      queued: [],
      cards: %{},
      grant_uses: %{},
      keys: [],
      live: %{},
      tasks: %{},
      held: false,
      hold_release_ms: 3_000,
      handoff_poll_ms: 2_000,
      handoff_wait_ms: 600_000,
      # a forwarded run core has no record of is asked about this long after its start before it is failed
      gone_grace_ms: 30_000
    ]
  end

  @doc "Options an action card accepts."
  defdelegate answer_options, to: Cards

  # ------------------------------------------------------------------ API

  @doc """
  opts: `repo` (root folder; `.pi/hub.json` is read fresh every request), `rt_dir` (actions.json),
  `dev_dir` (logs under `actions/`), `root_sid`, `name`, `deps`.
  """
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc "hub_action{name,args,why,supersedes}. Replies `{:ok, %{text, details, terminate}}` | `{:error, code, msg}`."
  def request(s, sid, params, key \\ nil), do: call(s, {:request, sid, params, key})

  @doc "hub_action_cancel{id, reason}."
  def cancel(s, sid, params), do: call(s, {:cancel, sid, params})

  @doc """
  Lili's answer to an action card (`ans`: `%{\"option\", \"text\"}`). On the card of an `adhoc` request record the
  answer is a decision written on the record here, in the caller (never in the server): `:ok`, or
  `{:error, :decision_not_written}` with the card left open.
  """
  def answer(s, ask_id, ans) do
    case call(s, {:answer, ask_id, ans}) do
      {:decide, store, topic, rid, writer, verdict} -> decide(s, {ask_id, ans}, store, {topic, rid, writer, verdict})
      other -> other
    end
  end

  defp decide(s, {ask_id, ans}, store, {topic, rid, writer, verdict}) do
    res =
      if store,
        do: Polianka.Records.Requests.Adhoc.decide(store, writer, topic, rid, verdict),
        else: {:error, :no_store}

    case res do
      {:ok, _} ->
        Logger.info("actions adhoc #{rid}: #{verdict} by #{writer} (card #{ask_id})")
        cast(s, {:request_answered, ask_id, ans})

      e ->
        Logger.warning("actions adhoc #{rid}: decision of card #{ask_id} not written: #{inspect(e)}")
        {:error, :decision_not_written}
    end
  catch
    :exit, why ->
      Logger.warning("actions adhoc #{rid}: decision of card #{ask_id} not written: #{inspect(why, limit: 5)}")
      {:error, :decision_not_written}
  end

  @doc """
  The `adhoc` record owner's effects (`Polianka.Records.Requests.Adhoc.World`), on the actions server of the
  record's topic. `{:retry, why}` when that server is not there (the owner's next pass asks again).
  """
  def run_approved(%Polianka.Records.Record{} = ask, effect_key),
    do: owner_call(ask.topic, {:run_approved, ask, effect_key})

  @doc "Open (once) the card of request record `ask`: `:ok`, `{:error, why}` or `{:retry, why}`."
  def request_card(%Polianka.Records.Record{} = ask), do: owner_call(ask.topic, {:request_card, ask})

  @doc "Close the open card of request `rid` of `topic`, if any."
  def close_request_card(topic, rid), do: owner_call(topic, {:close_request_card, rid})

  defp owner_call(topic, msg) do
    case Polianka.Edge.Runtime.Hosts.actions(topic) do
      pid when is_pid(pid) ->
        case GenServer.call(pid, msg, call_timeout()) do
          {:error, "unavailable", why} -> {:retry, why}
          reply -> reply
        end

      _ ->
        {:retry, "no actions server for #{topic}"}
    end
  catch
    :exit, why -> {:retry, "actions server: #{inspect(why, limit: 5)}"}
  end

  @doc "The ask store closed card `ask_id` outside `answer/3` (a timed-out answer): it stops counting as waiting."
  def card_closed(s, ask_id), do: GenServer.cast(s, {:card_closed, ask_id})

  @doc "Runs, queue and open cards (for UIs and tests)."
  def snapshot(s), do: call(s, :snapshot)

  @doc "B68: `true` while the topic's manager relaunch is pending; `false` releases what was held."
  def hold(s, on?), do: cast(s, {:hold, on? == true})

  @doc "Prompt lines for a session mode (the actions this mode may request)."
  def prompt_lines(s, mode), do: call(s, {:prompt_lines, mode})

  # ------------------------------------------------------------------ init / recover

  # tests raise this under full-suite load (config :polianka, :actions_call_timeout)
  defp call_timeout, do: Polianka.Config.get(:actions_call_timeout)

  # A call that races the server's start (a command at boot, or the hosts restarting after a late lease attach)
  # finds no process behind the `{:actions, topic}` name: it waits for the registration (`actions_boot_wait_ms`)
  # and is sent once more, else it gets a clear error instead of a crash or a silent drop.
  defp call(s, msg) do
    GenServer.call(s, msg, call_timeout())
  catch
    :exit, {:noproc, _} = cause ->
      case await_name(s) do
        :ok -> GenServer.call(s, msg, call_timeout())
        :none -> exit(cause)
        :timeout -> {:error, "unavailable", unavailable(s)}
      end
  end

  defp cast(s, msg) do
    case await_name(s) do
      :timeout -> Logger.warning("actions: #{inspect(msg)} not delivered: #{unavailable(s)}")
      _ -> GenServer.cast(s, msg)
    end
  end

  # :ok once a via name is registered, :timeout when it is not within the boot wait, :none for anything else
  @doc false
  def await_name(s, wait \\ nil)

  def await_name({:via, Registry, {reg, key}}, wait) do
    deadline = System.monotonic_time(:millisecond) + (wait || Polianka.Config.get(:actions_boot_wait_ms))
    await_key(reg, key, deadline)
  end

  def await_name(_s, _wait), do: :none

  defp await_key(reg, key, deadline) do
    cond do
      Registry.lookup(reg, key) != [] ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        :timeout

      # runs in the caller, bounded by the deadline; the server is not blocked
      true ->
        receive do
        after
          50 -> await_key(reg, key, deadline)
        end
    end
  end

  defp unavailable({:via, Registry, {_, {:actions, topic}}}),
    do: "the actions server of topic #{topic} is not running yet (its hosts start once the edge is attached); try again"

  defp unavailable(s), do: "the actions server #{inspect(s)} is not running; try again"

  @impl true
  def init(opts) do
    repo = Keyword.fetch!(opts, :repo)
    rt_dir = Keyword.get(opts, :rt_dir, Path.join(repo, ".pi/rt"))
    deps = Map.merge(default_deps(), Map.new(Keyword.get(opts, :deps, %{})))

    st = %State{
      repo: repo,
      file: Path.join(rt_dir, "actions.json"),
      dev_dir: Keyword.get(opts, :dev_dir, Path.join(repo, ".pi/dev")),
      root_sid: Keyword.get(opts, :root_sid),
      topic: Keyword.get(opts, :topic),
      deps: deps,
      hold_release_ms: Keyword.get(opts, :hold_release_ms, 3_000),
      handoff_poll_ms: Keyword.get(opts, :handoff_poll_ms, 2_000),
      handoff_wait_ms: Keyword.get(opts, :handoff_wait_ms, 600_000),
      gone_grace_ms: Keyword.get(opts, :gone_grace_ms, 30_000)
    }

    # the runner process is linked: a crashed runtime never leaves a run going that it can no longer report
    Process.flag(:trap_exit, true)
    {:ok, st |> load() |> recover()}
  end

  @impl true
  def code_change(_old, st, _extra) do
    st = migrate(st)
    {:ok, %{st | deps: Polianka.Actions.Defaults.refresh(st.deps, __MODULE__)}}
  end

  # fields added since the old code get their defaults
  defp migrate(%State{} = st), do: struct(State, Map.from_struct(st))
  defp migrate(st) when is_map(st), do: struct(State, st)

  defp load(st) do
    # the previous incarnation's writer may still be writing this file: read only after it is done
    _ = Latest.settle(st.file)

    case Polianka.Persist.get(:actions_state, st.file) do
      j when map_size(j) > 0 ->
        %{
          st
          | runs: j["runs"] || [],
            queued: j["queued"] || [],
            cards: j["cards"] || %{},
            grant_uses: j["grant_uses"] || %{},
            keys: j["keys"] || []
        }

      _ ->
        st
    end
  end

  @doc "Wait until every state change so far is on disk (tests, shutdown)."
  def persist(server), do: GenServer.call(server, :persist, 30_000)

  # A run that was in flight when the previous incarnation stopped: its child went with it (the runner is linked
  # to this server, and MuonTrap kills the command's process group when the runner goes), so it is closed with a
  # final verdict, failed with reason "child gone (...)", and reported once. It is never re-run, and the queue
  # behind it is not blocked: the next queued run of that name starts. Runs that handed their outcome over, and
  # forwarded hub release runs (their child is on core), are followed to their end instead.
  defp recover(st) do
    open = Enum.filter(st.runs, &(&1["state"] == "running"))

    # A run that handed its outcome over before the root stopped (a hot reload falling back to a restart writes
    # {"state":"restarting"} to POLIANKA_ACTION_RESULT, and a detached finisher writes the verdict) is followed
    # to its end instead of being reported as gone.
    {handoff, open} = Enum.split_with(open, &(Runs.read_result(&1) != nil))

    st = Enum.reduce(handoff, st, &follow(&2, &1, :poll_result))

    # a forwarded hub release run (this node is a topic sandbox): its verdict is on core, asked for until its
    # deadline; core answering that it has no record of it (or that its child is gone) fails it
    {forwarded, open} = Enum.split_with(open, &HubRelease.forwarded?(&1["name"]))
    st = Enum.reduce(forwarded, st, &follow(&2, &1, :poll_forwarded))

    # a run whose child is gone is failed now; its queue is drained after init (`:drain`), not inside it
    st = Enum.reduce(open, st, &Runs.fail_gone(&2, &1, Runs.gone_why(&1), false))

    # a run log without a run record (the record was lost with its host) is closed with a verdict line
    orphans = Runs.close_orphan_logs(st)
    {held, starting} = schedule_queue(st)

    Logger.info(
      "actions #{st.topic || "?"}: recover open=#{length(open) + length(handoff) + length(forwarded)} " <>
        "failed=#{length(open)} waited=#{length(handoff) + length(forwarded)} " <>
        "(handoff #{length(handoff)}, forwarded #{length(forwarded)}) queued=#{length(st.queued)} " <>
        "(held #{held}, starting #{starting}) orphan_logs=#{length(orphans)}"
    )

    if open != [], do: save(st), else: st
  end

  defp follow(st, r, :poll_result) do
    deadline = System.monotonic_time(:millisecond) + st.handoff_wait_ms
    Process.send_after(self(), {:poll_result, r["id"], deadline}, st.handoff_poll_ms)
    %{st | live: Map.put(st.live, r["name"], r["id"])}
  end

  defp follow(st, r, :poll_forwarded) do
    deadline = System.monotonic_time(:millisecond) + HubRelease.wait_ms(r["name"])
    Process.send_after(self(), {:poll_forwarded, r["id"], deadline}, 0)
    %{st | live: Map.put(st.live, r["name"], r["id"])}
  end

  # B68: held for a root restart: they survive it and start after it. The rest start as soon as nothing of
  # their name is live (a waited run keeps them queued behind it; a failed one does not).
  defp schedule_queue(st) do
    {held, rest} = Enum.split_with(st.queued, &(&1["behind"] == Runs.hold_id()))
    names = rest |> Enum.map(& &1["name"]) |> Enum.uniq()
    starting = Enum.reject(names, &Map.has_key?(st.live, &1))

    if held != [], do: Process.send_after(self(), :release_held, st.hold_release_ms)
    if starting != [], do: send(self(), {:drain, starting})
    {length(held), Enum.count(rest, &(&1["name"] in starting))}
  end

  # ------------------------------------------------------------------ calls

  @impl true
  def handle_call({:request, sid, p, key}, from, st), do: Request.request(st, from, sid, p, key)
  def handle_call({:cancel, sid, p}, _from, st), do: Request.cancel(st, sid, p) |> replied()
  def handle_call({:answer, id, ans}, _from, st), do: Cards.answer(st, id, ans) |> replied()
  def handle_call({:run_approved, ask, key}, _from, st), do: Adhoc.run_approved(st, ask, key) |> replied()
  def handle_call({:request_card, ask}, _from, st), do: Adhoc.open_card(st, ask) |> replied()
  def handle_call({:close_request_card, rid}, _from, st), do: {:reply, :ok, Adhoc.close_card(st, rid)}
  def handle_call(:snapshot, _from, st), do: {:reply, snapshot_of(st), st}
  def handle_call(:persist, _from, st), do: {:reply, flush(st), st}
  def handle_call({:prompt_lines, mode}, _from, st), do: {:reply, Decl.prompt_lines(Ctx.read(st).actions, mode), st}

  defp replied({reply, st}), do: {:reply, reply, st}

  defp snapshot_of(st),
    do: %{runs: st.runs, queued: st.queued, cards: st.cards, live: st.live, grant_uses: st.grant_uses}

  defp flush(st) do
    if w = Map.get(st, :wr), do: Latest.flush(w)
    :ok
  end

  @impl true
  def handle_info({:run_done, id, res}, st), do: {:noreply, Runs.run_done(st, id, res)}
  def handle_info({:DOWN, mref, :process, _, reason}, st), do: {:noreply, Runs.down(st, mref, reason)}
  def handle_info({:landed, from, sid, p, key, res}, st), do: {:noreply, Request.landed(st, from, sid, p, key, res)}
  def handle_info({:recorded, from, sid, p, key, res}, st), do: {:noreply, Request.recorded(st, from, sid, p, key, res)}
  def handle_info(:release_held, st), do: {:noreply, Runs.release_held(st)}
  def handle_info({:drain, names}, st), do: {:noreply, Enum.reduce(names, st, &Runs.drain(&2, &1))}
  def handle_info({:poll_result, id, deadline}, st), do: {:noreply, Runs.poll_result(st, id, deadline)}

  def handle_info({:poll_forwarded, id, deadline}, st), do: {:noreply, Runs.poll_forwarded(st, id, deadline)}
  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def handle_cast({:hold, true}, st), do: {:noreply, %{st | held: true}}
  def handle_cast({:hold, false}, st), do: {:noreply, Runs.release_held(%{st | held: false})}
  def handle_cast({:card_closed, id}, st), do: {:noreply, Cards.closed(st, id)}
  def handle_cast({:request_answered, id, ans}, st), do: {:noreply, Cards.request_answered(st, id, ans)}

  @doc "grants.ts describeGrant for topic_action."
  defdelegate describe_grant(scope), to: Polianka.Actions.Grants

  @doc """
  #6 (TS refuseUnlanded): `deploy` ships only what is on the repo's main line. `:ok` or `{:refused, msg}`.
  """
  defdelegate landed_check(git, repos, ref), to: Landed

  defp default_deps, do: Polianka.Actions.Defaults.deps()

  @doc false
  defdelegate result_path(log), to: Runs

  # nil: no handover; :pending: the outcome comes later; {:done, res}: the finisher's verdict as a runner result
  @doc false
  defdelegate read_result(run), to: Runs
end
