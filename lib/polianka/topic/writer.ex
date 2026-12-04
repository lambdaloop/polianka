defmodule Polianka.Topic.Writer do
  @moduledoc """
  The one writer of session events for a topic on core (step 21, `Events.Sink.Local`). Child of
  `Topic.Cell` after the command queue, so a `Topic.Server` restart does not restart it.

  A `{:write, sid, edge, evs}` call is what `EdgeLink.Core` did for one edge batch: the session owner
  check (first writer claims `session_owner/<sid>`, another edge is refused with `:not_owner`), the
  `node` and `payload.sid` fields, one `EventStore.append` and, after the callers are answered, the
  transcript projection (`EdgeLink.Native.project`, best effort). Calls queued behind the one being
  served are drained into the same append (group commit per topic), each caller answered with its own
  result. The caller's deadline travels to the store (`EventStore.call/3`), so a slow store answers
  `{:error, :timeout}` instead of piling work up.
  """
  use GenServer
  require Logger
  alias Polianka.EdgeLink.Native
  alias Polianka.{EventStore, Latency, Topic}
  alias Polianka.Topic.{Owner, Store}

  @vsn 2
  @drain 50
  @retries 30
  @nowait_deadline 2_000

  # vsn 2: struct (vsn 1 was a plain map with the same fields)
  defmodule State do
    @moduledoc false
    @enforce_keys [:vsn, :topic]
    defstruct [:vsn, :topic, owners: MapSet.new(), nowait: %{}]
  end

  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, restart: :permanent}
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: via(Keyword.fetch!(opts, :topic)))

  def via(topic), do: {:via, Registry, {Polianka.Registry, {:writer, topic}}}

  def whereis(topic) do
    case Registry.lookup(Polianka.Registry, {:writer, topic}) do
      [{pid, _}] -> if Process.alive?(pid), do: pid
      [] -> nil
    end
  end

  @doc "Messages waiting for the writer of `topic` (Health.Sampler)."
  def queue_len(topic) do
    case whereis(topic) && Process.info(whereis(topic), :message_queue_len) do
      {:message_queue_len, n} -> n
      _ -> 0
    end
  end

  @doc """
  Append `evs` of session `sid` (owned by `edge`) to `topic`. `{:ok, seqs}` | `{:error, reason}`:
  `:not_owner`, `:bad_event`, `:timeout` (deadline `timeout` ms), `{:down, why}`, `:no_writer`.
  """
  def write(topic, sid, edge, evs, timeout) do
    case Owner.writable?(topic) && (whereis(topic) || start_cell(topic)) do
      false -> {:error, :not_local}
      pid when is_pid(pid) -> GenServer.call(pid, {:write, sid, edge, evs, deadline(timeout)}, timeout + 500)
      _ -> {:error, :no_writer}
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, {why, _} -> {:error, {:down, why}}
  end

  @doc """
  Append without waiting (the edge runtime's lifecycle events): the writer keeps the write until the store
  took it, retrying every second up to `@retries` times. `:not_owner` and `:bad_event` are final.
  """
  def write_nowait(topic, sid, edge, evs) do
    case Owner.writable?(topic) && (whereis(topic) || start_cell(topic)) do
      false -> {:error, :not_local}
      pid when is_pid(pid) -> GenServer.cast(pid, {:write_nowait, {:write, sid, edge, evs, 0}, 1})
      _ -> {:error, :no_writer}
    end
  end

  @doc "True when a write to `topic` can be served now (writer up, store answers)."
  def ready?(topic, timeout \\ 1_000) do
    case whereis(topic) || start_cell(topic) do
      pid when is_pid(pid) -> GenServer.call(pid, :probe, timeout) == :ok
      _ -> false
    end
  catch
    kind, reason ->
      Logger.debug("topic writer #{topic}: not ready (#{kind}: #{inspect(reason, limit: 4)})")
      false
  end

  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  defp start_cell(topic) do
    case Topic.ensure_started(topic) do
      {:ok, _} -> whereis(topic)
      _ -> nil
    end
  catch
    kind, reason ->
      Logger.debug("topic writer #{topic}: cell not started (#{kind}: #{inspect(reason, limit: 4)})")
      nil
  end

  @impl true
  def init(opts), do: {:ok, %State{vsn: @vsn, topic: Keyword.fetch!(opts, :topic)}}

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: %{st | vsn: @vsn}
  defp migrate(st) when is_map(st), do: migrate(struct(State, st))

  @impl true
  def handle_call({:write, _, _, _, _} = w, from, st) do
    batch = [{from, w} | drain(@drain, [])] |> Enum.reverse()
    {st, ok} = safe_serve(st, batch)
    {:noreply, st, {:continue, {:project, ok}}}
  end

  def handle_call(:probe, _from, st) do
    reply = with {:ok, _} <- EventStore.meta_get(Store.name(st.topic), "sink_probe", 800), do: :ok
    {:reply, if(reply == :ok, do: :ok, else: :down), st}
  end

  @impl true
  def handle_cast({:write_nowait, w, tries}, st), do: nowait(w, tries, st)

  @impl true
  def handle_info({:retry_nowait, w, tries}, st), do: nowait(w, tries, st)

  # the answer to a nowait write (the reply of `serve/2` goes to {self(), ref})
  def handle_info({ref, reply}, st) when is_reference(ref) do
    case Map.pop(st.nowait, ref) do
      {nil, _} -> {:noreply, st}
      {{w, tries}, rest} -> {:noreply, nowait_done(reply, w, tries, %{st | nowait: rest})}
    end
  end

  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def handle_continue({:project, ok}, st) do
    for {topic, evs} <- ok, do: project(topic, evs)
    {:noreply, st}
  end

  defp nowait({:write, sid, edge, evs, _}, tries, st) do
    ref = make_ref()
    w = {:write, sid, edge, evs, System.monotonic_time(:millisecond) + @nowait_deadline}
    {st, ok} = safe_serve(%{st | nowait: Map.put(st.nowait, ref, {w, tries})}, [{{self(), ref}, w}])
    {:noreply, st, {:continue, {:project, ok}}}
  end

  defp nowait_done({:ok, _}, _w, _tries, st), do: st

  defp nowait_done({:error, e}, {:write, sid, _, _, _}, _tries, st) when e in [:not_owner, :bad_event] do
    Logger.warning("writer #{st.topic}: event of #{sid} refused: #{e}")
    st
  end

  defp nowait_done({:error, e}, {:write, sid, _, _, _} = w, tries, st) do
    if tries < @retries do
      Process.send_after(self(), {:retry_nowait, w, tries + 1}, 1_000)
    else
      Logger.warning("writer #{st.topic}: event of #{sid} dropped after #{tries} tries: #{inspect(e)}")
    end

    st
  end

  # the calls already waiting, oldest last (the caller reverses once)
  defp drain(0, acc), do: acc

  defp drain(n, acc) do
    receive do
      {:"$gen_call", from, {:write, _, _, _, _} = w} -> drain(n - 1, [{from, w} | acc])
    after
      0 -> acc
    end
  end

  # a store that is down (exit from the call) answers every caller of the batch instead of crashing the writer
  defp safe_serve(st, batch) do
    serve(st, batch)
  catch
    :exit, why ->
      for {from, _} <- batch, do: GenServer.reply(from, {:error, {:down, why}})
      {st, []}
  end

  # owners first (a refused call is answered at once), then one append for the rest
  defp serve(st, batch) do
    {st, live} =
      Enum.reduce(batch, {st, []}, fn {from, {:write, sid, edge, evs, dl}} = c, {st, live} ->
        # a caller whose deadline passed has given up (and keeps the events): do not spend the store's time on it
        with true <- (dl == 0 or dl > System.monotonic_time(:millisecond)) || {:error, :timeout},
             {:ok, st} <- owner(st, sid, edge) do
          {st, [{from, stamp(evs, sid, edge), dl} | live]}
        else
          {:error, e} ->
            GenServer.reply(elem(c, 0), {:error, e})
            {st, live}
        end
      end)

    live = Enum.reverse(live)
    all = Enum.flat_map(live, &elem(&1, 1))
    Latency.mark(:core_recv, all)

    case all do
      [] -> {st, []}
      _ -> {st, append(st.topic, live, all)}
    end
  end

  defp append(topic, live, all) do
    left = live |> Enum.map(&elem(&1, 2)) |> Enum.min() |> Kernel.-(System.monotonic_time(:millisecond)) |> max(1)

    case EventStore.append(Store.name(topic), topic, all, left) do
      {:ok, _} ->
        reply_ok(topic, live, all)

      {:error, :bad_event} ->
        each(topic, live)

      {:error, e} ->
        Enum.each(live, fn {from, _, _} -> GenServer.reply(from, {:error, e}) end)
        []
    end
  end

  defp reply_ok(topic, live, all) do
    Latency.mark(:commit, all)
    for {from, evs, _} <- live, do: GenServer.reply(from, {:ok, Enum.map(evs, & &1["id"])})
    [{topic, all}]
  end

  # one bad event fails the whole append: retry by caller to refuse just that one
  defp each(topic, live) do
    Enum.flat_map(live, fn {from, evs, dl} ->
      left = max(dl - System.monotonic_time(:millisecond), 1)

      case EventStore.append(Store.name(topic), topic, evs, left) do
        {:ok, _} ->
          Latency.mark(:commit, evs)
          GenServer.reply(from, {:ok, Enum.map(evs, & &1["id"])})
          [{topic, evs}]

        {:error, e} ->
          GenServer.reply(from, {:error, e})
          []
      end
    end)
  end

  defp project(topic, evs) do
    Native.project(EventStore, Store.name(topic), topic, evs)
  rescue
    e -> Logger.warning("transcript projection for #{topic} failed: #{Exception.message(e)}")
  catch
    :exit, e -> Logger.warning("transcript projection for #{topic} failed: #{inspect(e)}")
  end

  defp stamp(evs, sid, edge) do
    for ev <- EventStore.stamp_ids(evs) do
      ev = Map.put_new(ev, "node", edge)
      if is_map(ev["payload"]), do: update_in(ev["payload"], &Map.put_new(&1, "sid", sid)), else: ev
    end
  end

  # The cache of confirmed owners lives @owner_ttl_ms: an ownership transfer (core's set_owner) reaches this writer
  # at the next lookup instead of never. The age sits in the process dictionary, so the state shape is unchanged.
  @owner_ttl_ms 30_000

  defp owner(st, sid, edge) do
    st = expire_owners(st)

    if MapSet.member?(st.owners, {sid, edge}) do
      {:ok, st}
    else
      # lookup and claim as one step: two writers racing for a fresh session cannot both claim it
      :global.trans({{:session_owner, sid}, self()}, fn -> lookup_or_claim(st, sid, edge) end, [node()], 5)
      |> case do
        :aborted -> {:error, :store}
        res -> res
      end
    end
  end

  defp expire_owners(st) do
    now = System.monotonic_time(:millisecond)
    since = Process.get(:owners_since)

    if is_nil(since) or now - since > @owner_ttl_ms do
      Process.put(:owners_since, now)
      %{st | owners: MapSet.new()}
    else
      st
    end
  end

  defp lookup_or_claim(st, sid, edge) do
    case EventStore.entity_get(Store.name(st.topic), "session_owner", sid) do
      %{"edge" => ^edge} ->
        {:ok, %{st | owners: MapSet.put(st.owners, {sid, edge})}}

      %{"edge" => owner} ->
        # a refused event is lost for the store: counted, so a wrong writer name shows in /health counters
        Polianka.Counters.fallback(:event_not_owner, {st.topic, sid, edge, owner})
        {:error, :not_owner}

      nil ->
        claim(st, sid, edge)

      other ->
        Logger.warning("writer #{st.topic}: owner lookup of #{sid}: #{inspect(other)}")
        {:error, :store}
    end
  end

  defp claim(st, sid, edge) do
    row = %{"edge" => edge, "at" => System.os_time(:millisecond)}

    case EventStore.entity_put(Store.name(st.topic), "session_owner", sid, "edge:" <> edge, row) do
      ok when ok == :ok or elem(ok, 0) == :ok ->
        {:ok, %{st | owners: MapSet.put(st.owners, {sid, edge})}}

      other ->
        Logger.warning("writer #{st.topic}: owner claim of #{sid}: #{inspect(other)}")
        {:error, :store}
    end
  end
end
