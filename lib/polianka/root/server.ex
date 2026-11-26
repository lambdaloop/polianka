defmodule Polianka.Root.Server do
  @moduledoc """
  One per topic on the edge (started by `Polianka.Edge.Runtime`): the topic root's state that the TS
  RootRuntime keeps in memory + files, around the pure `Polianka.Root.*` modules.

  Holds: the manager queue (`MgrQueue`), the wake budget (`Wakes`), the obligations store
  (`Obligations`), the stale-release watch (`Stale`), the ledger lines and the prompt view
  (topic, presence, autonomy, actions, tv, models line). Every change is saved to
  `<dir>/root.json` by a writer process (`Polianka.Persist.Latest`): the call path encodes and
  queues the bytes, and newer saves replace a pending one, so a slow disk never holds a call.
  A crash loses at most the last write, not the calls: on start, batches that were sent but not yet accepted
  are handed to the command queue again under the same id (it sends each once), the rest wait for a turn.
  A clean stop waits for the write.
  `persist/1` is the barrier for tests that read the file.

  No long work in the loop: manager batches are commands in the topic's `Commands.Queue` (retry, dead and
  expiry live there), other deliveries run in tasks under `Polianka.Tasks` with a timeout (`:deliver_ms`,
  default 5 s), and the root view is built in a task. Calls and sweeps are timed (SlowLog `:root_call`, 100 ms). Timers: the group window
  (`MgrQueue.next_due`), the proposal sweep + overdue obligations + stale-release tick every
  `:sweep_ms` (default 60 s), and a retry 5 s after a failed or not-ready flush.

  Options: `:topic` (required), `:dir` (state dir, required), `:root_sid` (the manager's session id),
  `:name`, `:deliver` (`fn sid, text, how -> :ok | {:error, _}`; `how` is `"follow_up"` | `"steer"`),
  `:ready` (`fn -> bool`, pi bound / not on hold), `:subscribe` (`fn sid -> {:ok, pid} | _`: subscribe
  this process to the manager session's events, `{:session_event, sid, ev}`), `:idle` (`fn -> bool`,
  the manager session has no turn running and no queued follow-up), `:confirm_on_send` (default false;
  true confirms a batch as soon as the session accepted it), `:group_wait_ms`,
  `:deliver_ms`, `:sweep_ms`, `:now` (`fn -> ms`), `:handler` (`fn route -> any` for ask routes owned
  by other runtimes), `:release` (`%{mine, live: fn -> sha, auto: bool, relaunch: fn sha -> any}`).

  """
  use GenServer
  require Logger
  @vsn 2

  import Polianka.Root.Server.Base

  alias Polianka.Persist.Latest
  alias Polianka.Root.{MgrCmd, Obligations, Stale}
  alias Polianka.Root.Server.{Calls, EventFold, Infos, Outbox, Recovery, State}

  @call_ms 2_000
  # TS mgrqueue groupWaitMs: what collects within 60 s wakes the manager once
  @group_wait_ms 60_000

  # ------------------------------------------------------------ API

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  def child_spec(opts),
    do: %{id: {__MODULE__, opts[:topic]}, start: {__MODULE__, :start_link, [opts]}, restart: :transient}

  @doc "Queue an item for the manager (`key kind at needs line item`); keep-last per key."
  def enqueue(s, item), do: GenServer.call(s, {:enqueue, item}, @call_ms)
  def drop(s, key), do: GenServer.call(s, {:drop, key}, @call_ms)
  @doc "pi consumed batch `id` (message_end)."
  def confirm(s, id), do: GenServer.call(s, {:confirm, id}, @call_ms)
  def flush(s, force \\ true), do: GenServer.call(s, {:flush, force}, @call_ms)
  @doc "Count one manager wake; returns the count in the 14 h window."
  def record_wake(s, source, detail), do: GenServer.call(s, {:wake, source, detail}, @call_ms)
  @doc "Apply `fun` to the obligations store (`%{waits needs msgs nudged}`), e.g. note a need or a message."
  def update_obligations(s, fun), do: GenServer.call(s, {:obligations, fun}, @call_ms)
  @doc "`from` messaged the manager (it owes an answer until `answered/2`)."
  def note_message(s, from, text), do: GenServer.call(s, {:obl, :message, [from, text]}, @call_ms)
  @doc "The manager answered `to` (message/follow-up sent to it): its message and need are settled."
  def answered(s, to), do: GenServer.call(s, {:obl, :answered, [to]}, @call_ms)
  @doc "`sid` ended or was removed: nothing is owed to or by it."
  def forget(s, sid), do: GenServer.call(s, {:obl, :forget, [sid]}, @call_ms)
  @doc "`sid` waits on `targets` (session ids; spawn/hub_status waiting_on)."
  def declare_waiting(s, sid, targets),
    do: GenServer.call(s, {:obl, :declare_waiting, [sid, List.wrap(targets)]}, @call_ms)

  @doc "Children (session maps `id status name pending_inputs run`) the overdue sweep looks at."
  def put_obligation_children(s, kids), do: put_view(s, %{"obligation_children" => Obligations.children(kids)})
  def append_ledger(s, lines), do: GenServer.call(s, {:ledger, List.wrap(lines)}, @call_ms)
  @doc "Merge prompt-view fields (topic, presence, autonomy, actions, tv, models_line, root_model ...)."
  def put_view(s, map), do: GenServer.call(s, {:view, map}, @call_ms)

  @doc "The root state view `Polianka.Root.PromptsRt` / `Prompts.compose/3` take; `children` from the caller's registry."
  def root_view(s, children \\ [], timeout \\ @call_ms), do: GenServer.call(s, {:root_view, children}, timeout)
  @doc "Route Lili's answer (`AskRouting.route/4`) and carry it out. ctx: children, manager_idle."
  def deliver_answer(s, ask, text, ans, ctx \\ %{}), do: GenServer.call(s, {:answer, ask, text, ans, ctx}, @call_ms)

  @doc """
  A session's turn ended (`outcome` done | errored | aborted, `error`, `name`, `stopped_by`, `last_text`).
  Errored: classify, schedule an auto-resume with backoff (persisted, re-armed after a restart) and
  return the plan for the turn.ended/turn.error events (`Native.protocol_events/1`, payload
  `turn.auto_resume`); a child's failed-for-good or aborted turn wakes the manager. Returns plan | nil.
  """
  def turn_ended(s, sid, t), do: GenServer.call(s, {:turn_ended, sid, t}, @call_ms)
  @doc "`sid` started a turn some other way: drop its pending auto-resume (keep the failure count)."
  def turn_started(s, sid), do: GenServer.cast(s, {:turn_started, sid})

  @doc "A child report (`session name reason takeaway next retrying`): queue a wake when it needs the manager, else drop the earlier one."
  def report(s, r), do: GenServer.call(s, {:report, r}, @call_ms)
  @doc "An action outcome (`id name status summary`) for the manager (coalesced)."
  def action_outcome(s, a), do: GenServer.call(s, {:action, a}, @call_ms)
  @doc "A plain line for the manager (TS managerLine), coalesced under `key`; `needs` wakes it."
  def line(s, key, text, needs), do: GenServer.call(s, {:line, key, text, needs}, @call_ms)
  @doc "J63 (TS ui.notify -> polianka.notice): logged, and a passive `[polianka] text` line for the manager (no wake)."
  def notice(s, text), do: GenServer.call(s, {:notice, text}, @call_ms)
  @doc "The running Root.Server of `topic` on this node, or nil (for callers without the runtime's roots map)."
  def whereis(topic) do
    case :persistent_term.get({__MODULE__, topic}, nil) do
      pid when is_pid(pid) -> if Process.alive?(pid), do: pid
      _ -> nil
    end
  end

  def state(s), do: GenServer.call(s, :state, @call_ms)

  @doc "Save the current state now and wait until it is on disk (tests that read `root.json`)."
  def persist(s), do: GenServer.call(s, :persist, 30_000)

  # ------------------------------------------------------------ server

  @impl true
  def init(opts) do
    _ = Keyword.fetch!(opts, :dir)
    _ = Keyword.fetch!(opts, :topic)
    # file IO in handle_continue: start_link returns at once (the caller is the shared edge runtime).
    # Trap exits so a node stop (the runtime's :shutdown reaches us over the link) runs terminate/2
    # and saves a clean marker; otherwise every restart briefs "after an unclean exit".
    Process.flag(:trap_exit, true)
    :persistent_term.put({__MODULE__, opts[:topic]}, self())
    {:ok, phase(%State{o: opts, topic: opts[:topic]}, "root_started"), {:continue, :load}}
  end

  @impl true
  def handle_continue(:load, %State{o: opts} = st0) do
    dir = Keyword.fetch!(opts, :dir)
    File.mkdir_p!(dir)
    # a previous incarnation's writer may still be writing root.json (it outlives a killed owner)
    _ = Latest.settle(Path.join(dir, "root.json"))
    saved = Polianka.Persist.get(:root_state, Path.join(dir, "root.json"))

    q = MgrCmd.load_queue(opts, saved, @group_wait_ms)

    st = initial_state(st0, saved, q)
    st = %{st | tasks: MgrCmd.open_tasks(q, st.tasks)}

    if q.pending != [], do: Logger.info("root #{st.topic}: #{length(q.pending)} manager message(s) pending after start")
    st = if saved != %{}, do: Recovery.recovery(st, saved["clean"] == true), else: st
    st = phase(st, "state_loaded")
    save(st)
    send(self(), :flush)
    {:noreply, st |> Outbox.subscribe() |> Outbox.schedule_sweep() |> Outbox.arm_resume()}
  end

  defp initial_state(%State{o: opts} = st0, saved, q) do
    dir = Keyword.fetch!(opts, :dir)
    rel = opts[:release] || %{}

    %State{
      o: opts,
      topic: Keyword.fetch!(opts, :topic),
      root_sid: opts[:root_sid] || saved["root_sid"],
      file: Path.join(dir, "root.json"),
      wr: Latest.new(Path.join(dir, "root.json"), Keyword.fetch!(opts, :topic), :root_state),
      q: q,
      wakes: saved["wakes"] || [],
      obl: Map.merge(%{"waits" => %{}, "needs" => %{}, "msgs" => [], "nudged" => %{}}, saved["obligations"] || %{}),
      ledger: saved["ledger_lines"] || [],
      view: saved["view"] || %{},
      held: saved["held"] || [],
      watch: Stale.new_watch(rel[:mine], attempts: saved["stale_attempts"] || %{}),
      tasks: %{},
      flush_t: nil,
      resume: saved["resume"] || %{},
      timings: Map.get(st0, :timings) || %{}
    }
  end

  @impl true
  def handle_call(msg, from, st), do: Calls.handle(msg, from, st)

  # a session's turn start is a note for the manager: the session never waits for the root to take it
  @impl true
  def handle_cast({:turn_started, sid}, st), do: {:noreply, Calls.turn_started(sid, st)}

  def handle_cast({:cmd_result, nil, frame}, st),
    do: {:noreply, st |> Outbox.finish_cmd(MgrCmd.result(st.tasks, frame))}

  @impl true
  def handle_info(msg, st), do: Infos.handle(msg, st)

  @impl true
  def terminate(r, %State{file: f} = st) when is_binary(f) do
    st = save(st, clean_reason?(r))
    _ = Latest.flush(st.wr)
    :ok
  end

  def terminate(_r, _st), do: :ok

  @impl true
  def code_change(_old, %State{vsn: 2} = st, _extra), do: {:ok, struct(State, Map.from_struct(st))}
  # v1: a plain map (v0 had no :held)
  def code_change(_old, %{} = st, _extra) when not is_struct(st, State) do
    m = st |> Map.drop([:__struct__]) |> Map.put_new(:held, []) |> Map.put(:vsn, 2)
    {:ok, struct(State, m)}
  end

  @doc false
  def no_deliver(_sid, _text, _how), do: {:error, :no_deliver}

  @doc false
  def clean_reason?(r), do: r in [:normal, :shutdown] or match?({:shutdown, _}, r)

  @doc false
  defdelegate held?(st), to: Outbox
  @doc "pure: fold committed events into the obligations store"
  defdelegate obl_from_events(obl, root, evs, now), to: EventFold
  @doc false
  defdelegate ledger_from_events(lines, evs), to: EventFold
  @doc false
  defdelegate override_text(a, e), to: EventFold
end
