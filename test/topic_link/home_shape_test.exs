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

    for t <- ~w(t1 t2 t3 t4 t5), do: Shadow.reset("topic_home", t)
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
    # a catalog write during a move keeps lane H's "from" (lane H drops it once the home passed its handoff)
    assert %{"home" => ^core, "from" => "h1"} = rec(s, "t1").data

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

  test "a lane H write between the catalog's read and write is merged by the compare-and-set retry", %{store: s} do
    new(s, "t1")
    :ok = Catalog.put(s, "t1", Catalog.moved_row("h1", 1, nil, nil))
    stale = %{"t1" => rec(s, "t1")}

    # lane H moves the topic and closes it after the catalog read its records
    move(s, "t1", "h2")
    :ok = HomeRec.close(s, "hub", "t1")
    v = rec(s, "t1").version
    assert v > stale["t1"].version

    # the write computed from the stale records conflicts, is recomputed from the records now, and keeps H's state
    :ok = Catalog.put_from(s, "t1", Catalog.moved_row("h2", 2, "one", nil), stale)
    assert %{version: v2, data: d} = rec(s, "t1")
    assert v2 == v + 1
    assert %{"home" => "h2", "from" => "h1", "open" => false, "slug" => "one", "row" => %{"window_epoch" => 2}} = d
    assert %{"owner" => "topic_node", "home" => "h2", "window_epoch" => 2} = Catalog.get(s, "t1")
  end

  test "backfill brings both older shapes to the one shape, once, and shadow agrees", %{store: s, core: core} do
    # t1: lane G's first shape (the data is the row); t2: lane H's first shape; t3..t5: entity rows, no record
    # (t3 and t5 moved rows, t4 a live row: the bulk of the hub)
    g_row = Catalog.moved_row("h1", 1, "one", "/w/one")
    h_data = %{"home" => "h2", "slug" => nil, "cwd" => nil}
    {:ok, _} = Store.want(s, "hub", "topic_home", "t1", owner: "node:t1", topic: "t1", data: g_row)
    {:ok, _} = Store.want(s, "hub", "topic_home", "t2", owner: "node:t2", topic: "t2", data: h_data)
    :ok = Catalog.put(s, "t3", Catalog.moved_row("h3", 0, nil, nil))
    :ok = Catalog.put(s, "t4", %{"owner" => "live", "window_epoch" => 0})
    :ok = Catalog.put(s, "t5", Catalog.moved_row("h5", 2, "five", "/w/five"))
    for t <- ~w(t1 t2), do: new(s, t)
    for t <- ~w(t3 t4 t5), do: {:ok, _} = Switch.set(s, "lili", "topic_home", t, "shadow")

    assert {:ok, ["t1", "t2", "t3", "t4", "t5"]} = Catalog.backfill(s)
    assert {:ok, []} = Catalog.backfill(s)

    for {t, h} <- [{"t1", "h1"}, {"t2", "h2"}, {"t3", "h3"}] do
      d = rec(s, t).data
      assert %{"home" => ^h, "row" => %{"home" => ^h, "owner" => "topic_node"}} = d
      assert d == Catalog.home_data(Catalog.home_row(d, core), d, core)
    end

    assert {"h1", "h1"} = homes(s, "t1", core)
    assert {"h2", "h2"} = homes(s, "t2", core)
    assert %{"owner" => "topic_node", "home" => "h1", "window_epoch" => 1, "cwd" => "/w/one"} = Catalog.get(s, "t1")

    # the backfilled shadow topics (live and moved rows) read their records as their entity rows
    assert %{"home" => ^core, "row" => %{"owner" => "live"}} = rec(s, "t4").data
    assert %{"owner" => "live", "window_epoch" => 0} = Catalog.get(s, "t4")
    assert %{"home" => "h3"} = Catalog.get(s, "t3")
    assert %{"home" => "h5", "slug" => "five", "moved_at" => _} = Catalog.get(s, "t5")

    assert %{"t3" => %{"home" => "h3"}, "t4" => %{"owner" => "live"}, "t5" => %{"home" => "h5"}} = Catalog.all(s)

    for t <- ~w(t3 t4 t5) do
      r = Shadow.report("topic_home", t)
      assert r.differ == 0 and r.same > 0, "#{t}: #{inspect(r)}"
    end
  end
end
