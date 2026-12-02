defmodule Polianka.Host.IdleExit do
  @moduledoc """
  Stops an on-demand host node (step 7b, `host_node: true`) once it has nothing to do.

  Every `tick_ms` it counts linked jcode clients (`Polianka.Host.list/0`) and live sessions in
  `Polianka.Edge.Runtime`. When both are zero for `idle_ms` without a break, after a boot grace of
  `grace_ms`, it logs once and calls `stop` (default `System.stop(0)`). Any work resets the idle clock.

  Opts: `:idle_ms` (default config `:host_idle_ms`), `:grace_ms` (120_000), `:tick_ms` (10_000),
  `:stop`, `:linked`, `:live`, `:now` (0-arity funs; defaults are external captures, R6).
  """
  use GenServer
  require Logger

  @live ~w(starting working idle waiting blocked running waiting_ask live)

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc false
  def stop_node, do: System.stop(0)

  @doc false
  def linked_count do
    # Host.list/0 reads [] when its table is gone: a missing registry must not look idle
    if Process.whereis(Polianka.Host.Registry), do: length(Polianka.Host.list()), else: raise("host registry down")
  end

  @doc false
  def live_count do
    Polianka.Edge.Runtime.sessions()
    |> Map.values()
    |> Enum.count(&(is_map(&1) and Map.get(&1, "status") in @live))
  end

  @doc false
  def now_ms, do: System.monotonic_time(:millisecond)

  @impl true
  def init(opts) do
    st = %{
      idle_ms: Keyword.get(opts, :idle_ms) || Polianka.Config.get(:host_idle_ms) || 60_000,
      grace_ms: Keyword.get(opts, :grace_ms, 120_000),
      tick_ms: Keyword.get(opts, :tick_ms, 10_000),
      stop: Keyword.get(opts, :stop, &__MODULE__.stop_node/0),
      linked: Keyword.get(opts, :linked, &__MODULE__.linked_count/0),
      live: Keyword.get(opts, :live, &__MODULE__.live_count/0),
      now: Keyword.get(opts, :now, &__MODULE__.now_ms/0),
      started: nil,
      idle_since: nil,
      stopped: false
    }

    st = %{st | started: st.now.()}
    schedule(st)
    {:ok, st}
  end

  @impl true
  def handle_info(:tick, %{stopped: true} = st), do: {:noreply, st}

  def handle_info(:tick, st) do
    st = check(st)
    unless st.stopped, do: schedule(st)
    {:noreply, st}
  end

  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def code_change(_old, st, _extra), do: {:ok, st}

  defp check(st) do
    now = st.now.()
    busy = count(st.linked) + count(st.live)

    cond do
      busy > 0 ->
        %{st | idle_since: nil}

      is_nil(st.idle_since) ->
        maybe_stop(%{st | idle_since: now}, now)

      true ->
        maybe_stop(st, now)
    end
  end

  defp maybe_stop(st, now) do
    if now - st.started >= st.grace_ms and now - st.idle_since >= st.idle_ms do
      Logger.info("host node idle for #{now - st.idle_since} ms (no linked jcode, no live session): stopping")
      st.stop.()
      %{st | stopped: true}
    else
      st
    end
  end

  # a failing probe counts as work: never stop a node because a count crashed
  defp count(f) do
    case Polianka.Safe.run(:host_idle_exit_probe, f, 1) do
      n when is_integer(n) and n >= 0 -> n
      _ -> 1
    end
  end

  defp schedule(st), do: Process.send_after(self(), :tick, st.tick_ms)
end
