defmodule Polianka.Core.Indexes do
  @moduledoc """
  Two public ETS tables that say which topic owns an id, so a tool that names a session, result,
  ledger entry, ask, watch or intent of another topic can find that topic's rows.

  * `SessionIndex` (`:polianka_session_index`): session id -> topic
  * `IdIndex` (`:polianka_id_index`): `{table, id}` -> topic

  Topic servers call `note/2` for every event they fold, so the indexes follow each topic as it
  boots or replays. On start this process also rebuilds both tables from the store (the events that
  create those ids, read through the `events_type` index) so topics that are not loaded are indexed
  too; `ready?/0` turns true once a rebuild has read the store to its end. The tables are owned by
  this process; a crash empties them and the rebuild and the folding topic servers refill them.
  """
  use GenServer

  # vsn 1: the state is a struct (before this module had no @vsn and a plain map with the same keys)
  @vsn 1

  defmodule State do
    @moduledoc false
    @enforce_keys [:store]
    defstruct [:store, rebuild: true]
  end

  require Logger

  @types ~w(session.spawned result.created ledger.appended ask.created watch.registered intent.recorded)
  @page 500
  @retries [500, 1_000, 2_000, 4_000]
  @retry_ms 5_000

  @sessions :polianka_session_index
  @ids :polianka_id_index

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)

  @impl true
  def init(opts) do
    for t <- [@sessions, @ids], :ets.whereis(t) == :undefined do
      :ets.new(t, [:named_table, :public, :set, read_concurrency: true, write_concurrency: true])
    end

    :ets.delete(@sessions, :ready)
    opts = if is_list(opts), do: opts, else: []

    state = %State{
      store: Keyword.get(opts, :store, Polianka.Topic.store_name()),
      rebuild: Keyword.get(opts, :rebuild, true)
    }

    {:ok, state, {:continue, :rebuild}}
  end

  @impl true
  def handle_continue(:rebuild, %{rebuild: false} = st), do: ready(st)
  def handle_continue(:rebuild, st), do: start_rebuild(st)

  @impl true
  def handle_info({:rebuilt, n}, st) when is_integer(n), do: ready(st)

  # A rebuild the store cut short (`:error`) leaves the id index partial. It stays not ready, so a lookup of an id it
  # missed scans the topics (Reports.candidate_topics) instead of answering not_found, and the rebuild runs again.
  def handle_info({:rebuilt, :error}, st) do
    Process.send_after(self(), :retry_rebuild, @retry_ms)
    {:noreply, st}
  end

  def handle_info(:retry_rebuild, st), do: start_rebuild(st)
  def handle_info(_, st), do: {:noreply, st}

  defp start_rebuild(st) do
    me = self()
    {:ok, _} = Task.start_link(fn -> send(me, {:rebuilt, rebuild(st.store)}) end)
    {:noreply, st}
  end

  defp ready(st) do
    :ets.insert(@sessions, {:ready, true})
    {:noreply, st}
  end

  @doc "The boot rebuild from the store is done (topic servers keep the tables current from then on)."
  def ready? do
    :ets.whereis(@sessions) != :undefined and :ets.member(@sessions, :ready)
  rescue
    ArgumentError -> false
  end

  @doc """
  Fill both tables from the events of `store` that create indexed ids. Returns the number of events
  read (`:error` when the store could not be read; the topic servers still index what they fold).
  """
  def rebuild(store, after_rowid \\ 0, n \\ 0) do
    marks = Enum.map_join(1..length(@types), ",", &"?#{&1 + 2}")

    sql =
      "SELECT #{Enum.join(Polianka.EventStore.Sql.event_cols(), ", ")} FROM events WHERE rowid > ?1 AND type IN (#{marks}) ORDER BY rowid LIMIT ?2"

    case retry(fn -> Polianka.EventStore.Reader.q(store, sql, [after_rowid, @page | @types], 10_000) end, @retries) do
      {:ok, []} ->
        n

      {:ok, rows} ->
        evs = Enum.map(rows, &Polianka.EventStore.Reader.decode/1)
        Enum.each(evs, fn ev -> note(ev["topic"], [ev]) end)
        rebuild(store, List.last(evs)["rowid"], n + length(evs))

      other ->
        Logger.warning("core indexes: rebuild stopped after #{n} events: #{inspect(other, limit: 3)}")
        :error
    end
  catch
    kind, e ->
      Logger.warning("core indexes: rebuild failed: #{inspect({kind, e}, limit: 3)}")
      :error
  end

  defp retry(fun, [wait | rest]) do
    case fun.() do
      {:ok, _} = ok ->
        ok

      _ ->
        Process.sleep(wait)
        retry(fun, rest)
    end
  catch
    :exit, _ ->
      Process.sleep(wait)
      retry(fun, rest)
  end

  defp retry(fun, []), do: fun.()

  @doc "Topic that owns session `sid`, or nil."
  def session_topic(sid) when is_binary(sid), do: lookup(@sessions, sid)
  def session_topic(_), do: nil

  @doc "Topic that owns the row `id` of `table`, or nil."
  def id_topic(table, id) when is_binary(id), do: lookup(@ids, {table, id})
  def id_topic(_, _), do: nil

  defp lookup(tab, key) do
    case :ets.whereis(tab) do
      :undefined ->
        nil

      _ ->
        case :ets.lookup(tab, key) do
          [{_, t}] -> t
          _ -> nil
        end
    end
  rescue
    ArgumentError -> nil
  end

  @doc "Record the ids created by `events` (already folded in `topic`)."
  def note(topic, events) when is_binary(topic) and is_list(events) do
    if :ets.whereis(@ids) != :undefined, do: Enum.each(events, &note_one(topic, &1))
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp note_one(topic, %{"type" => type, "payload" => p}) when is_map(p), do: put(topic, type, p)
  defp note_one(_, _), do: :ok

  defp put(topic, "session.spawned", p) do
    case get_in(p, ["session", "id"]) || p["id"] do
      id when is_binary(id) -> :ets.insert(@sessions, {id, topic})
      _ -> :ok
    end
  end

  defp put(topic, "result.created", p), do: id(topic, "results", get_in(p, ["result", "id"]))
  defp put(topic, "ledger.appended", p), do: id(topic, "ledger_entries", get_in(p, ["entry", "id"]))
  defp put(topic, "ask.created", p), do: id(topic, "asks", p["id"])
  defp put(topic, "watch.registered", p), do: id(topic, "watches", p["id"])
  defp put(topic, "intent.recorded", p), do: id(topic, "intents", p["id"])
  defp put(_, _, _), do: :ok

  defp id(topic, table, id) when is_binary(id), do: :ets.insert(@ids, {{table, id}, topic})
  defp id(_, _, _), do: :ok
end
