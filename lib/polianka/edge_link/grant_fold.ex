defmodule Polianka.EdgeLink.GrantFold do
  @moduledoc """
  Incremental fold of core's standing grants for the register welcome (`Polianka.EdgeLink.Core`).

  The welcome used to re-read and re-fold every `grant.changed` event on each register, inside the
  core process. This keeps a cache (`%GrantFold{rowid, grants, hosts}`) that `advance/2` brings up to
  date by reading only the events past `rowid` (the `events_type` index, 1,000 rows a page), so a warm
  register folds nothing and a cold one is paged. It runs in a task, never in the core process.

  `hosts` maps a topic to the edge that serves it (from native `topic.hello` events), so `rows/2`
  sends an edge only the grants of its own topics plus topic-less ones. A grant whose topic has no
  known edge is sent to everyone: a grant is never dropped for lack of a host.

  Records path (lane C): `sync/3` turns every folded grant of a hosted topic into a wanted `grant` record owned by
  `"machine:<host>"` (`machines` maps a topic to its host), re-wanted when the host or the grant changes. The
  machine applies it (`Polianka.Broker.Grants.Reconciler`). A topic with grant records is left out of the welcome
  rows of an edge that reads them: its grants arrive as records only.
  """
  require Logger
  alias Polianka.Broker.Grants
  alias Polianka.EventStore
  alias Polianka.Records.{Record, Store, Switch}

  @page 1_000
  @timeout 10_000
  @cols Enum.join(EventStore.Sql.event_cols(), ", ")

  defstruct rowid: 0, grants: %{}, hosts: %{}, machines: %{}

  @type t :: %__MODULE__{rowid: non_neg_integer(), grants: map(), hosts: map(), machines: map()}

  @doc "The cache brought up to the end of the log (`nil` starts from nothing). `{:error, _}` on a read failure."
  @spec advance(term(), t() | nil) :: {:ok, t()} | {:error, term()}
  def advance(store, nil), do: advance(store, %__MODULE__{})

  def advance(store, %__MODULE__{} = c) do
    # a cache from before a field was added (hot reload) gets that field's default
    c = Map.merge(%__MODULE__{}, c)

    sql =
      "SELECT #{@cols} FROM events WHERE rowid > ?1 AND type IN ('grant.changed', 'topic.hello') " <>
        "ORDER BY rowid LIMIT ?2"

    case EventStore.Reader.q(store, sql, [c.rowid, @page], @timeout) do
      {:ok, []} ->
        {:ok, c}

      {:ok, rows} ->
        c = Enum.reduce(rows, c, &fold(&2, EventStore.Reader.decode(&1)))
        c = %{c | rowid: hd(List.last(rows))}
        if length(rows) < @page, do: {:ok, c}, else: advance(store, c)

      e ->
        {:error, e}
    end
  end

  @doc "The grant rows an edge is welcomed with: the grants of topics it serves, topic-less ones, and unhosted ones."
  @spec rows(t(), String.t()) :: [map()]
  def rows(c, edge, skip? \\ fn _topic -> false end)

  def rows(%__MODULE__{grants: grants, hosts: hosts}, edge, skip?) do
    for {gid, g} <- grants, mine?(hosts, g["topic"], edge), g["topic"] == nil or not skip?.(g["topic"]) do
      g |> Map.get("fields", %{}) |> Map.merge(%{"id" => gid, "state" => g["state"], "topic" => g["topic"]})
    end
  end

  defp mine?(_hosts, nil, _edge), do: true

  defp mine?(hosts, topic, edge) do
    case hosts do
      %{^topic => host} -> host == edge
      _ -> true
    end
  end

  defp fold(c, %{"type" => "grant.changed"} = ev), do: %{c | grants: Grants.reduce(c.grants, ev)}

  defp fold(c, %{"type" => "topic.hello", "topic" => t, "payload" => %{"host" => h} = p}) do
    if p["native"] == true,
      do: %{c | hosts: Map.put(c.hosts, t, p["edge"] || h), machines: Map.put(c.machines, t, h)},
      else: %{c | hosts: Map.delete(c.hosts, t), machines: Map.delete(c.machines, t)}
  end

  defp fold(c, _), do: c

  @doc "The edge's hello caps (a list of strings), else nil: an edge without caps keeps every grant in its welcome."
  def hello_caps(%{"caps" => caps}) when is_list(caps), do: if(Enum.all?(caps, &is_binary/1), do: caps)
  def hello_caps(_), do: nil

  @doc """
  Answer a pending register call from a task: fold, then reply with `welcome` plus this edge's `:grants`
  (nil on a read failure, never an empty list), and hand the cache back to the calling core process.
  The reply is sent even if the fold crashes, so the edge is never left waiting. `caps` are the edge's hello
  caps: a topic's grants leave the welcome only when the topic has grant records and the edge reads them
  (`Switch.topic_ready?/2`; nil caps never skip).
  """
  @spec reply_async(GenServer.from(), map(), String.t(), term(), t() | nil, [String.t()] | nil) :: :ok
  def reply_async(from, welcome, edge, store, cache, caps \\ nil) do
    core = self()

    started =
      Polianka.Bg.start(:edge_link_grants, fn ->
        {grants, cache} = snapshot(store, cache, edge, caps)
        GenServer.reply(from, {:ok, Map.put(welcome, :grants, grants)})
        if cache, do: send(core, {:grants_folded, cache})
        if cache, do: locked_sync(store, cache)
      end)

    # no task, no reply: answer the register ourselves, without grants (the edge keeps its own)
    with {:error, _} <- started, do: GenServer.reply(from, {:ok, Map.put(welcome, :grants, nil)})
    :ok
  end

  @doc "Warm the cache in a task at boot so the first register folds nothing (`{:grants_folded, cache}` to the caller)."
  @spec warm(term()) :: {:ok, pid()} | {:error, term()}
  def warm(store) do
    core = self()

    Polianka.Bg.start(:edge_link_grants_warm, fn ->
      with {:ok, c} <- advance(store, nil) do
        send(core, {:grants_folded, c})
        locked_sync(store, c)
      end
    end)
  end

  @doc "The cache with the higher rowid."
  def newer(%__MODULE__{rowid: a} = old, %__MODULE__{rowid: b}) when a >= b, do: old
  def newer(_old, new), do: new

  defp snapshot(store, cache, edge, caps) do
    case advance(store, cache) do
      {:ok, c} ->
        recorded = if Switch.topic_ready?(caps, Grants.kind()), do: recorded_topics(store), else: MapSet.new()
        {rows(c, edge, &MapSet.member?(recorded, &1)), c}

      {:error, e} ->
        Logger.warning("edge link: grant snapshot unavailable (#{inspect(e)})")
        {nil, nil}
    end
  catch
    kind, e ->
      Logger.warning("edge link: grant snapshot failed (#{inspect({kind, e})})")
      {nil, nil}
  end

  @doc """
  Bring the wanted `grant` records in line with the fold (hub side, writer `"hub"`). For each grant of a topic with
  a known host the record is (re)wanted with the grant's data and owner `"machine:<host>"` when any of them changed (compare-and-set on the version read).
  Returns counts `%{wanted, same, skipped, errors}`; never raises.
  """
  @spec sync(term(), t()) :: map()
  def sync(store, %__MODULE__{} = c) do
    do_sync(store, c)
  rescue
    e ->
      Logger.warning("edge link: grant records sync failed (#{Exception.message(e)})")
      %{wanted: 0, same: 0, skipped: 0, errors: 1}
  end

  defp do_sync(store, c) do
    c = Map.merge(%__MODULE__{}, c)
    have = Map.new(Store.list(store, kind: Grants.kind(), half: "wanted"), &{&1.id, &1})

    Enum.reduce(c.grants, %{wanted: 0, same: 0, skipped: 0, errors: 0}, fn {gid, g}, acc ->
      topic = g["topic"]
      host = is_binary(topic) && c.machines[topic]

      if is_binary(host) do
        to = %{topic: topic, owner: "machine:" <> host}
        n = want_one(store, have[gid], gid, g, to)
        Map.update!(acc, n, &(&1 + 1))
      else
        Map.update!(acc, :skipped, &(&1 + 1))
      end
    end)
  end

  @doc """
  `advance/2` then `sync/2` in a task, handing the cache back as `{:grants_folded, cache}` (periodic hub tick).
  """
  @spec sync_async(term(), t() | nil) :: {:ok, pid()} | {:error, term()}
  def sync_async(store, cache) do
    core = self()

    Polianka.Bg.start(:edge_link_grants_sync, fn ->
      with {:ok, c} <- advance(store, cache) do
        send(core, {:grants_folded, c})
        locked_sync(store, c)
      end
    end)
  end

  # one sync at a time per node (a caller that finds one running skips: retries 0)
  defp locked_sync(store, c), do: :global.trans({{__MODULE__, :sync}, self()}, fn -> sync(store, c) end, [node()], 0)

  defp want_one(store, cur, gid, g, %{topic: topic, owner: owner}) do
    data = Grants.record_data(g)

    if match?(%Record{owner: ^owner, topic: ^topic, data: ^data}, cur) do
      :same
    else
      f = %{topic: topic, owner: owner, data: data, expect: (cur && cur.version) || 0}

      case Store.want(store, "hub", Grants.kind(), gid, f) do
        {:ok, _} ->
          :wanted

        e ->
          Logger.warning("edge link: grant record #{gid} not written (#{inspect(e)})")
          :errors
      end
    end
  rescue
    e ->
      Logger.warning("edge link: grant record #{gid} failed (#{Exception.message(e)})")
      :errors
  end

  # the topics whose grants are wanted records (their grants leave the welcome)
  defp recorded_topics(store) do
    for(w <- Store.list(store, kind: Grants.kind(), half: "wanted"), is_binary(w.topic), do: w.topic) |> MapSet.new()
  catch
    kind, reason -> Polianka.Safe.fallback(:grant_fold_recorded, kind, reason, MapSet.new())
  end
end
