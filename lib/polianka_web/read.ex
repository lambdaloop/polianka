defmodule PoliankaWeb.Read do
  @moduledoc """
  Read side of the LiveView hub (docs/phase3.md, lane L3d). Every function returns
  `{:ok, value} | {:error, reason}` and is bounded by a timeout (default 2 s, `timeout:` opt):
  a slow read is `{:error, :timeout}`, never an exit in the caller.

  Data sources:
    * projection rows of a topic, from its `Polianka.Topic.Server` (`{:rows, table}`). Imported topics have
      no running server: one is started on demand under `Polianka.Topics` (`ensure_topic/2`). A start that
      takes longer than the timeout keeps going in the background; the caller gets `{:error, :timeout}`
      and the next call finds the server up.
    * transcript entries: entities of kind `"transcript_entry"` (topic = node id) in the event store.

  Shapes: projection rows are string-keyed maps exactly as the hub's SQLite rows (`row["status"]`), with
  JSON columns decoded. `topics/1` returns atom-keyed summaries (see `t:topic_summary/0`).

  Errors: `:timeout`, `:not_found` (unknown topic/node), `:errored` (topic over its restart budget),
  `{:store, term}`.
  """
  alias Polianka.EventStore.Reader
  alias Polianka.Machine.Pages, as: MachinePages
  alias Polianka.Topic
  alias PoliankaWeb.Read.{Nodes, Topics}

  @timeout 2_000

  def safe_call(f) do
    f.()
  catch
    :exit, r -> {:error, {:exit, r}}
  end

  @type row :: %{optional(String.t()) => term}
  @type tid :: String.t()
  @type nid :: String.t()
  @type opts :: keyword
  @type result(t) :: {:ok, t} | {:error, term}

  @type topic_summary :: %{
          id: tid,
          slug: String.t() | nil,
          title: String.t() | nil,
          attention: integer,
          updated_at: String.t() | nil,
          archived: boolean,
          online: boolean,
          status: String.t() | nil,
          cost_usd: number,
          root_session: nid | nil,
          loading: boolean
        }

  @type entry :: %{
          optional(String.t()) => term
        }

  # Topic list, summaries and the per-topic server lifecycle behind `PoliankaWeb.Read`.
  defdelegate topics(a1 \\ []), to: PoliankaWeb.Read.Topics
  defdelegate topic(a1, a2 \\ []), to: PoliankaWeb.Read.Topics
  defdelegate manager(a1, a2 \\ []), to: PoliankaWeb.Read.Topics
  defdelegate ensure_topic(a1, a2 \\ @timeout), to: PoliankaWeb.Read.Topics
  defdelegate topic_of(a1, a2 \\ @timeout), to: PoliankaWeb.Read.Topics
  defdelegate remember_node(a1, a2), to: PoliankaWeb.Read.Topics
  defdelegate init_cache(), to: PoliankaWeb.Read.Topics

  # Node-level reads (transcript, asks, commands, feed, media) behind `PoliankaWeb.Read`.
  defdelegate node(a1, a2 \\ []), to: PoliankaWeb.Read.Nodes
  defdelegate transcript(a1, a2 \\ []), to: PoliankaWeb.Read.Nodes
  defdelegate access_timeline(a1, a2 \\ []), to: PoliankaWeb.Read.AccessTimeline
  defdelegate outside_pairs(a1, a2, a3), to: PoliankaWeb.Read.Nodes
  defdelegate open_asks(a1, a2 \\ []), to: PoliankaWeb.Read.Nodes
  defdelegate commands(a1, a2 \\ []), to: PoliankaWeb.Read.Nodes
  defdelegate mark_seen(a1, a2 \\ []), to: PoliankaWeb.Read.Nodes
  defdelegate asks(a1, a2 \\ []), to: PoliankaWeb.Read.Nodes
  defdelegate ask(a1, a2), to: PoliankaWeb.Read.Nodes
  defdelegate feed(a1, a2 \\ []), to: PoliankaWeb.Read.Nodes
  defdelegate media(a1, a2 \\ []), to: PoliankaWeb.Read.Nodes
  defdelegate slim_ask(a1), to: PoliankaWeb.Read.Nodes
  defdelegate clean_entry(a1), to: PoliankaWeb.Read.Nodes

  # Report, results, ledger, watches and check reads behind `PoliankaWeb.Read`.
  defdelegate results(a1, a2 \\ []), to: PoliankaWeb.Read.Reports
  defdelegate ledger(a1, a2 \\ []), to: PoliankaWeb.Read.Reports
  defdelegate watches(a1, a2 \\ []), to: PoliankaWeb.Read.Reports
  defdelegate report(a1, a2 \\ []), to: PoliankaWeb.Read.Reports
  defdelegate overview(a1, a2 \\ []), to: PoliankaWeb.Read.Reports
  defdelegate checks(a1, a2 \\ 2_000), to: PoliankaWeb.Read.Reports
  defdelegate check_cmd(a1, a2), to: PoliankaWeb.Read.Reports
  defdelegate reported(a1, a2 \\ 2_000), to: PoliankaWeb.Read.Reports
  defdelegate spawn_task(a1, a2 \\ 2_000), to: PoliankaWeb.Read.Reports
  defdelegate result(a1, a2 \\ []), to: PoliankaWeb.Read.Reports

  # Per-topic model catalog reads behind `PoliankaWeb.Read`.
  defdelegate models(a1, a2 \\ []), to: PoliankaWeb.Read.Models
  defdelegate models_stale(a1), to: PoliankaWeb.Read.Models
  defdelegate models_cached(a1), to: PoliankaWeb.Read.Models

  # Hub pages reads (workstations, pairing, archive, about) behind `PoliankaWeb.Read`.
  defdelegate workstations(), to: PoliankaWeb.Read.Hub
  defdelegate pairings_pending(), to: PoliankaWeb.Read.Hub
  defdelegate pairing(a1), to: PoliankaWeb.Read.Hub
  defdelegate archived_topics(a1 \\ []), to: PoliankaWeb.Read.Hub
  defdelegate topic_settings_row(a1, a2 \\ []), to: PoliankaWeb.Read.Hub
  defdelegate about(), to: PoliankaWeb.Read.Hub

  # ------------------------------------------------------------------ plumbing (also used by Actions)

  @doc "Raw projection rows of `table` restricted to topic `tid` (escape hatch for pages)."
  @spec table(tid, String.t(), opts) :: result([row])
  def table(tid, table, opts \\ []), do: Topics.topic_table(tid, table, opts)

  @doc false
  def timeout(opts), do: Keyword.get(opts, :timeout, @timeout)

  @doc "Projection rows of a topic's table (starts the topic on demand)."
  @spec rows(tid, String.t(), timeout) :: result([row])
  def rows(tid, table, t \\ @timeout) do
    with {:ok, _} <- Topics.ensure_topic(tid, t) do
      case Topic.rows(tid, table, t) do
        {:ok, l} -> {:ok, l}
        {:error, :no_topic} -> {:error, :not_found}
        e -> e
      end
    end
  end

  @doc "Like `rows/3` without the big columns pages do not show (effective_access, access, sandbox, prompt)."
  @spec slim_rows(tid, String.t(), timeout) :: result([row])
  def slim_rows(tid, table, t \\ @timeout) do
    with {:ok, _} <- Topics.ensure_topic(tid, t), do: no_topic(Topic.slim_rows(tid, table, t))
  end

  @doc "One projection row by primary key (`{:ok, nil}` when absent), without copying the table."
  @spec row(tid, String.t(), term, timeout) :: result(row | nil)
  def row(tid, table, key, t \\ @timeout) do
    with {:ok, _} <- Topics.ensure_topic(tid, t), do: no_topic(Topic.row(tid, table, key, t))
  end

  defp no_topic({:error, :no_topic}), do: {:error, :not_found}
  defp no_topic(r), do: r

  @doc """
  One tool call of `nid` by entry id, with its result (matched by call id, newest) or nil: the full view of a
  tool card (TS web/toolfull.py `/frag/toolcall/<node>/<entry_id>`). `{:error, :not_found}` unless it is a tool_call.
  """
  def tool_call(nid, eid, opts \\ []) do
    t = timeout(opts)

    with {:ok, [[d]]} <-
           q("SELECT data FROM entities WHERE kind = 'transcript_entry' AND id = ?1", ["#{nid}/#{eid}"], t),
         %{"kind" => "tool_call"} = e <- d |> JSON.decode!() |> Nodes.clean_entry() do
      cid = get_in(e, ["body", "tool", "call_id"])

      res =
        with true <- is_binary(cid),
             {:ok, [[r] | _]} <-
               q(
                 "SELECT data FROM entities WHERE kind = 'transcript_entry' AND topic = ?1 AND json_extract(data, '$.kind') = 'tool_result' " <>
                   "AND json_extract(data, '$.body.tool.call_id') = ?2 ORDER BY json_extract(data, '$.ord') DESC LIMIT 1",
                 [nid, cid],
                 t
               ) do
          r |> JSON.decode!() |> Nodes.clean_entry()
        else
          _ -> nil
        end

      {:ok, e, res}
    else
      {:error, _} = err -> err
      _ -> {:error, :not_found}
    end
  end

  def q(sql, params, t) do
    case machine_topic(params) do
      nil ->
        store_q(sql, params, t)

      tid ->
        case MachinePages.call(tid, {:q, sql, params}) do
          {:ok, res} -> res
          {:error, why} -> {:error, {:store, why}}
        end
    end
  end

  # On a machine's pages endpoint (`Polianka.Machine.Pages`, lane L2) there is no event store process: a read of a
  # homed topic or of one of its sessions (the first parameter) runs in that topic's node.
  defp machine_topic([p | _]) when is_binary(p) do
    if MachinePages.running?() and Process.whereis(Topic.store_name()) == nil,
      do: if(p in MachinePages.topics(), do: p, else: MachinePages.topic_of(p))
  end

  defp machine_topic(_), do: nil

  defp store_q(sql, params, t) do
    case Reader.q(Topic.store_name(), sql, params, t) do
      {:ok, rows} -> {:ok, rows}
      {:error, :timeout} -> {:error, :timeout}
      {:error, e} -> {:error, {:store, e}}
      e -> {:error, {:store, e}}
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, r -> {:error, {:store, r}}
  end

  def find(l, id) do
    case Enum.find(l, &(&1["id"] == id)) do
      nil -> {:error, :not_found}
      r -> {:ok, r}
    end
  end

  def by_created(l), do: Enum.sort_by(l, &(&1["created_at"] || ""))

  def summary(tid, r) do
    %{
      id: tid,
      slug: r["name"],
      title: r["title"],
      attention: r["attention"] || 0,
      updated_at: r["last_event_at"] || r["updated_at"],
      archived: r["archived"] in [1, true],
      online: live_online(tid),
      status: r["rollup_status"],
      cost_usd: r["cost_usd"] || 0,
      root_session: r["root_session"],
      loading: false
    }
  end

  # Online means a root (ext/edge host) is connected to the topic server now, as in
  # the TS hub. The imported topics.online column is a stale snapshot.
  defp live_online(tid) do
    case Polianka.Topic.whereis(tid) do
      pid when is_pid(pid) ->
        try do
          match?({:ok, %{connected: true}}, GenServer.call(pid, :info, 300))
        catch
          :exit, _ -> false
        end

      _ ->
        false
    end
  end

  def loading(tid) do
    %{
      id: tid,
      slug: nil,
      title: nil,
      attention: 0,
      updated_at: nil,
      archived: false,
      online: false,
      status: nil,
      cost_usd: 0,
      root_session: nil,
      loading: true
    }
  end
end
