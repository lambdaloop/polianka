defmodule Polianka.Config.Loader do
  @moduledoc "Loads the config files at boot and reloads them when an mtime changes (5 s poll, works on network file systems)."
  use GenServer

  # vsn 1: the state is a struct (before this module had no @vsn and a plain map with the same keys)
  @vsn 1

  defmodule State do
    @moduledoc false
    @enforce_keys [:poll_ms]
    defstruct [:files, :stamps, :poll_ms]
  end

  @poll_ms 5_000

  @doc "Start the loader. `name: nil` leaves it unregistered (tests)."
  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)

  @impl true
  def init(opts) do
    files = Keyword.get(opts, :files)
    st = %State{files: files, stamps: nil, poll_ms: Keyword.get(opts, :poll_ms, @poll_ms)}
    {:ok, check(st, true), {:continue, :schedule}}
  end

  @impl true
  def handle_continue(:schedule, st) do
    Process.send_after(self(), :poll, st.poll_ms)
    {:noreply, st}
  end

  @impl true
  def handle_info(:poll, st) do
    Process.send_after(self(), :poll, st.poll_ms)
    {:noreply, check(st, false)}
  end

  def handle_info(_, st), do: {:noreply, st}

  defp check(st, force?) do
    files = st.files || Polianka.Config.files()
    stamps = for {l, p} <- files, do: {l, p && stamp(p)}
    if force? or stamps != st.stamps, do: Polianka.Config.reload(files)
    %{st | stamps: stamps}
  end

  defp stamp(path) do
    case File.stat(path, time: :posix) do
      {:ok, s} -> {s.mtime, s.size}
      _ -> nil
    end
  end
end
