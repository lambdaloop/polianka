defmodule Polianka.Records.Requests do
  @moduledoc """
  Lane E: requests as records (spec c10 rules 7, 8, 10; issues 3, 4, 5, 11).

  A request is written before anything acts on it (`submit/5`, rule 7), so a target that is still booting finds it
  `new` when it comes up instead of refusing it (issue 4). The owner's reconciler moves it
  (`new -> accepted -> running -> done | failed | cancelled`), keeps its step in `data["step"]` (rule 10) and always
  ends it with a final state and reason, also on failure (issue 5). Results keyed by id are the same row, so a
  repeated result is a no-op (issue 3).

  Kinds: `land`, `prune`, `adhoc`, `spawn`, `handoff` (topic home, owner `node:<topic>`), `reload` (hub home,
  owner `hub` or `machine:<host>`). `session_run` is a wanted kind (`Polianka.Records.Requests.SessionRun`).

  Every request carries `data["effect_key"]` (once-only effects check it before acting) and, for topic kinds, parent
  `"topic_home:<topic>"` so a topic that ends cancels its open requests (rule 8).
  """

  alias Polianka.Records.{Monitors, Record, Store}

  @kinds ~w(land prune adhoc reload spawn handoff action)
  @poll_ms 100

  def kinds, do: @kinds

  @doc "Owner identity of a topic's requests."
  def owner(topic), do: "node:" <> topic

  @doc "Parent ref that ties a request to its topic's life (rule 8)."
  def parent(topic), do: "topic_home:" <> topic

  @doc """
  Write a request (rule 7). `fields`: `:topic` (required for topic kinds), `:owner` (default `node:<topic>`),
  `:data`, `:deadline_ms`, `:parent` (default `topic_home:<topic>`; pass `false` for none).

  Returns `{:ok, record}` with the stored record, also when the same writer asked before (same id, same row:
  idempotent). Errors are the store's: `:id_taken`, `:not_sender`, `:bad_owner`.
  """
  def submit(store, writer, kind, id, fields) do
    fields = Map.new(fields)
    topic = fields[:topic]

    f =
      %{
        topic: topic,
        owner: fields[:owner] || (topic && owner(topic)),
        parent: parent_of(fields, topic),
        data: Map.put_new(stringify(fields[:data] || %{}), "effect_key", kind <> ":" <> id),
        deadline_ms: fields[:deadline_ms]
      }
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    case Store.request(store, writer, kind, id, f) do
      {:ok, %Record{} = r} -> {:ok, r}
      {:ok, _} -> {:ok, get(store, kind, id)}
      {:error, {_i, why}} -> {:error, why}
      {:error, why} -> {:error, why}
    end
  end

  defp parent_of(fields, topic) do
    case Map.fetch(fields, :parent) do
      {:ok, false} -> nil
      {:ok, p} when is_binary(p) -> p
      _ -> topic && parent(topic)
    end
  end

  def get(store, kind, id), do: Store.get(store, kind, id, "request")

  @doc "A short reply for callers: `%{id, kind, state, reason, result}`."
  def reply(nil), do: nil

  def reply(%Record{} = r),
    do: %{id: r.id, kind: r.kind, state: r.state, reason: r.reason, result: r.data["result"], step: r.data["step"]}

  @doc """
  Record a result as the owner for the request `{kind, id}`. A repeated result for a final request is the same row: `{:ok, :duplicate}` and
  nothing is written or broadcast again (issue 3).
  """
  def result(store, owner, {kind, id}, state, result, reason \\ nil) when state in ~w(done failed cancelled) do
    case Store.advance(store, owner, kind, id, state, %{data: %{"result" => result}, reason: reason}) do
      {:ok, %Record{} = r} -> {:ok, r}
      {:ok, _} -> {:ok, :duplicate}
      {:error, {_i, {:final, _}}} -> {:ok, :duplicate}
      {:error, {_i, why}} -> {:error, why}
      {:error, why} -> {:error, why}
    end
  end

  @doc "The sender withdraws its own open request."
  def cancel(store, writer, kind, id, reason \\ "cancelled by sender", opts \\ []) do
    case Store.advance(store, writer, kind, id, "cancelled", %{reason: reason}) do
      {:ok, %Record{} = r} -> {:ok, tap(r, &closed(&1, opts))}
      {:ok, _} -> {:ok, get(store, kind, id)}
      {:error, {_i, why}} -> {:error, why}
      {:error, why} -> {:error, why}
    end
  end

  @doc "Open (non-final) requests matching store filters, oldest first."
  def open(store, filters \\ []) do
    filters = Keyword.put_new(filters, :half, "request")
    filters = Keyword.put_new(filters, :states, ~w(new accepted running))
    Store.list(store, filters)
  end

  @doc """
  Close a topic's open requests (rule 8): deepest first (a request whose parent is another open request goes before
  its parent, at any depth: ChildStopsFirst), each `cancelled` with `reason`, written by `owner`. Returns the ids
  cancelled, in order. A parent cancelled while one of its children is still open is a ChildStopsFirst breach.
  """
  def close_topic(store, owner, topic, reason \\ "cancelled: topic closed", opts \\ []) do
    recs = open(store, topic: topic)
    by_ref = Map.new(recs, &{Record.ref(&1), &1})
    Monitors.watch(["ChildStopsFirst"])

    {ids, _open} =
      recs
      |> Enum.sort_by(&(-depth(&1, by_ref, 0)))
      |> Enum.reduce({[], MapSet.new(Map.keys(by_ref))}, fn r, {ids, open} ->
        ref = Record.ref(r)
        if Enum.any?(open, &(by_ref[&1].parent == ref)), do: child_open(r, topic)

        case Store.advance(store, owner, r.kind, r.id, "cancelled", %{reason: reason}) do
          {:ok, %Record{} = done} ->
            closed(done, opts)
            {[r.kind <> ":" <> r.id | ids], MapSet.delete(open, ref)}

          _ ->
            {ids, open}
        end
      end)

    Enum.reverse(ids)
  end

  # how many open ancestors a request has (a cycle or a missing parent ends the walk)
  defp depth(%Record{parent: p}, by_ref, n) when n < 64 do
    case by_ref[p] do
      %Record{} = up -> depth(up, by_ref, n + 1)
      nil -> n
    end
  end

  defp depth(_r, _by_ref, n), do: n

  defp child_open(r, topic),
    do: Monitors.breach("ChildStopsFirst", topic, %{request: r.kind <> ":" <> r.id})

  # a request that went final outside its owner's pass still loses its side state (an adhoc card, B7)
  defp closed(%Record{kind: "adhoc"} = r, opts),
    do: Polianka.Records.Requests.Adhoc.closed(r, Keyword.get(opts, :fx, Polianka.Records.Requests.Adhoc.World))

  defp closed(_r, _opts), do: :ok

  @doc """
  Wait until the request is final (or `timeout` ms pass). Hints wake the wait early; a poll covers lost hints.
  Returns the record (final or not) or nil when absent.
  """
  def wait(store, kind, id, timeout \\ 30_000) do
    # hints only speed the wait up; the poll covers a store that cannot be subscribed to
    Polianka.Safe.run(:records_wait_subscribe, fn -> Store.subscribe(Store.store_id(store)) end, :ok)

    deadline = System.monotonic_time(:millisecond) + timeout
    wait_loop(store, kind, id, deadline)
  end

  defp wait_loop(store, kind, id, deadline) do
    r = get(store, kind, id)
    left = deadline - System.monotonic_time(:millisecond)

    if r == nil or Record.final?(r) or left <= 0 do
      r
    else
      receive do
        {:records_hint, _, _} -> :ok
      after
        min(@poll_ms, left) -> :ok
      end

      wait_loop(store, kind, id, deadline)
    end
  end

  @doc "Reconciler state for a `Polianka.Records.Runners` entry: the runner context (`store`, `owner`, `state`)."
  def runner_state(%{store: _} = ctx), do: ctx

  @doc "Store from a reconciler state (`%{store: s}` map or keyword)."
  def store_of(%{store: s}), do: s
  def store_of(state) when is_list(state), do: Keyword.fetch!(state, :store)

  @doc "Effects module from a reconciler state, or `default`."
  def fx(%{fx: m}, _default) when not is_nil(m), do: m
  def fx(%{state: inner}, default) when is_map(inner) or is_list(inner), do: fx(inner, default)
  def fx(state, default) when is_list(state), do: Keyword.get(state, :fx, default)
  def fx(_state, default), do: default

  @doc "True when the records path acts on the request: it names a topic."
  def acting?(_state, _kind, topic), do: topic != nil

  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), if(is_map(v) and not is_struct(v), do: stringify(v), else: v)} end)
end
