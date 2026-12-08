defmodule Polianka.Machine.Daemon do
  @moduledoc """
  Guards for starting and stopping one session's daemon (jcode) on this machine (records lane A, answer Q3). Lane E
  owns the `session_run` kind and calls these from its reconciler (and from `edge/runtime/launch.ex`):

      Daemon.start_session(sid, start: fn -> ... end, lease?: fn -> Lease.attached?() end, release: rel)
      Daemon.stop_session(sid, reason, stop: fn -> ... end, busy?: fn -> tool_running? end)

  The guards are the model's (recs.qnt `canStart`, `canStop`):

    * StartOnlyLeased: no start without the lease (`:lease?`, default true);
    * SingleDaemon: one daemon per session; an expectation is taken before the start fun runs, so a second caller
      gets `{:error, :starting}` instead of a second daemon. The launch a records request submitted joins the
      request's expectation (`submit:`/`join:`), and a session's own daemon launch claims its start (`claim/2`);
      every other daemon launch (a relaunch) takes a new expectation;
    * CrashLoopBounded: failed starts count per session and release; at `qmax` (2) the session is quarantined
      (`{:error, {:quarantined, why}}`) until a new release (QuarantineCleared) or `clear/1`;
    * NoKillMidTool: stop is refused with `{:error, :busy}` while `:busy?` says a tool runs.

  The start and stop funs run in the caller, never inside this server. A started session's supervisor is
  watched (`watch:`): when it ends, its daemon is marked down then, not on the next start.
  """

  use GenServer

  require Logger

  # vsn 1: entries carry the reservation token, the submit/claim flags and the session watch
  @vsn 1

  @qmax 2
  # every handler is an in-memory map update (the start and stop funs run in the caller)
  @call_ms 5_000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Start `sid`'s daemon with `opts[:start]` (returns :ok or {:ok, _} on success) under the guards above.

  More opts:

    * `submit: true`: the start only submits a command whose launch runs later, elsewhere (a records request,
      `Requests.Edge.start/4`). The reservation stays joinable: the launch it causes joins it instead of being
      refused, and owns the outcome from then on (the submit's own report is then ignored);
    * `join: true`: the runtime's own launch (`DaemonStart`, a session relaunch): joins a joinable submit;
    * `watch: fn -> pid | nil end`: called after a successful start; the guard monitors the pid (the session's
      supervisor) and marks the session down when it ends (the exit is learned when it happens).
  """
  def start_session(sid, opts) do
    server = Keyword.get(opts, :server, __MODULE__)
    lease? = Keyword.get(opts, :lease?, fn -> true end)
    rel = Keyword.get(opts, :release)

    if lease?.(), do: reserve_and_start(server, sid, rel, opts), else: {:error, :no_lease}
  end

  defp reserve_and_start(server, sid, rel, opts) do
    mode = if(opts[:submit], do: :submit, else: if(opts[:join], do: :join, else: :start))

    with {:ok, token} <- GenServer.call(server, {:reserve, sid, rel, mode}, @call_ms) do
      result =
        try do
          Keyword.fetch!(opts, :start).()
        catch
          k, e -> {:error, Exception.format(k, e)}
        end

      ok? = result == :ok or match?({:ok, _}, result)
      watch = if ok?, do: watched(opts[:watch])
      GenServer.call(server, {:started, sid, token, ok?, why(result), watch}, @call_ms)
      if ok?, do: :ok, else: {:error, {:failed, why(result)}}
    end
  end

  defp watched(nil), do: nil

  defp watched(f) do
    case f.() do
      pid when is_pid(pid) -> pid
      _ -> nil
    end
  catch
    k, e ->
      Logger.warning("machine daemon: watch lookup failed, the exit is learned on relaunch: #{Exception.format(k, e)}")
      nil
  end

  @doc """
  A session's daemon launch asks whether it is the launch of the start that holds `sid` (the runtime reserved
  and started the session, its server now launches the daemon): `:claimed` once per start, else the entry's
  state (`:running`, `:down`, nil): a relaunch, which goes through `start_session/2`.
  """
  def claim(sid, server \\ __MODULE__), do: GenServer.call(server, {:claim, sid}, @call_ms)

  @doc "Stop `sid`'s daemon with `opts[:stop]` unless `opts[:busy?]` says a tool runs (NoKillMidTool)."
  def stop_session(sid, reason, opts) do
    server = Keyword.get(opts, :server, __MODULE__)
    busy? = Keyword.get(opts, :busy?, fn -> false end)

    cond do
      not running?(sid, server) -> :ok
      busy?.() -> {:error, :busy}
      true -> with :ok <- ok(Keyword.fetch!(opts, :stop).()), do: exited(sid, reason, server)
    end
  end

  @doc "Record that `sid`'s daemon went away on its own (not counted as a failed start)."
  def exited(sid, reason \\ "exited", server \\ __MODULE__),
    do: GenServer.call(server, {:exited, sid, reason}, @call_ms)

  @doc "Forget `sid`'s failure count (a decider re-wanted it)."
  def clear(sid, server \\ __MODULE__), do: GenServer.call(server, {:clear, sid}, @call_ms)

  def running?(sid, server \\ __MODULE__), do: GenServer.call(server, {:state, sid}, @call_ms) in [:running, :starting]
  def info(server \\ __MODULE__), do: GenServer.call(server, :info, @call_ms)

  @impl true
  def init(opts), do: {:ok, %{qmax: Keyword.get(opts, :qmax, @qmax), s: %{}}}

  # vsn 0 (no @vsn): entries without token, joinable, claimed and watch
  @impl true
  def code_change(_old, %{s: s} = st, _extra), do: {:ok, %{st | s: Map.new(s, fn {sid, e} -> {sid, fill(e)} end)}}

  @impl true
  # a caller of the old code (mid hot load) expects a bare :ok
  def handle_call({:reserve, sid, rel}, from, st) do
    {:reply, r, st} = handle_call({:reserve, sid, rel, :start}, from, st)
    {:reply, with({:ok, _} <- r, do: :ok), st}
  end

  def handle_call({:reserve, sid, rel, mode}, {caller, _}, st) do
    {reply, e} = reserve_entry(entry(st, sid, rel), mode, caller, st.qmax)
    {:reply, reply, put(st, sid, e)}
  end

  # a caller of the old code (mid hot load) holds the current reservation
  def handle_call({:started, sid, ok?, why}, from, st),
    do: handle_call({:started, sid, get_in(st.s, [sid, :token]), ok?, why, nil}, from, st)

  def handle_call({:started, sid, token, ok?, why, watch}, _from, st) do
    case st.s[sid] do
      %{token: ^token} -> {:reply, :ok, started(st, sid, ok?, why, watch)}
      # a submit joined by its launch: the launch owns the outcome, the submit's report is dropped
      _ -> {:reply, :ok, st}
    end
  end

  def handle_call({:claim, sid}, _from, st) do
    {reply, e} = claim_entry(st.s[sid])
    {:reply, reply, if(e, do: put(st, sid, e), else: st)}
  end

  def handle_call({:exited, sid, _reason}, _from, st), do: {:reply, :ok, update(st, sid, &gone/1)}
  def handle_call({:clear, sid}, _from, st), do: {:reply, :ok, update(st, sid, &%{&1 | fails: 0, why: nil})}
  def handle_call({:state, sid}, _from, st), do: {:reply, get_in(st.s, [sid, :state]), st}
  def handle_call(:info, _from, st), do: {:reply, st.s, st}

  # A caller that died mid-start leaves no expectation behind: the start counts as failed. A watched session
  # that ended is down (its daemon goes with it), not a failed start.
  @impl true
  def handle_info({:DOWN, ref, :process, _, why}, st) do
    case Enum.find(st.s, fn {_sid, e} -> ref in [e.mon, e.watch] end) do
      {sid, %{mon: ^ref} = e} ->
        {:noreply,
         put(st, sid, %{
           e
           | state: :down,
             mon: nil,
             joinable: false,
             fails: e.fails + 1,
             why: "starter died: #{inspect(why)}"
         })}

      {sid, e} ->
        {:noreply, put(st, sid, gone(%{e | watch: nil}))}

      nil ->
        {:noreply, st}
    end
  end

  defp reserve(e, caller, joinable?) do
    t = make_ref()
    {{:ok, t}, %{e | state: :starting, mon: Process.monitor(caller), token: t, joinable: joinable?}}
  end

  defp started(st, sid, true, _why, watch) do
    e = st.s[sid] |> demon() |> unwatch()
    w = if is_pid(watch), do: Process.monitor(watch)
    put(st, sid, %{e | state: :running, fails: 0, why: nil, watch: w})
  end

  defp started(st, sid, false, why, _watch) do
    e = demon(st.s[sid])
    put(st, sid, %{e | state: :down, fails: e.fails + 1, why: why, joinable: false})
  end

  defp gone(e), do: %{unwatch(e) | state: :down, joinable: false, claimed: false}

  defp demon(%{mon: ref} = e) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    %{e | mon: nil}
  end

  defp demon(e), do: e

  defp unwatch(%{watch: ref} = e) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    %{e | watch: nil}
  end

  defp unwatch(e), do: e

  defp reserve_entry(e, mode, caller, qmax) do
    cond do
      # the launch caused by a records request joins that request's reservation (same sid, same start)
      mode == :join and e.joinable and e.state in [:starting, :running] -> reserve(demon(e), caller, false)
      e.state == :running -> {{:error, :running}, e}
      e.state == :starting -> {{:error, :starting}, e}
      e.fails >= qmax -> {{:error, {:quarantined, e.why}}, e}
      true -> reserve(%{unwatch(e) | claimed: false}, caller, mode == :submit)
    end
  end

  defp claim_entry(%{state: s, claimed: false, joinable: false} = e) when s in [:starting, :running],
    do: {:claimed, %{e | claimed: true}}

  defp claim_entry(e), do: {e && e.state, nil}

  defp update(st, sid, fun) do
    case st.s[sid] do
      nil -> st
      e -> put(st, sid, fun.(e))
    end
  end

  @blank %{
    state: :down,
    fails: 0,
    why: nil,
    release: nil,
    mon: nil,
    token: nil,
    joinable: false,
    claimed: false,
    watch: nil
  }
  defp fill(e), do: Map.merge(@blank, e)

  # Failure counts belong to a release: a new release clears them (QuarantineCleared).
  defp entry(st, sid, rel) do
    case st.s[sid] do
      nil -> %{@blank | release: rel}
      %{release: ^rel} = e -> e
      e -> %{e | fails: 0, why: nil, release: rel}
    end
  end

  defp put(st, sid, e), do: %{st | s: Map.put(st.s, sid, e)}

  defp ok(:ok), do: :ok
  defp ok({:ok, _}), do: :ok
  defp ok(other), do: {:error, other}

  defp why({:error, w}) when is_binary(w), do: w
  defp why(:ok), do: nil
  defp why({:ok, _}), do: nil
  defp why(other), do: inspect(other)
end
