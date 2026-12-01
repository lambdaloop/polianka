defmodule JcodeSupervisor.Outbox do
  @moduledoc """
  Delivery queue for `deliver` events, kept in `$JCODE_HOME/supervisor/outbox.jsonl` (one `DeliverReq` body per
  line, oldest first) so events survive a supervisor or jcode Rust restart.

  `push/2` appends one line and fsyncs it. `ack/2` drops an event and rewrites the file (temp file, fsync, rename).
  A line that does not parse is skipped with a warning (for example a torn last line after a crash), and `load/1`
  ends such a line with a newline so the next append starts clean. A failed write is logged and the event stays
  queued in memory (the next successful rewrite stores it).

  Held events (Rust answered `held`: the session is not live) stay queued with the time they were first held,
  kept in `outbox.held.json` next to the queue (a JSON object `event_id => unix ms`, rewritten by temp file and
  rename). The queue file itself is unchanged, so an older queue without that file loads with nothing held; marks
  of events that are no longer queued are dropped on load.
  """

  require Logger

  defstruct [:path, events: [], held: %{}]

  @type t :: %__MODULE__{path: Path.t(), events: [map()], held: %{String.t() => integer()}}

  @doc "`$JCODE_HOME/supervisor/outbox.jsonl` (`JCODE_HOME` defaults to `~/.jcode`)."
  def default_path(env \\ System.get_env()) do
    home =
      case Map.get(env, "JCODE_HOME") do
        nil -> Path.join(System.user_home!(), ".jcode")
        "" -> Path.join(System.user_home!(), ".jcode")
        dir -> dir
      end

    Path.join([home, "supervisor", "outbox.jsonl"])
  end

  @doc "Reads the queue at `path` (missing file: empty queue)."
  def load(path) do
    events =
      case File.read(path) do
        {:ok, data} ->
          if data != "" and not String.ends_with?(data, "\n"), do: write(path, [:append], "\n")

          data
          |> String.split("\n", trim: true)
          |> Enum.flat_map(&decode_line(&1, path))
          |> Enum.uniq_by(& &1["event_id"])

        {:error, :enoent} ->
          []

        {:error, reason} ->
          Logger.warning("jcode-supervisor: cannot read #{path}: #{inspect(reason)}")
          []
      end

    ids = MapSet.new(events, & &1["event_id"])
    held = path |> load_held() |> Map.filter(fn {id, _at} -> MapSet.member?(ids, id) end)
    %__MODULE__{path: path, events: events, held: held}
  end

  @doc "The file with the held marks of the queue at `path`."
  def held_path(path), do: Path.rootname(path) <> ".held.json"

  defp load_held(path) do
    file = held_path(path)

    case File.read(file) do
      {:ok, data} ->
        case JSON.decode(data) do
          {:ok, map} when is_map(map) ->
            for {id, at} <- map, is_binary(id) and is_integer(at), into: %{}, do: {id, at}

          _ ->
            Logger.warning("jcode-supervisor: ignoring a bad #{file}")
            %{}
        end

      {:error, :enoent} ->
        %{}

      {:error, reason} ->
        Logger.warning("jcode-supervisor: cannot read #{file}: #{inspect(reason)}")
        %{}
    end
  end

  @doc "Unacked events, oldest first."
  def events(%__MODULE__{events: events}), do: events

  @doc "Appends an event (ignored when its `event_id` is already queued)."
  def push(%__MODULE__{} = box, event) do
    if Enum.any?(box.events, &(&1["event_id"] == event["event_id"])) do
      box
    else
      write(box.path, [:append], JSON.encode!(event) <> "\n")
      %{box | events: box.events ++ [event]}
    end
  end

  @doc "Removes an acked event (and its held mark) and rewrites the file."
  def ack(%__MODULE__{} = box, event_id) do
    if Enum.any?(box.events, &(&1["event_id"] == event_id)) do
      box = %{box | events: Enum.reject(box.events, &(&1["event_id"] == event_id))}
      rewrite(box)

      if Map.has_key?(box.held, event_id) do
        box = %{box | held: Map.delete(box.held, event_id)}
        rewrite_held(box)
        box
      else
        box
      end
    else
      box
    end
  end

  @doc "Marks a queued event held at `now_ms` (unix ms). An event already held keeps its first time."
  def hold(%__MODULE__{} = box, event_id, now_ms) do
    if Map.has_key?(box.held, event_id) or not Enum.any?(box.events, &(&1["event_id"] == event_id)) do
      box
    else
      box = %{box | held: Map.put(box.held, event_id, now_ms)}
      rewrite_held(box)
      box
    end
  end

  @doc "Whether the event is held."
  def held?(%__MODULE__{held: held}, event_id), do: Map.has_key?(held, event_id)

  @doc "Held events whose hold started `hold_ms` or more before `now_ms`, oldest queued first."
  def expired(%__MODULE__{} = box, now_ms, hold_ms) do
    Enum.filter(box.events, fn event ->
      case Map.fetch(box.held, event["event_id"]) do
        {:ok, at} -> now_ms - at >= hold_ms
        :error -> false
      end
    end)
  end

  defp rewrite_held(box) do
    file = held_path(box.path)

    if box.held == %{} do
      case File.rm(file) do
        :ok -> :ok
        {:error, :enoent} -> :ok
        {:error, reason} -> Logger.error("jcode-supervisor: cannot remove #{file}: #{inspect(reason)}")
      end
    else
      tmp = file <> ".tmp"

      with :ok <- write(tmp, [:write], JSON.encode!(box.held)),
           :ok <- File.rename(tmp, file) do
        :ok
      else
        {:error, reason} ->
          Logger.error("jcode-supervisor: cannot rewrite #{file}: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  defp rewrite(box) do
    tmp = box.path <> ".tmp"
    data = Enum.map(box.events, &[JSON.encode!(&1), "\n"])

    with :ok <- write(tmp, [:write], data),
         :ok <- File.rename(tmp, box.path) do
      :ok
    else
      {:error, reason} ->
        Logger.error("jcode-supervisor: cannot rewrite #{box.path}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # Writes and fsyncs; errors are logged and returned, never raised.
  defp write(path, mode, data) do
    with :ok <- File.mkdir_p(Path.dirname(path)),
         {:ok, io} <- :file.open(path, mode ++ [:binary, :raw]) do
      result =
        with :ok <- :file.write(io, data), do: :file.sync(io)

      :file.close(io)
      if result != :ok, do: Logger.error("jcode-supervisor: cannot write #{path}: #{inspect(result)}")
      result
    else
      {:error, reason} ->
        Logger.error("jcode-supervisor: cannot write #{path}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp decode_line(line, path) do
    case JSON.decode(line) do
      {:ok, %{"event_id" => id} = event} when is_binary(id) ->
        [event]

      _ ->
        Logger.warning("jcode-supervisor: skipping a bad line in #{path}")
        []
    end
  end
end
