defmodule Polianka.Edge.Node.Tick do
  @moduledoc """
  The node's 30 s probe (step 10, `:root_watch_ms`). It holds no topic state: each tick sends `:root_watch` to every
  started `TopicEdge` (which looks at its own topic's manager, rehomes, respecs), so a slow topic only delays its own
  look. What is node-wide stays here: the probe of every live session's build (`Stale.builds_watch/1`, once per
  tick, its snapshot is broadcast to every edge as `{:builds_looks, snap}`) and the ghost-server sweep.
  """
  use GenServer
  alias Polianka.Edge.{Router, Tick}

  @vsn 3
  alias Polianka.Edge.Node.Env
  alias Polianka.Edge.Runtime.{Mirror, Restarts, Stale}
  alias Polianka.Jcode.Builds

  # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
  def name(inst), do: Module.concat(inst, Tick)

  def child_spec({inst, opts}), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [{inst, opts}]}, type: :worker}

  def start_link({inst, opts}), do: GenServer.start_link(__MODULE__, {inst, opts}, name: name(inst))

  defmodule State do
    @moduledoc false
    @enforce_keys [:inst]
    defstruct [:inst, :st, vsn: 3]
  end

  @impl true
  def init({inst, opts}) do
    Tick.Server.start(self(), :tick, opts[:root_watch_ms] || 30_000)
    {:ok, %State{inst: inst}}
  end

  @doc "Run one tick now and wait for every topic edge to have applied its part (tests, `Runtime.tick/1`)."
  def tick_now(inst) do
    GenServer.call(name(inst), :tick, 30_000)
    Router.barrier(inst, 30_000)
  end

  @impl true
  def handle_call(:tick, _from, ctx), do: {:reply, :ok, run(ctx)}

  @impl true
  def handle_info(:tick, ctx), do: {:noreply, run(ctx)}

  def handle_info({:builds_looks, snap}, %{inst: inst} = ctx) do
    Builds.put(snap)
    Mirror.mput(Mirror.mirror_table(inst), :builds, {snap, System.os_time(:second)})
    for pid <- Router.edges(inst), do: send(pid, {:builds_looks, snap})
    {:noreply, %{ctx | st: ctx.st && %{ctx.st | builds_probing: nil}}}
  end

  def handle_info(_, ctx), do: {:noreply, ctx}

  @impl true
  def code_change(_old, %State{} = ctx, _extra), do: {:ok, %{ctx | vsn: @vsn, st: migrate_st(ctx.st)}}

  def code_change(_old, %{} = ctx, _extra),
    do: {:ok, struct(State, Map.put(ctx, :vsn, @vsn)) |> then(&%{&1 | st: migrate_st(&1.st)})}

  # the base state of the ticks: the topic edge state of an older vsn (a plain map before the struct) is migrated
  defp migrate_st(nil), do: nil
  defp migrate_st(st), do: Polianka.Edge.TopicEdge.State.migrate(st)

  defp run(%{inst: inst} = ctx) do
    for pid <- Router.edges(inst), do: send(pid, :root_watch)
    %{ctx | st: tick(ctx, inst)}
  end

  # node-wide probes on a state that carries only the probe bookkeeping (kept between ticks)
  # the base state is rebuilt every tick (autonomy and options change at runtime, a state cached at the first tick
  # went stale); only the probe bookkeeping is carried over
  defp tick(ctx, inst) do
    st = carry(Env.base_st(inst), ctx.st)
    st |> Stale.builds_watch() |> Restarts.ghost_sweep()
  end

  defp carry(fresh, nil), do: fresh
  defp carry(fresh, old), do: %{fresh | builds_probing: old.builds_probing, ghost_swept: old.ghost_swept}
end
