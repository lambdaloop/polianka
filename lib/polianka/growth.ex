defmodule Polianka.Growth do
  @moduledoc """
  Disk growth for /health (spec 22). Every `@every` ms a task measures core.db, search.db, edge.db,
  the blob store, the backups and `var/`, appends the sample to `<data_dir>/growth.json` (90 days kept)
  and `report/1` derives, per file group, size and growth per day from the oldest sample at least a day
  old, and per disk its free space and days until full at the total growth of what lives on it.
  `warnings/1` alarms when a disk is more than 80 % used.
  """
  use GenServer

  # vsn 1: the state is a struct (before this module had no @vsn and a plain map with the same keys)
  @vsn 1

  defmodule State do
    @moduledoc false
    @enforce_keys [:o]
    defstruct [:o, task: nil]
  end

  require Logger

  @every 6 * 3_600_000
  @keep_ms 90 * 86_400_000
  @alarm 0.8
  @key {__MODULE__, :report}

  # --- pure parts ---
  @doc "Bytes under `path` (a file, or a dir summed; symlinks are not followed)."
  def size(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular, size: s}} ->
        s

      {:ok, %{type: :directory}} ->
        case File.ls(path) do
          {:ok, names} -> names |> Enum.map(&size(Path.join(path, &1))) |> Enum.sum()
          _ -> 0
        end

      _ ->
        0
    end
  end

  @doc """
  `samples` is a list of `%{"at_ms" => ms, "sizes" => %{name => bytes}}` (any order); `now` ms. Returns
  `%{name => %{bytes, per_day}}` where `per_day` is nil until a sample at least a day old exists.
  """
  def rates(samples, now) do
    sorted = Enum.sort_by(samples, & &1["at_ms"])
    latest = List.last(sorted)

    if latest == nil do
      %{}
    else
      base = Enum.find(sorted, &(latest["at_ms"] - &1["at_ms"] >= 86_400_000))

      Map.new(latest["sizes"], fn {k, v} ->
        per_day =
          if base && Map.has_key?(base["sizes"], k) do
            days = (latest["at_ms"] - base["at_ms"]) / 86_400_000
            round((v - base["sizes"][k]) / days)
          end

        {k, %{bytes: v, per_day: per_day}}
      end)
      |> tap(fn _ -> now end)
    end
  end

  @doc """
  `disks` is `[%{mount, total, free, names: [name]}]`. Adds `used_pct`, `alarm` (used at or above 80 %) and
  `days_left` (free / summed positive growth of its names; nil with no growth).
  """
  def disks(disks, rates) do
    for d <- disks do
      grow = d.names |> Enum.map(&(get_in(rates, [&1, :per_day]) || 0)) |> Enum.sum()
      used = if d.total > 0, do: (d.total - d.free) / d.total, else: 0.0

      %{
        mount: d.mount,
        total: d.total,
        free: d.free,
        used_pct: Float.round(used * 100, 1),
        alarm: used >= @alarm,
        grow_per_day: grow,
        days_left: if(grow > 0, do: Float.round(d.free / grow, 1))
      }
    end
  end

  @doc "Health warnings for a report (`%{disks: [...]}`)."
  def warnings(nil), do: []

  def warnings(%{disks: ds}) do
    for d <- ds,
        d.alarm,
        do: %{
          topic: nil,
          warning:
            "Disk #{d.mount} is #{d.used_pct}% full" <>
              if(d.days_left, do: ", full in about #{d.days_left} days.", else: ".")
        }
  end

  @doc "The last report (nil before the first sample)."
  def report, do: :persistent_term.get(@key, nil)

  @doc "`{total, free}` bytes of the filesystem holding `path` (from `df`), or nil."
  def df(path) do
    case System.cmd("df", ["-Pk", path], stderr_to_stdout: true, env: [{"LC_ALL", "C"}]) do
      {out, 0} ->
        with [_, line | _] <- String.split(out, "\n", trim: true),
             [_, tot, _used, avail, _pct | mount] <- String.split(line),
             {t, _} <- Integer.parse(tot),
             {a, _} <- Integer.parse(avail),
             do: %{total: t * 1024, free: a * 1024, mount: Enum.join(mount, " ")},
             else: (_ -> nil)

      _ ->
        nil
    end
  rescue
    _e -> nil
  end

  @doc "Measure `targets` (`%{name => path}`), append to `file`, return the report."
  def sample(targets, file, now \\ System.system_time(:millisecond)) do
    sizes = Map.new(targets, fn {k, p} -> {k, size(p)} end)
    old = read(file) |> Enum.filter(&(now - &1["at_ms"] < @keep_ms))
    all = old ++ [%{"at_ms" => now, "sizes" => sizes}]
    Polianka.Persist.put_bytes(:growth_history, file, JSON.encode!(all))
    rates = rates(all, now)
    %{at_ms: now, files: rates, disks: disks(mounts(targets), rates)}
  end

  defp mounts(targets) do
    targets
    |> Enum.flat_map(fn {k, p} -> if d = df(p), do: [{k, d}], else: [] end)
    |> Enum.group_by(fn {_, d} -> d.mount end)
    |> Enum.map(fn {_, l} -> Map.put(elem(hd(l), 1), :names, Enum.map(l, &elem(&1, 0))) end)
  end

  defp read(file) do
    with {:ok, b} <- File.read(file), {:ok, l} when is_list(l) <- JSON.decode(b), do: l, else: (_ -> [])
  end

  # --- server ---
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)

  @impl true
  def init(opts) do
    Process.send_after(self(), :sample, Keyword.get(opts, :first_ms, 120_000))
    {:ok, %State{o: opts}}
  end

  @impl true
  def handle_info(:sample, st) do
    Process.send_after(self(), :sample, @every)
    if st.task, do: {:noreply, st}, else: {:noreply, %{st | task: start(st)}}
  end

  def handle_info({ref, res}, %{task: %{ref: ref}} = st) do
    Process.demonitor(ref, [:flush])
    :persistent_term.put(@key, res)
    {:noreply, %{st | task: nil}}
  end

  def handle_info({:DOWN, _, _, _, reason}, st) do
    Logger.warning("growth sample failed: #{inspect(reason)}")
    {:noreply, %{st | task: nil}}
  end

  def handle_info(_, st), do: {:noreply, st}

  defp start(st) do
    cfg = Polianka.Config
    data = cfg.get(:data_dir)
    var = st.o[:var] || Path.expand("var")

    targets = %{
      "core.db" => Path.join(data, "core.db"),
      "search.db" => Path.join(data, "search.db"),
      "edge.db" => Path.join(data, "edge.db"),
      "blobs" => Path.join(data, "blobs"),
      "backups" => cfg.get(:backup_dir),
      "var" => var
    }

    Task.Supervisor.async_nolink(Polianka.Tasks, fn -> sample(targets, Path.join(data, "growth.json")) end)
  end
end
