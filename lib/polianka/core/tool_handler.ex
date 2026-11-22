defmodule Polianka.Core.ToolHandler do
  @moduledoc """
  Core side of the Polianka agent tools: turns a `ToolReqFrame` (forwarded by the edge
  outbox or a `:core` round trip, see `Polianka.Tools`) into events, appends them to
  `Polianka.EventStore`, folds them into a `Polianka.Projection` and returns a
  `ToolResFrame`.

      Polianka.Core.ToolHandler.handle(%{"t" => "tool_req", "req_id" => ulid,
        "tool" => "hub_post", "args" => %{...}, "session_id" => sid, "cwd" => nil})
      #=> %{"t" => "tool_res", "req_id" => ulid, "ok" => true, "text" => ..., "details" => ...}

  Idempotency: every id (event ids, post/result/ask/... ids) and every timestamp is
  derived from `req_id` (timestamps from its ULID time), so a retried frame produces
  byte-identical events. The store dedupes on event id, the projection skips event ids
  it has already applied, and the reply is a pure function of the frame and the
  projection before the call; the last replies are also cached by req_id, so a retry
  returns exactly the first reply.

  The handler is a GenServer (calls are serialized, so the projection read for a reply
  and the append happen atomically). Options of `start_link/1`: `:name` (default
  `__MODULE__`), `:store` (EventStore server, default `Polianka.EventStore`),
  `:projection` (initial state, default `Projection.new/0`), `:topic` (fallback topic).
  `handle/2` takes `server:`, `edge:` (the requesting edge, sets the frame's `"edge"`,
  which becomes `ctx.edge` and the default hub_spawn host) and, for frames without `"topic"`, `topic:`.
  """
  use GenServer
  alias Polianka.Projection
  alias Polianka.Core.ToolHandler.Tools

  require Logger

  @cache 4096

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc "Handle one tool_req frame. Returns a ToolResFrame map."
  def handle(frame, opts \\ []) do
    # `edge:` is the link identity the frame arrived on; it beats whatever the frame claims
    frame = if is_map(frame) and is_binary(opts[:edge]), do: Map.put(frame, "edge", opts[:edge]), else: frame
    GenServer.call(Keyword.get(opts, :server, __MODULE__), {:handle, frame, opts[:topic]}, opts[:timeout] || 15_000)
  end

  @doc "The current projection state (for tests and read paths)."
  def projection(server \\ __MODULE__), do: GenServer.call(server, :projection)

  @impl true
  def init(opts) do
    st = %{
      store: Keyword.get(opts, :store, Polianka.EventStore),
      proj: Keyword.get(opts, :projection, Projection.new()),
      topic: opts[:topic],
      applied: MapSet.new(),
      replies: %{},
      order: :queue.new()
    }

    # Follow every other writer's commits (topic hosts, edge link) so replies never read a stale
    # projection; subscribed before the replay, so nothing falls between replay and live (ids dedupe).
    # PubSub may be restarting (its crash killed us): retry, then replay again for the gap.
    if st.store == Polianka.EventStore and Process.whereis(Polianka.PubSub) &&
         Polianka.PubSubSafe.subscribe(Polianka.EventStore.events_channel()) != :ok,
       do: Process.send_after(self(), :resubscribe, Polianka.PubSubSafe.retry_ms())

    # Without a given projection, rebuild it from the store after init returns (never
    # block the supervisor); calls that arrive meanwhile wait in the mailbox.
    if Keyword.get(opts, :replay, not Keyword.has_key?(opts, :projection)),
      do: {:ok, st, {:continue, :replay}},
      else: {:ok, st}
  end

  @impl true
  def handle_continue(:replay, st) do
    t0 = System.monotonic_time(:millisecond)
    ref = make_ref()
    Process.put(ref, {st.proj, st.applied, 0})

    res =
      Polianka.EventStore.Reader.stream(st.store, :all, fn ev ->
        {proj, applied, n} = Process.get(ref)

        unless MapSet.member?(applied, ev["id"]),
          do: Process.put(ref, {Projection.apply(proj, ev), MapSet.put(applied, ev["id"]), n + 1})
      end)

    {proj, applied, n} = Process.delete(ref)
    ms = System.monotonic_time(:millisecond) - t0

    case res do
      :ok ->
        Logger.info("tool handler: projection rebuilt from #{n} events in #{ms} ms")
        {:noreply, %{st | proj: proj, applied: applied}}

      e ->
        # a half-built projection would answer reads wrongly: crash and let the
        # supervisor retry (its budget bounds a store that stays down)
        exit({:replay_failed, e})
    end
  end

  @impl true
  def handle_info({:appended, _topic, events}, st) do
    {:noreply,
     Enum.reduce(events, st, fn ev, st ->
       if MapSet.member?(st.applied, ev["id"]),
         do: st,
         else: %{st | proj: Projection.apply(st.proj, ev), applied: MapSet.put(st.applied, ev["id"])}
     end)}
  end

  def handle_info(:resubscribe, st) do
    if Polianka.PubSubSafe.subscribe(Polianka.EventStore.events_channel()) == :ok do
      {:noreply, st, {:continue, :replay}}
    else
      Process.send_after(self(), :resubscribe, Polianka.PubSubSafe.retry_ms())
      {:noreply, st}
    end
  end

  def handle_info(_msg, st), do: {:noreply, st}

  @impl true
  def handle_call(:projection, _from, st), do: {:reply, st.proj, st}

  def handle_call({:handle, frame, topic}, _from, st) do
    req_id = is_map(frame) && frame["req_id"]

    case is_binary(req_id) && Map.fetch(st.replies, req_id) do
      {:ok, reply} ->
        {:reply, reply, st}

      _ ->
        {reply, st} = run(frame, topic || st.topic, st)
        {:reply, reply, if(is_binary(req_id), do: remember(st, req_id, reply), else: st)}
    end
  end

  defp run(frame, topic, st) do
    req_id = frame["req_id"]

    with :ok <- check(frame),
         ctx = Tools.ctx(frame, topic, st.proj),
         :ok <- if(is_binary(ctx.topic), do: :ok, else: {:error, "#{frame["tool"]}: unknown topic"}),
         {:ok, events, result} <- Tools.build(frame["tool"], frame["args"] || %{}, ctx),
         {:ok, st} <- append(st, ctx.topic, events) do
      {Polianka.Tools.to_res_frame(req_id, {:ok, result}), st}
    else
      {:error, msg} -> {Polianka.Tools.to_res_frame(req_id, {:error, to_string(msg)}), st}
    end
  rescue
    e -> {Polianka.Tools.to_res_frame(frame["req_id"], {:error, "#{frame["tool"]}: #{Exception.message(e)}"}), st}
  end

  defp check(%{"t" => "tool_req", "req_id" => r, "tool" => t, "session_id" => s})
       when is_binary(r) and is_binary(t) and is_binary(s),
       do: :ok

  defp check(_), do: {:error, "bad tool_req frame"}

  defp append(st, _topic, []), do: {:ok, st}

  defp append(st, topic, events) do
    case Polianka.EventStore.append(st.store, topic, events) do
      {:ok, seqs} -> {:ok, project(st, topic, Enum.zip(events, seqs))}
      seqs when is_list(seqs) -> {:ok, project(st, topic, Enum.zip(events, seqs))}
      {:error, e} -> {:error, "event store: #{inspect(e)}"}
    end
  end

  defp project(st, topic, pairs) do
    Enum.reduce(pairs, st, fn {ev, seq}, st ->
      if MapSet.member?(st.applied, ev["id"]) do
        st
      else
        ev = ev |> Map.put("topic", topic) |> Map.put("seq", seq) |> Map.put_new("received_at", ev["ts"])
        %{st | proj: Projection.apply(st.proj, ev), applied: MapSet.put(st.applied, ev["id"])}
      end
    end)
  end

  defp remember(st, req_id, reply) do
    order = :queue.in(req_id, st.order)
    st = %{st | replies: Map.put(st.replies, req_id, reply), order: order}

    if map_size(st.replies) > @cache do
      {{:value, old}, order} = :queue.out(st.order)
      %{st | replies: Map.delete(st.replies, old), order: order}
    else
      st
    end
  end
end
