defmodule Polianka.Edge.Tick.Server do
  @moduledoc """
  The manager-watch tick as its own process (step 10): sends `msg` to `target` every `ms` milliseconds, so the
  schedule no longer lives in the runtime's state. It dies with the target (linked) and holds no other state.
  `ms` of 0 or less never starts it (`start/3` returns `:ignore`).
  """
  use GenServer

  @vsn 2

  defmodule State do
    @moduledoc false
    @enforce_keys [:target, :msg, :ms]
    defstruct [:target, :msg, :ms, vsn: 2]
  end

  @doc "Start the ticker linked to the caller."
  @spec start(pid, term, integer) :: GenServer.on_start() | :ignore
  def start(target, msg, ms) when is_integer(ms) and ms > 0, do: GenServer.start_link(__MODULE__, {target, msg, ms})
  def start(_target, _msg, _ms), do: :ignore

  @impl true
  def init({target, msg, ms}) do
    Process.send_after(self(), :tick, ms)
    {:ok, %State{target: target, msg: msg, ms: ms}}
  end

  @impl true
  def handle_info(:tick, %{target: t, msg: msg, ms: ms} = st) do
    send(t, msg)
    Process.send_after(self(), :tick, ms)
    {:noreply, st}
  end

  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def code_change(_old, %State{} = st, _extra), do: {:ok, %{st | vsn: @vsn}}
  def code_change(_old, %{} = st, _extra), do: {:ok, struct(State, Map.put(st, :vsn, @vsn))}
end
