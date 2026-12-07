defmodule Polianka.Machine.Daemon do
  @moduledoc """
  Guards for starting and stopping one session's daemon (jcode) on this machine (records lane A, answer Q3). Lane E
  owns the `session_run` kind and calls these from its reconciler (and from `edge/runtime/launch.ex`):

      Daemon.start_session(sid, start: fn -> ... end, lease?: fn -> Lease.attached?() end, release: rel)
      Daemon.stop_session(sid, reason, stop: fn -> ... end, busy?: fn -> tool_running? end)

  The guards are the model's (recs.qnt `canStart`, `canStop`):

    * StartOnlyLeased: no start without the lease (`:lease?`, default true);
    * SingleDaemon: one daemon per session; an expectation is taken before the start fun runs, so a second caller
      gets `{:error, :starting}` instead of a second daemon;
    * CrashLoopBounded: failed starts count per session and release; at `qmax` (2) the session is quarantined
      (`{:error, {:quarantined, why}}`) until a new release (QuarantineCleared) or `clear/1`;
    * NoKillMidTool: stop is refused with `{:error, :busy}` while `:busy?` says a tool runs.

  The start and stop funs run in the caller, never inside this server.
  """

  use GenServer

  @qmax 2
  # every handler is an in-memory map update (the start and stop funs run in the caller)
  @call_ms 5_000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Start `sid`'s daemon with `opts[:start]` (returns :ok or {:ok, _} on success) under the guards above."
  def start_session(sid, opts) do
    server = Keyword.get(opts, :server, __MODULE__)
    lease? = Keyword.get(opts, :lease?, fn -> true end)
    rel = Keyword.get(opts, :release)

    if lease?.(), do: reserve_and_start(server, sid, rel, opts), else: {:error, :no_lease}
  end

  defp reserve_and_start(server, sid, rel, opts) do
    with :ok <- GenServer.call(server, {:reserve, sid, rel}, @call_ms) do
      result =
        try do
          Keyword.fetch!(opts, :start).()
        catch
          k, e -> {:error, Exception.format(k, e)}
        end

      ok? = result == :ok or match?({:ok, _}, result)
      GenServer.call(server, {:started, sid, ok?, why(result)}, @call_ms)
      if ok?, do: :ok, else: {:error, {:failed, why(result)}}
    end
  end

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

  @impl true
  def handle_call({:reserve, sid, rel}, {caller, _}, st) do
    e = entry(st, sid, rel)

    {reply, e} =
      cond do
        e.state == :running -> {{:error, :running}, e}
        e.state == :starting -> {{:error, :starting}, e}
        e.fails >= st.qmax -> {{:error, {:quarantined, e.why}}, e}
        true -> {:ok, %{e | state: :starting, mon: Process.monitor(caller)}}
      end

    {:reply, reply, put(st, sid, e)}
  end

  def handle_call({:started, sid, true, _why}, _from, st),
    do: {:reply, :ok, put(st, sid, %{demon(st.s[sid]) | state: :running, fails: 0, why: nil})}

  def handle_call({:started, sid, false, why}, _from, st) do
    e = demon(st.s[sid])
    {:reply, :ok, put(st, sid, %{e | state: :down, fails: e.fails + 1, why: why})}
  end

  def handle_call({:exited, sid, _reason}, _from, st) do
    case st.s[sid] do
      nil -> {:reply, :ok, st}
      e -> {:reply, :ok, put(st, sid, %{e | state: :down})}
    end
  end

  def handle_call({:clear, sid}, _from, st) do
    case st.s[sid] do
      nil -> {:reply, :ok, st}
      e -> {:reply, :ok, put(st, sid, %{e | fails: 0, why: nil})}
    end
  end

  def handle_call({:state, sid}, _from, st), do: {:reply, get_in(st.s, [sid, :state]), st}
  def handle_call(:info, _from, st), do: {:reply, st.s, st}

  # A caller that died mid-start leaves no expectation behind: the start counts as failed.
  @impl true
  def handle_info({:DOWN, ref, :process, _, why}, st) do
    case Enum.find(st.s, fn {_sid, e} -> e.mon == ref end) do
      {sid, e} ->
        {:noreply,
         put(st, sid, %{e | state: :down, mon: nil, fails: e.fails + 1, why: "starter died: #{inspect(why)}"})}

      nil ->
        {:noreply, st}
    end
  end

  defp demon(%{mon: ref} = e) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    %{e | mon: nil}
  end

  defp demon(e), do: e

  # Failure counts belong to a release: a new release clears them (QuarantineCleared).
  defp entry(st, sid, rel) do
    case st.s[sid] do
      nil -> %{state: :down, fails: 0, why: nil, release: rel, mon: nil}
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
