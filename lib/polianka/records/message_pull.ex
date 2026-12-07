defmodule Polianka.Records.MessagePull do
  @moduledoc """
  Node side of the `message` kind (lane D1): copies the hub's records for this topic into the node's store, so the
  node's `Polianka.Records.Message` runner sees what a web or hub sender stored at the hub.

  Every `pull_ms` it asks the hub for records after its cursor (`since`, by default lane G's
  `Polianka.TopicLink.RecordsLink.since/4` over the topic link) and imports:

    * `message` requests: written in the node store with the same id, writer and data (a repeat is a no-op, so a
      restart or an overlapping pull adds nothing); a request the hub copy shows `cancelled` is cancelled here by its
      sender
    * the `switch` record `message:<topic>`: the node's mode follows the hub's

  The cursor is the store cursor `message_pull` / `hub`, moved only after a batch is imported. Pull errors keep the
  cursor and retry on the next tick. Nothing is sent back here: seen/state copy-back is lane G's transport.
  """

  use GenServer

  require Logger

  alias Polianka.Records.{Message, Record, Store, Switch}

  @reader "message_pull"
  @source "hub"
  @pull_ms 2_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc "Pull now (tests, hints). Returns `{:ok, imported}` or `{:error, why}`."
  def pull(server), do: GenServer.call(server, :pull, 30_000)

  @impl true
  def init(opts) do
    st = %{
      topic: Keyword.fetch!(opts, :topic),
      store: opts[:store] || Polianka.EventStore,
      since: opts[:since] || (&__MODULE__.link_since/3),
      pull_ms: opts[:pull_ms] || @pull_ms
    }

    schedule(st)
    {:ok, st}
  end

  @impl true
  def handle_call(:pull, _from, st), do: {:reply, run(st), st}

  @impl true
  def handle_info(:pull, st) do
    run(st)
    schedule(st)
    {:noreply, st}
  end

  defp schedule(%{pull_ms: :infinity}), do: :ok
  defp schedule(st), do: Process.send_after(self(), :pull, st.pull_ms)

  @doc false
  def run(st) do
    cursor = Store.cursor(st.store, @reader, @source)

    with {:ok, {recs, next}} <- st.since.(st.topic, cursor, kinds: [Message.kind(), "switch"]),
         {:ok, n} <- import_all(st, recs) do
      if is_integer(next) and next > cursor, do: Store.put_cursor(st.store, @reader, @source, next)
      {:ok, n}
    else
      err ->
        Logger.warning("topic #{st.topic}: message pull failed, retrying: #{inspect(err, limit: 5)}")
        {:error, err}
    end
  catch
    kind, why ->
      Logger.warning("topic #{st.topic}: message pull crashed, retrying: #{kind} #{inspect(why, limit: 5)}")
      {:error, {kind, why}}
  end

  defp import_all(st, recs) do
    Enum.reduce_while(recs, {:ok, 0}, fn r, {:ok, n} ->
      case copy(st, r) do
        :ok -> {:cont, {:ok, n + 1}}
        :skip -> {:cont, {:ok, n}}
        {:error, why} -> {:halt, {:error, {r.kind, r.id, why}}}
      end
    end)
  end

  defp copy(st, %Record{kind: "message", half: "request", topic: t} = r) when t == st.topic do
    fields = [topic: t, owner: r.owner, data: r.data, deadline_ms: r.deadline_ms, reason: r.reason || "stored"]

    with :ok <- ok(Store.request(st.store, r.writer, r.kind, r.id, fields)) do
      cancel(st, r)
    end
  end

  defp copy(st, %Record{kind: "switch", half: "wanted", id: "message:" <> t, data: %{"mode" => m}} = r)
       when t == st.topic do
    ok(Switch.set(st.store, r.writer, Message.kind(), t, m))
  end

  defp copy(_st, _r), do: :skip

  # the sender cancelled it at the hub: cancel the node copy unless it is already final
  defp cancel(st, %Record{state: "cancelled"} = r) do
    case Store.get(st.store, r.kind, r.id, "request") do
      %Record{} = mine ->
        if Record.final?(mine),
          do: :ok,
          else: ok(Store.advance(st.store, r.writer, r.kind, r.id, "cancelled", %{reason: r.reason || "cancelled"}))

      nil ->
        :ok
    end
  end

  defp cancel(_st, _r), do: :ok

  defp ok({:ok, _}), do: :ok
  defp ok({:error, {_index, why}}), do: {:error, why}
  defp ok({:error, why}), do: {:error, why}

  # lane G's transport (late bound: `RecordsLink` lands with lane G); public so the state holds an external capture
  @doc false
  def link_since(topic, cursor, opts) do
    # resolved at run time so the compiler does not fold it into a remote call to a module absent until lane G lands
    case records_link() do
      nil -> {:ok, {[], cursor}}
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      mod -> apply(mod, :since, [Polianka.TopicNode.Link, topic, cursor, opts])
    end
  end

  defp records_link do
    mod = Module.safe_concat([Polianka.TopicLink, "RecordsLink"])
    if Code.ensure_loaded?(mod) and function_exported?(mod, :since, 4), do: mod
  rescue
    ArgumentError -> nil
  end
end
