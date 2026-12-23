defmodule Polianka.EventStore.BlobMirror do
  @moduledoc """
  Copies content-addressed blob files (`<src>/<ab>/<rest>`) to a mirror on the backup
  filesystem (`dst`), so a core.db on local disk still has its blobs off the machine.
  Blobs never change once written, so a file present in the mirror is done: the first
  pass compares the two trees, later passes copy only names not mirrored yet. Copies are
  temp + rename, run in a task under `Polianka.Tasks` every `every_ms` (default 10 min),
  never inside the store or a request.
  """
  alias Polianka.Persist.Raw

  use GenServer
  require Logger

  @vsn 2
  @every 600_000

  defmodule State do
    @moduledoc false
    # vsn 2: struct (vsn 1 was a plain map with the same keys)
    @enforce_keys [:src, :dst, :every]
    defstruct [:src, :dst, :every, :task, vsn: 2, done: MapSet.new(), waiters: []]
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  @doc "Run one pass now and wait for it (tests, scripts)."
  def sync(server \\ __MODULE__, timeout \\ 600_000), do: GenServer.call(server, :sync, timeout)

  @impl true
  def init(opts) do
    st = %State{
      src: Keyword.fetch!(opts, :src),
      dst: Keyword.fetch!(opts, :dst),
      every: opts[:every_ms] || @every
    }

    Process.send_after(self(), :tick, opts[:first_ms] || 30_000)
    {:ok, st}
  end

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: %{st | vsn: @vsn}
  defp migrate(st) when is_map(st), do: State |> struct(st) |> migrate()

  @impl true
  def handle_call(:sync, from, st), do: {:noreply, start(%{st | waiters: [from | st.waiters]})}

  @impl true
  def handle_info(:tick, st) do
    Process.send_after(self(), :tick, st.every)
    {:noreply, start(st)}
  end

  def handle_info({ref, {:mirrored, done, copied, failed}}, %{task: %Task{ref: ref}} = st) do
    Process.demonitor(ref, [:flush])
    if copied > 0 or failed > 0, do: Logger.info("blob mirror: copied #{copied}, failed #{failed} -> #{st.dst}")
    Polianka.BackupStatus.blob_mirror(st.dst, copied, failed)
    Enum.each(st.waiters, &GenServer.reply(&1, {:ok, copied, failed}))
    {:noreply, %{st | done: done, task: nil, waiters: []}}
  end

  def handle_info({:DOWN, ref, :process, _, why}, %{task: %Task{ref: ref}} = st) do
    Logger.warning("blob mirror pass failed: #{inspect(why)}")
    Polianka.BackupStatus.blob_mirror(st.dst, 0, 0, inspect(why))
    Enum.each(st.waiters, &GenServer.reply(&1, {:error, why}))
    {:noreply, %{st | task: nil, waiters: []}}
  end

  def handle_info(_, st), do: {:noreply, st}

  defp start(%{task: %Task{}} = st), do: st

  defp start(st) do
    %{src: src, dst: dst, done: done} = st
    task = Task.Supervisor.async_nolink(Polianka.Tasks, fn -> pass(src, dst, done) end)
    %{st | task: task}
  end

  @doc false
  def pass(src, dst, done) do
    names = list(src)
    todo = Enum.reject(names, &MapSet.member?(done, &1))

    {done, copied, failed} =
      Enum.reduce(todo, {done, 0, 0}, fn rel, {d, c, f} ->
        case copy(Path.join(src, rel), Path.join(dst, rel)) do
          :exists -> {MapSet.put(d, rel), c, f}
          :ok -> {MapSet.put(d, rel), c + 1, f}
          {:error, _} -> {d, c, f + 1}
        end
      end)

    {:mirrored, done, copied, failed}
  end

  defp list(src) do
    case Polianka.Fs.ls(src) do
      {:ok, ds} ->
        for d <- ds,
            byte_size(d) == 2,
            {:ok, fs} <- [Polianka.Fs.ls(Path.join(src, d))],
            f <- fs,
            not String.contains?(f, ".tmp"),
            do: Path.join(d, f)

      _ ->
        []
    end
  end

  defp copy(from, to) do
    if Polianka.Fs.exists?(to) do
      :exists
    else
      tmp = to <> ".tmp-" <> Integer.to_string(System.unique_integer([:positive]))

      with :ok <- Polianka.Fs.mkdir_p(Path.dirname(to)),
           {:ok, _} <- Polianka.Fs.copy(from, tmp),
           :ok <- Raw.rename(:blob, tmp, to) do
        :ok
      else
        e ->
          Polianka.Fs.rm(tmp)
          {:error, e}
      end
    end
  end
end
