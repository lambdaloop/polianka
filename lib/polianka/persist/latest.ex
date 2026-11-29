defmodule Polianka.Persist.Latest do
  @moduledoc """
  Coalescing state-file writer for one owner process (a GenServer), kept off its call path.

  `new/2` starts a writer process for the calling owner. `put/2` sends the bytes to it and
  returns at once. The writer writes the newest of the bytes queued when it looks (a burst of
  saves becomes one write of the latest): with a `kind` through `Polianka.Persist.put_bytes/3`
  (the kind's store), without one with `Polianka.EventStore.Fsync.write_atomic/2`.

  The writer is not linked to the owner and monitors it. If the owner is killed, the writer still
  writes every save the owner sent before the exit, then stops: a crash of the owner loses no
  save. Only a power loss or OS crash can lose the write in flight.

  `flush/2` is the synchronous barrier (shutdown, tests): it returns once every save sent before
  it is on disk.
  """
  require Logger
  alias Polianka.EventStore.Fsync
  alias Polianka.Persist.Latest.Index

  @enforce_keys [:pid, :file]
  defstruct [:pid, :file, :label, :kind]

  @type t :: %__MODULE__{pid: pid(), file: Path.t(), label: term()}

  @doc "Start the writer for `file`, on behalf of the calling process (the owner)."
  @spec new(Path.t(), term(), atom() | nil) :: t()
  def new(file, label \\ nil, kind \\ nil) do
    owner = self()
    pid = spawn(fn -> loop(file, label, kind, Process.monitor(owner)) end)
    Index.put(file, pid, owner)
    %__MODULE__{pid: pid, file: file, label: label, kind: kind}
  end

  @doc """
  Wait until the last writer for `file` has exited (at most `timeout` ms). A new owner calls this
  before it reads the file, so it never reads a state the previous owner's writer is still writing.
  When the previous owner is still alive it is not a restart (a second owner on the same file):
  nothing is waited for.
  """
  @spec settle(Path.t(), non_neg_integer()) :: :ok | :timeout
  def settle(file, timeout \\ 15_000) do
    case Index.get(file) do
      {pid, owner} when is_pid(pid) ->
        if Process.alive?(owner), do: :ok, else: await_exit(pid, file, timeout)

      _ ->
        :ok
    end
  end

  defp await_exit(pid, file, timeout) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      timeout ->
        Process.demonitor(ref, [:flush])
        Logger.error("state writer for #{file} still running after #{timeout} ms")
        :timeout
    end
  end

  @doc "Queue `bytes` for the file. Returns at once."
  @spec put(t(), binary()) :: t()
  def put(%__MODULE__{pid: pid} = w, bytes) do
    send(pid, {:put, bytes})
    w
  end

  @doc "Wait until every save sent before this call is on disk (at most `timeout` ms)."
  @spec flush(t(), non_neg_integer()) :: :ok | {:error, term()}
  def flush(%__MODULE__{pid: pid}, timeout \\ 15_000) do
    ref = Process.monitor(pid)
    tag = make_ref()
    send(pid, {:flush, self(), tag})

    receive do
      {^tag, :ok} ->
        Process.demonitor(ref, [:flush])
        :ok

      {:DOWN, ^ref, :process, _, reason} ->
        {:error, {:writer_down, reason}}
    after
      timeout ->
        Process.demonitor(ref, [:flush])
        {:error, :timeout}
    end
  end

  # messages are handled in order: a flush reply means every earlier save has been written
  defp loop(file, label, kind, owner_ref) do
    receive do
      {:put, bytes} ->
        write(file, label, kind, newest(bytes))
        loop(file, label, kind, owner_ref)

      {:flush, from, tag} ->
        send(from, {tag, :ok})
        loop(file, label, kind, owner_ref)

      {:DOWN, ^owner_ref, :process, _, _} ->
        :ok
    end
  end

  # the newest of the saves already queued, so a burst costs one write
  defp newest(bytes) do
    receive do
      {:put, newer} -> newest(newer)
    after
      0 -> bytes
    end
  end

  defp store(file, nil, bytes), do: Fsync.write_atomic(file, bytes)
  defp store(file, kind, bytes), do: Polianka.Persist.put_bytes(kind, file, bytes)

  defp write(file, label, kind, bytes) do
    case store(file, kind, bytes) do
      :ok ->
        :ok

      e ->
        Logger.error("state save failed #{inspect(label)}: #{inspect(e)}")
    end
  rescue
    e -> Logger.error("state save failed #{inspect(label)}: #{Exception.message(e)}")
  end
end

defmodule Polianka.Persist.Latest.Index do
  @moduledoc """
  Maps each state file to its last writer and that writer's owner, for `Latest.settle/2`.

  A named process, not `:persistent_term`: replacing a `:persistent_term` key on every owner
  start forces a global GC that scans all processes, which stalls every busy process.
  Started by the application; `put/3` and `get/1` do nothing when it is not running.
  """
  use GenServer

  # vsn 1: the state is a struct (before this module had no @vsn and the state was the bare file => {pid, owner} map)
  @vsn 1

  defmodule State do
    @moduledoc false
    # files: state file => {last writer pid, its owner}
    defstruct files: %{}
  end

  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc false
  def put(file, pid, owner) do
    if Process.whereis(__MODULE__), do: GenServer.call(__MODULE__, {:put, file, pid, owner}, 5_000)
    :ok
  end

  @doc false
  def get(file) do
    if Process.whereis(__MODULE__), do: GenServer.call(__MODULE__, {:get, file}, 5_000), else: nil
  end

  @impl true
  def init(_), do: {:ok, %State{}}

  @impl true
  def code_change(_old, %State{} = st, _extra), do: {:ok, st}
  def code_change(_old, files, _extra) when is_map(files), do: {:ok, %State{files: files}}

  @impl true
  def handle_call({:put, file, pid, owner}, _from, st) do
    # forget the file when its holder dies, or the map grows by one entry per distinct state file for ever
    if is_pid(pid), do: Process.monitor(pid)
    {:reply, :ok, %{st | files: Map.put(st.files, file, {pid, owner})}}
  end

  def handle_call({:get, file}, _from, st), do: {:reply, Map.get(st.files, file), st}

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, st) do
    {:noreply, %{st | files: Map.reject(st.files, fn {_file, {p, _owner}} -> p == pid end)}}
  end

  def handle_info(_msg, st), do: {:noreply, st}
end
