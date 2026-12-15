defmodule Polianka.TopicLink.OwnerTest do
  # architecture B5: Owner.lookup/route/moved, the one routing input
  use ExUnit.Case, async: false
  alias Polianka.EventStore
  alias Polianka.TopicLink.{Catalog, Hub, Owner}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    store = :"owner_store_#{System.unique_integer([:positive])}"

    start_supervised!(
      {EventStore, path: Path.join(dir, "o.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off},
      id: store
    )

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    hub = :"owner_hub_#{System.unique_integer([:positive])}"
    start_supervised!({Hub, name: hub, store: store}, id: hub)
    {:ok, store: store, hub: hub, opts: [enabled: true, store: store, hub: hub]}
  end

  defp hello(topic, extra \\ %{}),
    do:
      Map.merge(
        %{
          "proto" => 1,
          "mode" => "normal",
          "topic" => topic,
          "home" => "m1",
          "node_epoch" => 1,
          "window_epoch" => 1,
          "schema_version" => 1,
          "head_seq" => 0,
          "acked_seq" => 0,
          "release" => "r"
        },
        extra
      )

  test "flag off: every topic is live and nothing is read" do
    refute Owner.enabled?()
    assert %{kind: :live, link: :local} = Owner.lookup("t1", store: :no_such_store)
    assert {:live, _core} = Owner.route("t1", store: :no_such_store)
    assert :none = Owner.moved("a", "/x", store: :no_such_store)
  end

  test "flag on: no row and a live row are live", c do
    assert %{kind: :live} = Owner.lookup("t1", c.opts)
    :ok = Catalog.put(c.store, "t1", %{"owner" => "live", "window_epoch" => 0})
    assert {:live, _} = Owner.route("t1", c.opts)
  end

  test "a topic node with its link up routes to the hub", c do
    :ok = Catalog.put(c.store, "t1", Catalog.moved_row("m1", 1, "slug", "/work"))
    assert {:ok, [%{"t" => "welcome"} | _]} = Hub.register(c.hub, "t1", self(), hello("t1"))
    assert %{kind: :topic_node, link: :up, home: "m1"} = Owner.lookup("t1", c.opts)
    assert {:topic_node, hub} = Owner.route("t1", c.opts)
    assert hub == c.hub
  end

  test "a topic node that is not linked is an error naming its home, never another owner", c do
    :ok = Catalog.put(c.store, "t1", Catalog.moved_row("m1", 1, "slug", "/work"))
    assert %{kind: :topic_node, link: :down} = Owner.lookup("t1", c.opts)
    assert {:error, text} = Owner.route("t1", c.opts)
    assert text =~ "t1 lives on m1"
    assert text =~ "offline"
  end

  test "a link that went down says since when", c do
    :ok = Catalog.put(c.store, "t1", Catalog.moved_row("m1", 1, "slug", "/work"))
    conn = spawn(fn -> Process.sleep(:infinity) end)
    assert {:ok, _} = Hub.register(c.hub, "t1", conn, hello("t1"))
    Process.exit(conn, :kill)
    Polianka.TestWait.until(fn -> match?(%{up: false}, Hub.link(c.hub, "t1")) end)
    assert {:error, text} = Owner.route("t1", c.opts)
    assert text =~ "offline since 20"
  end

  test "a hub that is not running counts as an unreachable node", c do
    :ok = Catalog.put(c.store, "t1", Catalog.moved_row("m1", 1, "slug", "/work"))
    assert {:error, text} = Owner.route("t1", Keyword.put(c.opts, :hub, :no_such_hub))
    assert text =~ "lives on m1"
  end

  test "a store that fails is an error, not a fallback", c do
    assert {:error, text} = Owner.route("t1", enabled: true, store: :no_such_store, hub: c.hub)
    assert text =~ "owner lookup failed"
  end

  test "moved finds a node's topic by slug and folder; several matches are several", c do
    :ok = Catalog.put(c.store, "t1", Catalog.moved_row("m1", 1, "alpha", "/work"))
    :ok = Catalog.put(c.store, "t2", Catalog.moved_row("m1", 1, "beta", "/work"))
    :ok = Catalog.put(c.store, "t3", %{"owner" => "live", "window_epoch" => 0, "slug" => "gamma", "cwd" => "/work"})
    assert {:ok, %{"topic" => "t1", "home" => "m1"}} = Owner.moved("alpha", "/work", c.opts)
    assert :none = Owner.moved("alpha", "/other", c.opts)
    assert :none = Owner.moved("gamma", "/work", c.opts)
    assert {:several, [%{"topic" => "t1"}, %{"topic" => "t2"}]} = Owner.moved(nil, "/work", c.opts)
  end

  test "two node topics of one folder and name are several, never one of them guessed", c do
    :ok = Catalog.put(c.store, "t1", Catalog.moved_row("m1", 1, "alpha", "/work"))
    :ok = Catalog.put(c.store, "t2", Catalog.moved_row("m1", 1, "alpha", "/work"))
    assert {:several, [_, _]} = Owner.moved("alpha", "/work", c.opts)
    assert {:several, [_, _]} = Owner.moved("alpha", nil, c.opts)
  end

  test "the moved text names the home and the pjcode version" do
    assert Owner.moved_text(%{"home" => "m1"}) == "topic moved to m1, rerun pjcode (version #{Owner.pjcode_version()})"
  end
end
