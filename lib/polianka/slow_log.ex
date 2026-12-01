defmodule Polianka.SlowLog do
  @moduledoc """
  Slow-call log (§13a, plan phase 4). Telemetry handlers flag any call over
  its threshold:

  | event | measurement | threshold |
  |---|---|---|
  | `[:polianka, :guard, :gate]` | `us` | 50 ms |
  | `[:polianka, :store, :commit]` | `us` | 500 ms |
  | `[:polianka, :git]` | `ms` | 2 s |
  | `[:polianka, :turn_call]` (Session.Server calls on the turn path) | `ms` | 1 s |
  | `[:polianka, :edge, :runtime, :msg, :stop]` (every Edge.Runtime callback, tagged `call:cmd/spawn`) | `duration` | 1 s |
  | `[:polianka, :root, :call]` (Root.Server sweep and root view build, tagged `call`) | `ms` | 100 ms |
  | `[:polianka, :topic, :rows]` (a topic row read; reads are ETS lookups now, nothing in lib emits it) | `ms` | 50 ms |
  | `[:polianka, :page_read, :stop]` (`Pages.read` / `Data.read` spans) | `duration` | 200 ms |
  | `[:phoenix, :live_view, :mount, :stop]` | `duration` | 200 ms |
  | `[:phoenix, :live_view, :handle_event, :stop]` | `duration` | 200 ms |
  | `[:phoenix, :live_component, :handle_event, :stop]` | `duration` | 200 ms |

  LiveView 1.2 emits no `handle_info` telemetry; the slow `handle_info` work is
  the page reads, which the `:page_read` span covers. LiveView metadata is cut
  down to the view/component module and event name in the caller, so the
  socket is never copied.

  Each slow call is counted (`counts/0`, lock-free `:counters`) and written
  as one JSON line to `<data_dir>/slow.log`. The file rotates at 5 MB and
  keeps 2 old files (`slow.log.1`, `slow.log.2`). Handlers run in the caller
  and only cast to this process when a call is slow, so fast calls cost one
  comparison and nothing ever waits on the file.

  `note/3` adds lines of other kinds (`store_flush`: a group commit over `store_slow_flush_ms`;
  `queue_len` and `queue_summary` from `Polianka.QueueSampler`), without counters.

  Options: `:dir` (default the `:data_dir` env), `:max_bytes` (5 MB),
  `:keep` (2), `:thresholds` (map of kind => ms), `:name`.
  """
  alias Polianka.Persist.Raw

  use GenServer

  # vsn 1: the state is a struct (before this module had no @vsn and a plain map with the same keys)
  @vsn 1

  defmodule State do
    @moduledoc false
    @enforce_keys [:file, :size, :max, :keep, :hid, :name]
    defstruct [:file, :size, :max, :keep, :hid, :name]
  end

  require Logger

  @kinds [
    :gate,
    :commit,
    :git,
    :turn_call,
    :topic_rows,
    :page_read,
    :lv_mount,
    :lv_event,
    :lc_event,
    :runtime_msg,
    :root_call
  ]
  @events %{
    [:polianka, :guard, :gate] => :gate,
    [:polianka, :store, :commit] => :commit,
    [:polianka, :git] => :git,
    [:polianka, :turn_call] => :turn_call,
    [:polianka, :topic, :rows] => :topic_rows,
    [:polianka, :page_read, :stop] => :page_read,
    [:polianka, :edge, :runtime, :msg, :stop] => :runtime_msg,
    [:polianka, :root, :call] => :root_call,
    [:phoenix, :live_view, :mount, :stop] => :lv_mount,
    [:phoenix, :live_view, :handle_event, :stop] => :lv_event,
    [:phoenix, :live_component, :handle_event, :stop] => :lc_event
  }
  @thresholds %{
    gate: 50,
    commit: 500,
    git: 2_000,
    turn_call: 1_000,
    topic_rows: 50,
    page_read: 200,
    lv_mount: 200,
    lv_event: 200,
    lc_event: 200,
    runtime_msg: 1_000,
    root_call: 100
  }
  @max_bytes 5 * 1024 * 1024
  @keep 2

  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  @doc "Slow calls counted since start, per kind."
  def counts(name \\ __MODULE__) do
    case :persistent_term.get({__MODULE__, name}, nil) do
      nil -> Map.new(@kinds, &{&1, 0})
      %{counters: c} -> for {k, i} <- Enum.with_index(@kinds, 1), into: %{}, do: {k, :counters.get(c, i)}
    end
  end

  @doc """
  Write one line for a slow thing that has no telemetry event of its own (slow group commit, queue
  sampler). `kind` is any atom, not counted in `counts/0`. A cast: never blocks, a no-op when the log
  is not running.
  """
  def note(kind, ms, meta, name \\ __MODULE__) when is_atom(kind) and is_number(ms) and is_map(meta) do
    GenServer.cast(name, {:slow, kind, ms, meta})
  end

  @doc "Path of the current log file."
  def path(name \\ __MODULE__), do: GenServer.call(name, :path, 5_000)

  @doc "Wait until every slow call cast so far is written (tests)."
  def sync(name \\ __MODULE__), do: GenServer.call(name, :sync, 5_000)

  @doc "Default thresholds in ms."
  def thresholds, do: @thresholds

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    name = opts[:name] || __MODULE__
    dir = opts[:dir] || Polianka.Config.get(:data_dir)
    File.mkdir_p!(dir)
    file = Path.join(dir, "slow.log")
    th = Map.merge(@thresholds, opts[:thresholds] || %{})
    ctx = %{counters: :counters.new(length(@kinds), [:write_concurrency]), name: name, th: th}
    :persistent_term.put({__MODULE__, name}, ctx)
    hid = {__MODULE__, name}
    :telemetry.attach_many(hid, Map.keys(@events), &__MODULE__.handle_event/4, ctx)

    size =
      case File.stat(file) do
        {:ok, %{size: s}} -> s
        _ -> 0
      end

    {:ok,
     %State{
       file: file,
       size: size,
       max: opts[:max_bytes] || @max_bytes,
       keep: opts[:keep] || @keep,
       hid: hid,
       name: name
     }}
  end

  @doc false
  def handle_event(event, meas, meta, %{counters: c, name: name, th: th}) do
    kind = Map.fetch!(@events, event)

    ms =
      case meas do
        %{ms: ms} when is_number(ms) -> ms
        %{us: us} when is_number(us) -> us / 1000
        %{duration: d} when is_integer(d) -> System.convert_time_unit(d, :native, :microsecond) / 1000
        _ -> 0
      end

    if ms > th[kind] do
      :counters.add(c, index(kind), 1)
      GenServer.cast(name, {:slow, kind, ms, slim_meta(kind, meta)})
    end

    :ok
  end

  # LiveView metadata carries the whole socket: keep only what names the call
  defp slim_meta(kind, meta) when kind in [:lv_mount, :lv_event, :lc_event] and is_map(meta) do
    view =
      case meta[:socket] do
        %{view: v} -> v
        _ -> nil
      end

    %{view: view, event: meta[:event], component: meta[:component]}
    |> Map.reject(fn {_, v} -> is_nil(v) end)
  end

  defp slim_meta(_kind, meta) when is_map(meta), do: Map.delete(meta, :telemetry_span_context)
  defp slim_meta(_kind, meta), do: meta

  for {k, i} <- Enum.with_index(@kinds, 1), do: defp(index(unquote(k)), do: unquote(i))

  @impl true
  def handle_cast({:slow, kind, ms, meta}, st) do
    line =
      JSON.encode!(%{
        at: DateTime.utc_now() |> DateTime.to_iso8601(),
        kind: kind,
        ms: Float.round(ms / 1, 1),
        threshold_ms: :persistent_term.get({__MODULE__, st.name}, %{th: %{}}).th[kind],
        meta: safe_meta(meta)
      }) <> "\n"

    st = maybe_rotate(st, byte_size(line))

    case Raw.append(:log, st.file, line) do
      :ok ->
        {:noreply, %{st | size: st.size + byte_size(line)}}

      {:error, e} ->
        Logger.warning("slow log: write failed: #{inspect(e)}")
        {:noreply, st}
    end
  end

  @impl true
  def handle_call(:path, _f, st), do: {:reply, st.file, st}
  def handle_call(:sync, _f, st), do: {:reply, :ok, st}

  @impl true
  def terminate(_why, st) do
    :telemetry.detach(st.hid)
    :persistent_term.erase({__MODULE__, st.name})
    :ok
  end

  # slow.log -> slow.log.1 -> ... -> slow.log.<keep>; the oldest is dropped
  defp maybe_rotate(%{size: size, max: max} = st, add) when size > 0 and size + add > max do
    File.rm(st.file <> ".#{st.keep}")
    for i <- (st.keep - 1)..1//-1, do: Raw.rename(:log, st.file <> ".#{i}", st.file <> ".#{i + 1}")
    if st.keep > 0, do: Raw.rename(:log, st.file, st.file <> ".1"), else: File.rm(st.file)
    %{st | size: 0}
  end

  defp maybe_rotate(st, _), do: st

  defp safe_meta(meta) when is_map(meta) do
    Map.new(meta, fn {k, v} ->
      {to_string(k), meta_val(v)}
    end)
  end

  defp safe_meta(_), do: %{}

  defp meta_val(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v), do: v
  defp meta_val(v) when is_atom(v), do: Atom.to_string(v)
  defp meta_val(v), do: inspect(v, limit: 20)
end
