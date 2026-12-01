defmodule JcodeSupervisor.Schedules do
  @moduledoc """
  The schedule table and its timers (protocol `schedule.create`, `schedule.cancel`, `schedule.list`). jcode Rust
  keeps the schedule content on disk (its ambient queue); this process only owns *when*: one
  `Process.send_after/3` timer per schedule. It lives as long as `JcodeSupervisor.Parent`, so timers survive a Rust
  reload. Nothing is written to disk: after every accepted `hello` Rust sends `schedule.create` again for every
  item in its queue.

  `create/2` is idempotent by `schedule_id`: the same body is a no-op, a changed body replaces the timer. Only `at`
  (RFC 3339) is supported; a body with `every` is refused (`bad_request`). A past-due `at` fires at once.

  At `at` the owner gets `{:schedules, {:fired, deliver_body}}` (a `DeliverReq` body: kind `schedule_fired`,
  `wake: false`, event id `schedule_fired-<schedule_id>`, payload `{schedule_id, at}`) and the schedule leaves the
  table. `cancel/2` of an unknown id is `:ok` (it may just have fired). Closing a session does not drop its
  schedules: a schedule may resume a closed session on purpose.
  """

  use GenServer
  require Logger

  @fields ~w(session_id schedule_id at every task target priority)
  # Process.send_after/3 takes at most 2^32 - 1 ms; longer waits re-arm.
  @max_wait_ms 86_400_000

  @doc "Starts the table. Option `:owner` (default the caller) gets `{:schedules, _}` messages."
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, Keyword.get(opts, :owner, self()))

  @doc "Creates or replaces a schedule from a `ScheduleCreateReq` body: `{:ok, %{\"next_fire_at\" => at}}` or `{:error, :bad_request, message}`."
  def create(server, body), do: GenServer.call(server, {:create, body})

  @doc "Cancels a schedule. Always `:ok` (an unknown id may already have fired)."
  def cancel(server, schedule_id), do: GenServer.call(server, {:cancel, schedule_id})

  @doc "`Schedule` maps, soonest first, filtered by `\"session_id\"` when given."
  def list(server, filter \\ %{}), do: GenServer.call(server, {:list, filter})

  @doc false
  def deliver_body(spec) do
    %{
      "event_id" => "schedule_fired-#{spec["schedule_id"]}",
      "session_id" => spec["session_id"],
      "kind" => "schedule_fired",
      "wake" => false,
      "payload" => %{"schedule_id" => spec["schedule_id"], "at" => spec["at"]}
    }
  end

  ## Server

  @impl true
  def init(owner), do: {:ok, %{owner: owner, schedules: %{}}}

  @impl true
  def handle_call({:create, body}, _from, state) do
    spec = body |> Map.take(@fields) |> Map.reject(fn {_k, v} -> v == nil end)
    id = spec["schedule_id"]

    with :ok <- no_every(spec),
         {:ok, at_ms} <- parse_at(spec["at"]) do
      reply = {:ok, %{"next_fire_at" => spec["at"]}}

      case Map.get(state.schedules, id) do
        %{spec: ^spec} ->
          {:reply, reply, state}

        old ->
          if old, do: Process.cancel_timer(old.timer)
          Logger.info("jcode-supervisor: schedule #{id} (session #{spec["session_id"]}) at #{spec["at"]}")
          {:reply, reply, put_in(state.schedules[id], arm(%{spec: spec, at_ms: at_ms}))}
      end
    else
      {:error, message} -> {:reply, {:error, :bad_request, message}, state}
    end
  end

  def handle_call({:cancel, id}, _from, state) do
    case Map.pop(state.schedules, id) do
      {nil, _} ->
        {:reply, :ok, state}

      {entry, schedules} ->
        Process.cancel_timer(entry.timer)
        Logger.info("jcode-supervisor: schedule #{id} cancelled")
        {:reply, :ok, %{state | schedules: schedules}}
    end
  end

  def handle_call({:list, filter}, _from, state) do
    list =
      state.schedules
      |> Map.values()
      |> Enum.filter(&(filter["session_id"] in [nil, &1.spec["session_id"]]))
      |> Enum.sort_by(&{&1.at_ms, &1.spec["schedule_id"]})
      |> Enum.map(&Map.put(&1.spec, "next_fire_at", &1.spec["at"]))

    {:reply, list, state}
  end

  @impl true
  def handle_info({:fire, id, ref}, state) do
    case Map.get(state.schedules, id) do
      %{ref: ^ref} = entry ->
        if System.system_time(:millisecond) >= entry.at_ms do
          Logger.info("jcode-supervisor: schedule #{id} fired (session #{entry.spec["session_id"]})")
          send(state.owner, {:schedules, {:fired, deliver_body(entry.spec)}})
          {:noreply, %{state | schedules: Map.delete(state.schedules, id)}}
        else
          {:noreply, put_in(state.schedules[id], arm(entry))}
        end

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp arm(entry) do
    ref = make_ref()
    wait = min(max(entry.at_ms - System.system_time(:millisecond), 0), @max_wait_ms)
    timer = Process.send_after(self(), {:fire, entry.spec["schedule_id"], ref}, wait)
    Map.merge(entry, %{ref: ref, timer: timer})
  end

  defp no_every(%{"every" => _}), do: {:error, "every is not supported, use at"}
  defp no_every(_spec), do: :ok

  defp parse_at(nil), do: {:error, "at is required"}

  defp parse_at(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _offset} -> {:ok, DateTime.to_unix(dt, :millisecond)}
      {:error, reason} -> {:error, "at #{inspect(at)} is not an RFC 3339 time (#{reason})"}
    end
  end
end
