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
    assert {:nack, "not_home", _} = Catalog.reconcile(s, "c1", hello(%{"window_epoch" => 0}), 5)
  end

  test "a topic the hub has never seen is taken by the first normal hello (created on a node)", %{store: s} do
    assert :accept = Catalog.reconcile(s, "n1", hello(%{"window_epoch" => 0, "head_seq" => 2}), 0)
    assert %{"owner" => "topic_node", "home" => "h1"} = Catalog.get(s, "n1")
    assert :accept = Catalog.reconcile(s, "n1", hello(%{"window_epoch" => 0}), 2)
    assert {:nack, "not_home", _} = Catalog.reconcile(s, "n1", hello(%{"home" => "h2", "window_epoch" => 0}), 2)
  end

  test "an unseen topic is not taken by a smoke hello and a topic with an owner row keeps its owner", %{store: s} do
    assert {:nack, "not_home", _} = Catalog.reconcile(s, "n2", hello(%{"mode" => "smoke", "window_epoch" => 0}), 0)
    assert %{"owner" => "live"} = Catalog.get(s, "n2")
    :ok = Catalog.put(s, "n3", %{"owner" => "live", "window_epoch" => 3})
    assert {:nack, "not_home", _} = Catalog.reconcile(s, "n3", hello(%{"window_epoch" => 0}), 0)
  end

  test "once moved: same home accepted, other home not_home, older window epoch stale_owner", %{store: s} do
    :ok = Catalog.put(s, "c1", %{"owner" => "topic_node", "home" => "h1", "window_epoch" => 2})
    assert :accept = Catalog.reconcile(s, "c1", hello(%{"window_epoch" => 2}), 10)
    assert {:nack, "not_home", text} = Catalog.reconcile(s, "c1", hello(%{"home" => "h2", "window_epoch" => 2}), 10)
    assert text =~ "h1"
    assert {:nack, "stale_owner", _} = Catalog.reconcile(s, "c1", hello(%{"window_epoch" => 1}), 10)
  end

  describe "records (switch kind topic_home)" do
    alias Polianka.Records.{Shadow, Store, Switch}

    setup %{store: s} do
      Shadow.reset("topic_home", "c1")
      on_exit(fn -> Polianka.Config.put_test(:records_rollback, false) end)
      {:ok, flip: fn mode -> {:ok, _} = Switch.set(s, "hub", "topic_home", "c1", mode) end}
    end

    defp row(home), do: Catalog.moved_row(home, 1, nil, nil) |> Map.put("moved_at", 1)
    defp rec(s, t), do: Store.get(s, "topic_home", t, "wanted")

    test "old mode writes entity rows only", %{store: s} do
      :ok = Catalog.put(s, "c1", row("h1"))
      assert rec(s, "c1") == nil
      assert Catalog.version(s) == 0
      assert %{"home" => "h1"} = Catalog.get(s, "c1")
    end

    test "shadow writes both, reads the entity, logs a record that differs", %{store: s, flip: flip} do
      flip.("shadow")
      :ok = Catalog.put(s, "c1", row("h1"))
      assert %{data: %{"home" => "h1"}, owner: "node:c1", writer: "hub", version: 1} = rec(s, "c1")

      # an unchanged put writes no new record version
      :ok = Catalog.put(s, "c1", row("h1"))
      assert rec(s, "c1").version == 1

      assert %{"home" => "h1"} = Catalog.get(s, "c1")
      assert %{same: 1, differ: 0} = Shadow.report("topic_home", "c1")

      {:ok, _} = Store.want(s, "hub", "topic_home", "c1", data: row("h2"))
      assert %{"home" => "h1"} = Catalog.get(s, "c1")
      assert %{"c1" => %{"home" => "h1"}} = Catalog.all(s)
      assert %{differ: 2} = Shadow.report("topic_home", "c1")
    end

    test "new reads and writes the record only, rollback hands the record back to the entity", %{store: s, flip: flip} do
      :ok = Catalog.put(s, "c1", row("h1"))
      flip.("new")
      # no record yet: the entity row
      assert %{"home" => "h1"} = Catalog.get!(s, "c1")

      {:ok, _} = Store.want(s, "hub", "topic_home", "c1", owner: "node:c1", topic: "c1", data: row("h2"))
      assert %{"home" => "h2"} = Catalog.get(s, "c1")
      assert %{"c1" => %{"home" => "h2"}} = Catalog.all!(s)

      :ok = Catalog.put_many(s, %{"c1" => row("h3"), "c2" => row("h9")})
      assert %{data: %{"home" => "h3"}} = rec(s, "c1")
      # the entity row of a new-mode topic is not written; c2 is old: no record, an entity row
      assert %{"home" => "h1"} = Polianka.EventStore.Reader.entity_get(s, "topic_owner", "c1")
      assert rec(s, "c2") == nil
      assert %{"c1" => %{"home" => "h3"}, "c2" => %{"home" => "h9"}} = Catalog.all(s)

      # the rollback flag: the newest pick (the record) is handed back to the entity row, once
      Polianka.Config.put_test(:records_rollback, true)
      assert Catalog.mode(s, "c1") == "old"
      assert %{"c1" => %{"home" => "h3"}} = Catalog.all(s)
      assert %{"home" => "h3"} = Polianka.EventStore.Reader.entity_get(s, "topic_owner", "c1")
      assert %{"home" => "h3"} = Catalog.get(s, "c1")

      # old mode from here: its writes stay entity rows, a later rollback-off does not undo them
      :ok = Catalog.put(s, "c1", row("h4"))
      assert %{data: %{"home" => "h3"}} = rec(s, "c1")
      assert %{"home" => "h4"} = Catalog.get(s, "c1")
      Polianka.Config.put_test(:records_rollback, false)
      assert %{"home" => "h4"} = Catalog.get(s, "c1")
      assert %{data: %{"home" => "h4"}} = rec(s, "c1")
    end

    test "a switch set back to old hands open records back, old picks win going back to new",
         %{store: s, flip: flip} do
      flip.("new")
      # a record-only topic: what new mode wrote
      :ok = Catalog.put(s, "c1", row("h5"))
      assert Polianka.EventStore.Reader.entity_get(s, "topic_owner", "c1") == nil
      assert :accept = Catalog.reconcile(s, "c1", hello(%{"home" => "h5", "window_epoch" => 1}), 0)

      flip.("old")
      assert %{"c1" => %{"home" => "h5"}} = Catalog.all(s)
      assert %{"home" => "h5"} = Polianka.EventStore.Reader.entity_get(s, "topic_owner", "c1")
      assert {:nack, "not_home", _} = Catalog.reconcile(s, "c1", hello(%{"home" => "h6", "window_epoch" => 1}), 0)

      :ok = Catalog.put(s, "c1", row("h6"))
      assert %{"home" => "h6"} = Catalog.get(s, "c1")

      flip.("new")
      assert %{"home" => "h6"} = Catalog.get(s, "c1")
      assert %{data: %{"home" => "h6"}} = rec(s, "c1")
      assert %{"c1" => %{"home" => "h6"}} = Catalog.all(s)
    end

    test "a topic with only a record shows in all/1 in new mode", %{store: s, flip: flip} do
      flip.("new")
      {:ok, _} = Store.want(s, "hub", "topic_home", "c1", owner: "node:c1", topic: "c1", data: row("h5"))
      assert %{"c1" => %{"home" => "h5"}} = Catalog.all(s)
    end

    test "backfill writes missing records once, version and since give a cursor", %{store: s, flip: flip} do
      :ok = Catalog.put_many(s, %{"c1" => row("h1"), "c2" => row("h2")})
      flip.("shadow")
      assert {:ok, ["c1"]} = Catalog.backfill(s)
      assert {:ok, []} = Catalog.backfill(s)

      v = Catalog.version(s)
      assert v > 0
      assert {%{"c1" => %{"home" => "h1"}}, ^v} = Catalog.since(s, 0)
      assert {rows, ^v} = Catalog.since(s, v)
      assert rows == %{}

      :ok = Catalog.put(s, "c1", row("h7"))
      assert {%{"c1" => %{"home" => "h7"}}, v2} = Catalog.since(s, v)
      assert v2 > v and Catalog.version(s) == v2
    end
  end
end
