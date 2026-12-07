defmodule Polianka.TopicLink.HomeShapeTest do
  # one `topic_home` wanted data shape for lane G (the owner catalog adapter) and lane H (moves, home records, the
  # backfill): a record written by either path reads back the same home through both
  use ExUnit.Case, async: false

  alias Polianka.EventStore
  alias Polianka.Records.{Shadow, Store, Switch}
  alias Polianka.TopicLink.{Catalog, HomeBackfill, HomeRec}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"home_shape_store_#{System.unique_integer([:positive])}"

    start_supervised!(
      {EventStore, path: Path.join(dir, "hub.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off},
      id: name
    )

    for t <- ~w(t1 t2 t3), do: Shadow.reset("topic_home", t)
    {:ok, store: name, core: Catalog.core_host()}
  end

  defp new(s, t), do: {:ok, _} = Switch.set(s, "lili", "topic_home", t, "new")
  defp rec(s, t), do: Store.get(s, "topic_home", t, "wanted")

  # the home lane G reads (catalog row) and lane H reads (`HomeRec.home/2`), as one pair
  defp homes(s, t, core), do: {HomeBackfill.catalog_home(Catalog.get(s, t), core), HomeRec.home(s, t)}

  # a lane H move write, as `Polianka.TopicLink.MoveRec` writes it
  defp move(s, t, to) do
    w = rec(s, t)
    merge = %{"home" => to, "from" => w.data["home"]}
    {:ok, _} = Store.want(s, "hub", "topic_home", t, %{merge: merge, expect: w.version})
  end

  test "records written by either path read back the same home", %{store: s, core: core} do
    new(s, "t1")

    # lane G writes a moved row: both read its home
    :ok = Catalog.put(s, "t1", Catalog.moved_row("h1", 2, "one", "/w/one"))
    assert {"h1", "h1"} = homes(s, "t1", core)
    assert %{"owner" => "topic_node", "home" => "h1", "window_epoch" => 2, "slug" => "one"} = Catalog.get(s, "t1")

    # lane H moves it: both read the new home, the window epoch kept
    move(s, "t1", "h2")
    assert {"h2", "h2"} = homes(s, "t1", core)
    assert %{"owner" => "topic_node", "home" => "h2", "window_epoch" => 2, "cwd" => "/w/one"} = Catalog.get(s, "t1")

    # lane G writes a live row: lane H reads the core host, not an empty home
    :ok = Catalog.put(s, "t1", %{"owner" => "live", "window_epoch" => 3})
    assert {^core, ^core} = homes(s, "t1", core)
    assert %{"home" => ^core} = d = rec(s, "t1").data
    # a catalog write naming another home ends the old move
    refute Map.has_key?(d, "from")

    # lane H moves it away and back to the core host: a live row again
    move(s, "t1", "h3")
    assert {"h3", "h3"} = homes(s, "t1", core)
    move(s, "t1", core)
    assert {^core, ^core} = homes(s, "t1", core)
    assert %{"owner" => "live", "window_epoch" => 3} = Catalog.get(s, "t1")
  end

  test "a catalog write keeps lane H's state and is a compare-and-set", %{store: s, core: core} do
    row = fn we, slug -> Catalog.moved_row("h1", we, slug, nil) |> Map.put("moved_at", 1) end
    new(s, "t1")
    :ok = Catalog.put(s, "t1", row.(0, nil))
    :ok = HomeRec.close(s, "hub", "t1")
    v = rec(s, "t1").version

    :ok = Catalog.put(s, "t1", row.(1, "one"))
    assert %{version: v2, data: %{"open" => false, "home" => "h1", "slug" => "one"}} = rec(s, "t1")
    assert v2 == v + 1
    assert {"h1", "h1"} = homes(s, "t1", core)

    # an unchanged put writes nothing
    :ok = Catalog.put(s, "t1", row.(1, "one"))
    assert rec(s, "t1").version == v2
  end

  test "backfill brings both older shapes to the one shape, once, and shadow agrees", %{store: s, core: core} do
    # t1: lane G's first shape (the data is the row); t2: lane H's first shape; t3: an entity row, no record
    g_row = Catalog.moved_row("h1", 1, "one", "/w/one")
    {:ok, _} = Store.want(s, "hub", "topic_home", "t1", owner: "node:t1", topic: "t1", data: g_row)
    {:ok, _} = Store.want(s, "hub", "topic_home", "t2", owner: "node:t2", topic: "t2", data: %{"home" => "h2", "slug" => nil, "cwd" => nil})
    :ok = Catalog.put(s, "t3", Catalog.moved_row("h3", 0, nil, nil))
    for t <- ~w(t1 t2), do: new(s, t)
    {:ok, _} = Switch.set(s, "lili", "topic_home", "t3", "shadow")

    assert {:ok, ["t1", "t2", "t3"]} = Catalog.backfill(s)
    assert {:ok, []} = Catalog.backfill(s)

    for {t, h} <- [{"t1", "h1"}, {"t2", "h2"}, {"t3", "h3"}] do
      d = rec(s, t).data
      assert %{"home" => ^h, "row" => %{"home" => ^h, "owner" => "topic_node"}} = d
      assert d == Catalog.home_data(Catalog.home_row(d, core), d, core)
    end

    assert {"h1", "h1"} = homes(s, "t1", core)
    assert {"h2", "h2"} = homes(s, "t2", core)
    assert %{"owner" => "topic_node", "home" => "h1", "window_epoch" => 1, "cwd" => "/w/one"} = Catalog.get(s, "t1")

    # the backfilled shadow topic reads its record as its entity row
    assert %{"home" => "h3"} = Catalog.get(s, "t3")
    assert %{"t3" => %{"home" => "h3"}} = Catalog.all(s)
    assert %{differ: 0} = Shadow.report("topic_home", "t3")
  end
end
