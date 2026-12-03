defmodule Polianka.TopicLink.CatalogTest do
  # architecture B4 (S3): the owner of a topic and what a hello means for it
  use ExUnit.Case, async: false
  alias Polianka.EventStore
  alias Polianka.TopicLink.Catalog

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"catalog_store_#{System.unique_integer([:positive])}"

    start_supervised!(
      {EventStore, path: Path.join(dir, "hub.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off},
      id: name
    )

    {:ok, store: name}
  end

  defp hello(extra \\ %{}),
    do:
      Map.merge(
        %{"mode" => "normal", "home" => "h1", "window_epoch" => 1, "node_epoch" => 5, "head_seq" => 10},
        extra
      )

  test "no row means the live node owns the topic", %{store: s} do
    assert %{"owner" => "live"} = Catalog.get(s, "c1")
    assert Catalog.all(s) == %{}
  end

  test "a hello with a higher window epoch and at least the hub's events takes the topic", %{store: s} do
    assert :accept = Catalog.reconcile(s, "c1", hello(), 10)
    assert %{"owner" => "topic_node", "home" => "h1", "window_epoch" => 1} = Catalog.get(s, "c1")
    assert %{"c1" => _} = Catalog.all(s)
  end

  test "a hello with fewer events than the hub is the stale side", %{store: s} do
    assert {:nack, "stale_owner", _} = Catalog.reconcile(s, "c1", hello(), 11)
    assert %{"owner" => "live"} = Catalog.get(s, "c1")
  end

  test "a topic still owned by the live node refuses a smoke hello and an old window epoch", %{store: s} do
    assert {:nack, "not_home", _} = Catalog.reconcile(s, "c1", hello(%{"mode" => "smoke"}), 0)
    assert {:nack, "not_home", _} = Catalog.reconcile(s, "c1", hello(%{"window_epoch" => 0}), 0)
  end

  test "once moved: same home accepted, other home not_home, older window epoch stale_owner", %{store: s} do
    :ok = Catalog.put(s, "c1", %{"owner" => "topic_node", "home" => "h1", "window_epoch" => 2})
    assert :accept = Catalog.reconcile(s, "c1", hello(%{"window_epoch" => 2}), 10)
    assert {:nack, "not_home", text} = Catalog.reconcile(s, "c1", hello(%{"home" => "h2", "window_epoch" => 2}), 10)
    assert text =~ "h1"
    assert {:nack, "stale_owner", _} = Catalog.reconcile(s, "c1", hello(%{"window_epoch" => 1}), 10)
  end
end
