defmodule Polianka.ReadTiming do
  @moduledoc """
  Read-path timing (read model, measure step). Listens to the page-read spans and the Topic.Server table reads,
  keeps up to 2,000 samples per key and appends one JSON line per key (`count`, `p50_ms`, `p99_ms`, `max_ms`) to
  `<data_dir>/parity/read_timing.jsonl` every `:flush_ms` (default 10 min), then starts a fresh window.
  The decision rule for PageCache keys: keep a memo only if the compute from rows is over 20 ms at p50.
  Handlers only cast, so a read never waits on this process.
  """
  alias Polianka.Persist.Raw

  use GenServer

  @vsn 2
  @events [[:polianka, :page_read, :stop], [:polianka, :topic, :rows]]
  @max_samples 2_000
  @flush_ms 600_000

  # vsn 2: struct (vsn 1 was a plain map with the same fields)
  defmodule State do
    @moduledoc false
    @enforce_keys [:file, :flush_ms, :hid]
    defstruct [:file, :flush_ms, :hid, samples: %{}]
  end

  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  @doc "Write the current window now and reset it (tests, shutdown)."
  def flush(name \\ __MODULE__), do: GenServer.call(name, :flush, 5_000)

  @doc "p50, p99 and max of a list of numbers (nearest rank), or nil when empty."
  def percentiles([]), do: nil

  def percentiles(xs) do
    s = Enum.sort(xs)
    n = length(s)
    at = fn p -> Enum.at(s, min(n - 1, max(0, ceil(p * n) - 1))) end
    %{count: n, p50: at.(0.5), p99: at.(0.99), max: List.last(s)}
  end

  @impl true
  def init(opts) do
    name = opts[:name] || __MODULE__
    dir = Path.join(opts[:dir] || Polianka.Config.get(:data_dir), "parity")
    File.mkdir_p!(dir)
    hid = {__MODULE__, name}
    :telemetry.attach_many(hid, @events, &__MODULE__.handle_event/4, name)
    flush_ms = opts[:flush_ms] || @flush_ms
    Process.send_after(self(), :tick, flush_ms)
    {:ok, %State{file: Path.join(dir, "read_timing.jsonl"), flush_ms: flush_ms, hid: hid}}
  end

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)

  @impl true
  def terminate(_, st), do: :telemetry.detach(st.hid)

  @doc false
  def handle_event([:polianka, :page_read, :stop], %{duration: d}, meta, name) do
    GenServer.cast(name, {:sample, {:page, page_key(meta)}, System.convert_time_unit(d, :native, :microsecond) / 1000})
  end

  def handle_event([:polianka, :topic, :rows], %{us: us}, meta, name) do
    GenServer.cast(name, {:sample, {:rows, meta[:table]}, us / 1000})
  end

  def handle_event(_, _, _, _), do: :ok

  defp page_key(%{read: f} = meta) when is_function(f) do
    info = Function.info(f)
    %{via: meta[:via], fun: "#{inspect(info[:module])}.#{info[:name]}"}
  end

  defp page_key(meta), do: %{via: meta[:via]}

  @impl true
  def handle_cast({:sample, key, ms}, st) do
    xs = Map.get(st.samples, key, [])
    xs = if length(xs) >= @max_samples, do: [ms | Enum.take(xs, @max_samples - 1)], else: [ms | xs]
    {:noreply, %{st | samples: Map.put(st.samples, key, xs)}}
  end

  @impl true
  def handle_call(:flush, _from, st), do: {:reply, :ok, write(st)}

  @impl true
  def handle_info(:tick, st) do
    Process.send_after(self(), :tick, st.flush_ms)
    {:noreply, write(st)}
  end

  def handle_info(_, st), do: {:noreply, st}

  defp write(%{samples: s} = st) when map_size(s) == 0, do: st

  defp write(st) do
    at = DateTime.utc_now() |> DateTime.to_iso8601()

    lines =
      for {{kind, k}, xs} <- st.samples, p = percentiles(xs), into: "" do
        JSON.encode!(%{
          at: at,
          kind: kind,
          key: inspect(k),
          count: p.count,
          p50_ms: r(p.p50),
          p99_ms: r(p.p99),
          max_ms: r(p.max)
        }) <> "\n"
      end

    Raw.append(:log, st.file, lines)
    %{st | samples: %{}}
  end

  defp r(x), do: Float.round(x * 1.0, 2)
end
