defmodule Polianka.TopicLink.HomeBackfill do
  @moduledoc """
  The c13 pieces of `topic_home` that run on the hub (lane H), called from `Polianka.TopicLink.MoveRec`'s sweep and
  from a finished move:

    * `run/2` (rule 2, fill from what is stored, same ids as rule 1): one `topic_home` wanted per owner catalog row
      (`Polianka.TopicLink.Catalog.all/1`), written by `hub`, id = topic, data in the one `topic_home` shape
      (`Polianka.TopicLink.Catalog.home_data/3`: `"home"`, `"slug"`, `"cwd"`, the row). A live row's home is the core
      host. Only where no wanted exists (`expect: 0`), so it never overwrites a decision. While the topic's
      `topic_home` switch is `old` the catalog is still the truth: a wanted that names another home is brought back
      in step (one write per catalog change, never a no-op write), so a flip to `new` starts current.
    * `rollback/2` (rule 4, rollback rebuilds the old path): with the rollback flag on, every catalog entity row is
      rebuilt from the last `topic_home` wanted, so the `old` path answers with the home the records decided.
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
        case Store.get(store, @kind, topic, "wanted") do
          nil ->
            write(store, topic, wanted_data(row, core), 0, "backfill from the owner catalog")

          %Record{} = w ->
            old? = Switch.mode(store, @kind, topic) == "old" and not Record.ending?(w)
            data = Catalog.home_data(row, w.data, core)

            # one write per catalog change: only when the catalog row names another home than the record
            if old? and catalog_home(row, core) != (w.data || %{})["home"],
              do: write(store, topic, data, w.version, "the owner catalog moved #{topic} (old mode)"),
              else: false
        end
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

  @doc """
  Rebuild the owner catalog from the last `topic_home` wanted (rule 4), only for topics whose stored `topic_home`
  mode is `new` or `shadow` (`Polianka.Records.Switch.stored_mode/3`, the flag ignored): in mode `old` the catalog
  already is the truth and the backfill follows it. Options: `:core`.
  """
  def rollback(store, opts \\ []) do
    core = core(opts)
    rows = Catalog.entities(store)
    switched = for {t, %{@kind => m}} <- Switch.table(store), m in ["new", "shadow"], into: MapSet.new(), do: t

    changed =
      for %Record{half: "wanted"} = w <- Store.list(store, kind: @kind, half: "wanted"),
          MapSet.member?(switched, w.id),
          not Record.ending?(w),
          home = (w.data || %{})["home"],
          is_binary(home),
          row = Map.get(rows, w.id, %{"owner" => "live", "window_epoch" => 0}),
          catalog_home(row, core) != home,
          into: %{},
          do: {w.id, row_for(row, home, core, w.data)}

    if changed == %{} do
      {:ok, 0}
    else
      with :ok <- Catalog.put_entities(store, changed), do: {:ok, map_size(changed)}
    end
  end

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
