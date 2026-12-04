defmodule Polianka.Migrate.Live do
  @moduledoc """
  What the migration window asks of the running node, behind a behaviour so the window and the preflight run
  against a fake in tests. The default implementation reads the live edge runtime and the hub store and changes
  nothing except the one close command.
  """
  alias Polianka.Edge.Node.Env
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Lease
  alias Polianka.Edge.SessionTable
  alias Polianka.EdgeLink.Client
  alias Polianka.EdgeStore
  alias Polianka.EventStore.{Reader, Sql}
  alias Polianka.Topic.{Inventory, Owner}

  @callback topics() :: [String.t()]
  @callback sessions(String.t()) :: [map]
  @callback run_dirs(String.t()) :: [Path.t()]
  @callback attached?(String.t()) :: boolean
  @callback close(String.t()) :: :ok | {:error, term}
  @callback attach_refused?(String.t()) :: boolean
  @callback head_seq(String.t()) :: non_neg_integer
  @callback outbox_pending() :: non_neg_integer
  @callback topic_meta(String.t()) :: map
  @callback runtime_snapshot(Path.t()) :: :ok | {:ok, term} | {:error, term}
  @callback restore_rows(String.t(), map) :: :ok | {:error, term}

  @behaviour __MODULE__

  @server Runtime
  @store Polianka.EventStore
  @live_states ["starting", "live", "running"]

  @doc "Statuses that count as a running session."
  def live_states, do: @live_states

  @doc "Every user topic of the hub store (system topics, ids starting with `_`, are not moved)."
  @impl true
  def topics do
    case Reader.q(@store, Reader.topics_sql(), [], 60_000) do
      {:ok, rows} -> rows |> Enum.map(&hd/1) |> Enum.reject(&Inventory.system?/1) |> Enum.sort()
      _ -> []
    end
  end

  @doc "The session rows of `topic` (each with its `\"id\"`)."
  @impl true
  def sessions(topic) do
    for {sid, row} <- Runtime.sessions(), row["topic"] == topic, do: Map.put_new(row, "id", sid)
  end

  @impl true
  def run_dirs(topic), do: topic |> sessions() |> Enum.map(& &1["run"]) |> Enum.filter(&is_binary/1) |> Enum.uniq()

  @impl true
  def attached?(topic), do: Lease.attached?(%{inst: @server, topic: topic}, topic)

  @impl true
  def close(topic) do
    cmd = %{
      "op" => "close_topic",
      "topic" => topic,
      "now" => true,
      "actor" => "migration",
      "via" => "window",
      "cause" => "migration_window"
    }

    case Runtime.handle(@server, cmd) do
      %{"accepted" => false, "error" => e} -> {:error, e}
      _ -> :ok
    end
  end

  @doc "Is every start path of `topic` refused right now? Reads the same predicate `topic_attach` and every start path check."
  @impl true
  def attach_refused?(topic), do: not Owner.local?(topic)

  @impl true
  def head_seq(topic), do: Reader.last_seq(@store, topic)

  @doc "The slug and folder of a topic, from its manager (or root) session row: what pjcode finds it by."
  @impl true
  def topic_meta(topic) do
    rows = Enum.filter(sessions(topic), &(&1["role"] in ["manager", "root"]))
    row = Enum.find(rows, &(&1["status"] not in ["complete", "killed", "dead", "released"])) || List.first(rows) || %{}
    %{"slug" => row["slug"] || row["name"] || topic, "cwd" => row["cwd"]}
  end

  @doc "A consistent copy of the runtime's `runtime.db` at `dest` (`VACUUM INTO` through the node's own handle: the file is exclusive)."
  @impl true
  def runtime_snapshot(dest) do
    with {:ok, _} <- Sql.all(Env.get(@server).db, "VACUUM INTO ?1", [dest]), do: :ok
  end

  @doc """
  Give a topic's runtime rows back to the live runtime (rollback after use): session rows through the session
  table (ETS and runtime.db), settings, autonomy and applied commands straight into runtime.db. A runtime that
  keeps settings in memory reads them again at its next start.
  """
  @impl true
  def restore_rows(_topic, %{sessions: sessions, pairs: pairs, applied: applied}) do
    table = SessionTable.table_for(@server)
    db = Env.get(@server).db

    with :ok <-
           Enum.find_value(sessions, :ok, fn row ->
             if(SessionTable.put(table, row) == :ok, do: nil, else: {:error, :put})
           end),
         :ok <- EdgeStore.kv_put_many(db, pairs) do
      Enum.each(applied, fn {id, body} -> EdgeStore.applied_put(db, id, body) end)
    end
  end

  @doc "Edge events not yet acked by the hub (0 when no edge link client runs: the in-node edge writes straight to the store)."
  @impl true
  def outbox_pending do
    case Process.whereis(Client) do
      nil -> 0
      _ -> Client.status() |> Map.get(:outbox, 0)
    end
  catch
    :exit, _ -> 0
  end
end
