defmodule Polianka.TopicLink.HomeBackfill do
  @moduledoc """
  The c13 pieces of `topic_home` that run on the hub (lane H), called from `Polianka.TopicLink.MoveRec`'s sweep and
  from a finished move:

    * `run/2` (rule 2, fill from what is stored, same ids as rule 1): one `topic_home` wanted per owner catalog row
      (`Polianka.TopicLink.Catalog.all/1`), written by `hub`, id = topic, data in the one `topic_home` shape
      (`Polianka.TopicLink.Catalog.home_data/3`: `"home"`, `"slug"`, `"cwd"`, the row). A live row's home is the core
      host. Only where no wanted exists (`expect: 0`), so it never overwrites a decision.
    * `mirror/3`: rewrite one catalog row from a home (a finished move keeps the catalog current in `new`).

  Each answers `{:ok, n}` with the number of rows or records written.
  """
  require Logger

  alias Polianka.Records.{Record, Store, Switch}
  alias Polianka.TopicLink.Catalog

  @kind "topic_home"
  @writer "hub"

  @doc "Backfill `topic_home` from the owner catalog (rule 2). Options: `:core` (the live node's host)."
  def run(store, opts \\ []) do
    core = core(opts)

    n =
      Enum.count(Catalog.all(store), fn {topic, row} ->
        Store.get(store, @kind, topic, "wanted") == nil and
          write(store, topic, wanted_data(row, core), 0, "backfill from the owner catalog")
      end)

    {:ok, n}
  end

  defp write(store, topic, data, expect, reason) do
    fields = %{topic: topic, owner: Switch.owner(topic), data: data, expect: expect, reason: reason}

    case Store.want(store, @writer, @kind, topic, fields) do
      {:ok, %Record{}} ->
        true

      {:ok, _} ->
        false

      {:error, why} ->
        Logger.info("topic_home backfill of #{topic} skipped: #{inspect(why, limit: 5)}")
        false
    end
  end

  @doc "The wanted data of an owner catalog row (`Polianka.TopicLink.Catalog.home_data/3`): a live row lives on `core`."
  def wanted_data(row, core), do: Catalog.home_data(row, nil, core)

  @doc "Rewrite the catalog row of `topic` to home `:to` (options `:to`, `:core`), when it names another home."
  def mirror(store, topic, opts) do
    core = core(opts)
    to = Keyword.fetch!(opts, :to)
    row = Catalog.get(store, topic)

    if catalog_home(row, core) == to do
      {:ok, 0}
    else
      data = (Store.get(store, @kind, topic, "wanted") || %Record{data: %{}}).data || %{}
      with :ok <- Catalog.put(store, topic, row_for(row, to, core, data)), do: {:ok, 1}
    end
  end

  @doc "The home an owner catalog row names (a live row: `core`)."
  def catalog_home(%{"owner" => "topic_node"} = row, _core), do: row["home"]
  def catalog_home(_row, core), do: core

  defp row_for(row, home, core, _data) when home == core,
    do: %{"owner" => "live", "window_epoch" => row["window_epoch"] || 0}

  defp row_for(row, home, _core, data) do
    Catalog.moved_row(home, row["window_epoch"] || 0, data["slug"] || row["slug"], data["cwd"] || row["cwd"])
  end

  defp core(opts), do: opts[:core] || Catalog.core_host()
end
