defmodule Polianka.Session.Budget do
  @moduledoc """
  Per-session restart budget (§3.2), a process inside the session's own
  supervisor, started before the Conn+Server pair (`rest_for_one`), so it
  outlives every restart of the pair and dies with the session.

  The Server and Conn register at init (`started/3`); the budget monitors
  them and classifies their exits: `:normal`, `:shutdown` and
  `{:shutdown, _}` are not failures (a clean stop, or the sibling being
  taken down by `one_for_all`). An abnormal exit counts once per
  generation, so a Conn crash that also takes the Server down is one
  failure, not two.

  `check/1` (from `Server.init`) answers `:exhausted` once #{5} failures fell
  inside the last #{60} s: the 6th start parks the Server in `errored`
  instead of crashing upward. `reset/1` (from `Server.resume`) clears it.
  """
  use GenServer
  @vsn 3

  defmodule State do
    @moduledoc false
    @enforce_keys [:id, :now]
    defstruct vsn: 3, id: nil, fails: [], gen: 0, roles: MapSet.new(), counted: -1, mons: %{}, now: nil
  end

  @max 5
  @window_ms 60_000
  def max, do: @max
  def window_s, do: div(@window_ms, 1000)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: via(opts[:id]))
  def via(id), do: {:via, Registry, {Polianka.Registry, {:session_budget, id}}}

  def child_spec(opts), do: %{id: :budget, start: {__MODULE__, :start_link, [opts]}, restart: :permanent}

  @doc "Register a member process (`:conn` or `:server`) of the current generation."
  def started(id, pid, role), do: call(id, {:started, pid, role}, :ok)

  @doc "`:ok`, or `:exhausted` after #{5} failures within #{60} s."
  def check(id), do: call(id, :check, :ok)

  def reset(id), do: call(id, :reset, :ok)
  def failures(id), do: call(id, :failures, [])

  @doc "Not counted: a clean stop, or the sibling taken down by the supervisor."
  def failure?(reason), do: not match?(r when r in [:normal, :shutdown], reason) and not match?({:shutdown, _}, reason)

  # sessions started outside a Session.Supervisor (tests) have no budget
  defp call(id, msg, default) do
    case Registry.lookup(Polianka.Registry, {:session_budget, id}) do
      [{pid, _}] -> GenServer.call(pid, msg, 5_000)
      [] -> default
    end
  end

  @impl true
  def init(opts), do: {:ok, %State{id: opts[:id], now: opts[:now] || (&__MODULE__.now/0)}}

  @impl true
  # a role seen twice means the pair was restarted: a new generation
  def handle_call({:started, pid, role}, _from, st) do
    st =
      if MapSet.member?(st.roles, role) or st.gen == 0,
        do: %{st | gen: st.gen + 1, roles: MapSet.new([role])},
        else: %{st | roles: MapSet.put(st.roles, role)}

    ref = Process.monitor(pid)
    {:reply, :ok, %{st | mons: Map.put(st.mons, ref, {pid, st.gen})}}
  end

  def handle_call(:check, _from, st) do
    st = settle(st)
    t = st.now.()
    fails = Enum.filter(st.fails, &(t - &1 < @window_ms))
    {:reply, if(length(fails) >= @max, do: :exhausted, else: :ok), %{st | fails: fails}}
  end

  def handle_call(:reset, _from, st), do: {:reply, :ok, %{st | fails: []}}
  def handle_call(:failures, _from, st), do: {:reply, st.fails, st}

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, st), do: {:noreply, down(st, ref, reason)}
  def handle_info(_m, st), do: {:noreply, st}

  @impl true
  # v1 had no vsn field; v2 was the same state as a plain map, v3 is the `State` struct
  def code_change(_old, %State{} = st, _extra), do: {:ok, %{st | vsn: 3}}
  def code_change(_old, %{} = st, _extra), do: {:ok, struct(State, Map.put(st, :vsn, 3))}

  # A member that already died may not have delivered its DOWN yet (no
  # ordering between its exit and the new Server's call): wait for it.
  defp settle(st) do
    Enum.reduce(st.mons, st, fn {ref, {pid, _}}, st ->
      if Process.alive?(pid) do
        st
      else
        receive do
          {:DOWN, ^ref, :process, _, reason} -> down(st, ref, reason)
        after
          1_000 -> st
        end
      end
    end)
  end

  defp down(st, ref, reason) do
    case Map.pop(st.mons, ref) do
      {nil, _} ->
        st

      {{_pid, gen}, mons} ->
        st = %{st | mons: mons}

        if failure?(reason) and gen > st.counted,
          do: %{st | fails: [st.now.() | st.fails], counted: gen},
          else: st
    end
  end

  @doc false
  def now, do: System.monotonic_time(:millisecond)
end
