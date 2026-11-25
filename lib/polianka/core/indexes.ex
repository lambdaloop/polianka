defmodule Polianka.Core.Indexes do
  @moduledoc """
  Two public ETS tables that say which topic owns an id, so a tool that names a session, result,
  ledger entry, ask, watch or intent of another topic can find that topic's rows.

  * `SessionIndex` (`:polianka_session_index`): session id -> topic
  * `IdIndex` (`:polianka_id_index`): `{table, id}` -> topic

  Topic servers call `note/2` for every event they fold, so the indexes follow each topic as it
  boots or replays. The tables are owned by this process; a crash empties them and the topic
  servers refill them as they fold (a lookup that misses falls back to a scan and is counted).
  """
  use GenServer

  @sessions :polianka_session_index
  @ids :polianka_id_index

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_) do
    for t <- [@sessions, @ids], :ets.whereis(t) == :undefined do
      :ets.new(t, [:named_table, :public, :set, read_concurrency: true, write_concurrency: true])
    end

    {:ok, nil}
  end

  @doc "Topic that owns session `sid`, or nil."
  def session_topic(sid) when is_binary(sid), do: lookup(@sessions, sid)
  def session_topic(_), do: nil

  @doc "Topic that owns the row `id` of `table`, or nil."
  def id_topic(table, id) when is_binary(id), do: lookup(@ids, {table, id})
  def id_topic(_, _), do: nil

  defp lookup(tab, key) do
    case :ets.whereis(tab) do
      :undefined -> nil
      _ -> case :ets.lookup(tab, key) do [{_, t}] -> t; _ -> nil end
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
