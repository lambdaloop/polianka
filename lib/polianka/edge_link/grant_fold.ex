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
end
