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
  """
  require Logger
  alias Polianka.Broker.Grants
  alias Polianka.EventStore

  @page 1_000
  @timeout 10_000
  @cols Enum.join(EventStore.Sql.event_cols(), ", ")

  defstruct rowid: 0, grants: %{}, hosts: %{}

  @type t :: %__MODULE__{rowid: non_neg_integer(), grants: map(), hosts: map()}

  @doc "The cache brought up to the end of the log (`nil` starts from nothing). `{:error, _}` on a read failure."
  @spec advance(term(), t() | nil) :: {:ok, t()} | {:error, term()}
  def advance(store, nil), do: advance(store, %__MODULE__{})

  def advance(store, %__MODULE__{} = c) do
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
  def rows(%__MODULE__{grants: grants, hosts: hosts}, edge) do
    for {gid, g} <- grants, mine?(hosts, g["topic"], edge) do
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
      do: %{c | hosts: Map.put(c.hosts, t, p["edge"] || h)},
      else: %{c | hosts: Map.delete(c.hosts, t)}
  end

  defp fold(c, _), do: c

  @doc """
  Answer a pending register call from a task: fold, then reply with `welcome` plus this edge's `:grants`
  (nil on a read failure, never an empty list), and hand the cache back to the calling core process.
  The reply is sent even if the fold crashes, so the edge is never left waiting.
  """
  @spec reply_async(GenServer.from(), map(), String.t(), term(), t() | nil) :: :ok
  def reply_async(from, welcome, edge, store, cache) do
    core = self()

    started =
      Polianka.Bg.start(:edge_link_grants, fn ->
        {grants, cache} = snapshot(store, cache, edge)
        GenServer.reply(from, {:ok, Map.put(welcome, :grants, grants)})
        if cache, do: send(core, {:grants_folded, cache})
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
      with {:ok, c} <- advance(store, nil), do: send(core, {:grants_folded, c})
    end)
  end

  @doc "The cache with the higher rowid."
  def newer(%__MODULE__{rowid: a} = old, %__MODULE__{rowid: b}) when a >= b, do: old
  def newer(_old, new), do: new

  defp snapshot(store, cache, edge) do
    case advance(store, cache) do
      {:ok, c} ->
        {rows(c, edge), c}

      {:error, e} ->
        Logger.warning("edge link: grant snapshot unavailable (#{inspect(e)})")
        {nil, nil}
    end
  catch
    kind, e ->
      Logger.warning("edge link: grant snapshot failed (#{inspect({kind, e})})")
      {nil, nil}
  end
end
