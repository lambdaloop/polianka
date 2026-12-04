defmodule Polianka.Migrate.ExportTest do
  # phase 5 on a fixture hub: staged, verified, placed only when every topic passed; reruns are safe
  use ExUnit.Case, async: false

  alias Polianka.EventStore.Reader
  alias Polianka.Migrate.{Export, FakeLive}
  alias Polianka.TopicLink.Inbox
  alias Polianka.TopicNode.HubSessions

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-ex-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    {spec, store} = FakeLive.store(dir)
    start_supervised!(spec)
    %{runtime_db: rt} = FakeLive.hub_fixture(dir, store)
    FakeLive.start(%{"a" => [], "b" => []}, runtime_db: rt)

    on_exit(fn ->
      FakeLive.stop()
      File.rm_rf(dir)
    end)

    o = %{
      store: store,
      live: FakeLive,
      epoch: 5,
      data_dir: Path.join(dir, "data"),
      topics_dir: Path.join(dir, "topics"),
      blobs_dir: Path.join(dir, "blobs"),
      work_dir: Path.join(dir, "work"),
      budget_ms: 60_000,
      parallel: 2
    }

    %{o: o, store: store, dir: dir}
  end

  test "every topic is exported, verified and placed; staging is gone", %{o: o} do
    assert {:ok, %{"a" => a, "b" => b}} = Export.run(o, ["a", "b"])
    assert a["events"] == 3 and b["events"] == 2
    assert %{"runtime" => %{sessions: 2}} = a
    assert Export.ours?(Path.join(o.topics_dir, "a"), 5)
    refute Export.ours?(Path.join(o.topics_dir, "a"), 6)
    for f <- ~w(topic.db runtime.db pending_cmds.json), do: assert(File.regular?(Path.join([o.topics_dir, "a", f])))
    refute File.exists?(Path.join(o.work_dir, "stage"))
    assert File.regular?(Path.join(o.work_dir, "core.snapshot.db"))
  end

  test "the topic's sessions' state rows go with it, so its node keeps the hub-era jcode sessions", %{o: o} do
    rows =
      for {sid, jsid} <- [{"m1", "session_m1"}, {"w1", "session_w1"}, {"m2", "session_m2"}] do
        %{
          key: "/hub/home/polianka-session.#{sid}.json",
          v: 1,
          body: JSON.encode!(%{"id" => sid, "jsid" => jsid}),
          updated_ms: 1
        }
      end

    File.mkdir_p!(o.data_dir)
    {:ok, 3} = HubSessions.seed(rows, o.data_dir)

    assert {:ok, %{"a" => a, "b" => b}} = Export.run(o, ["a", "b"])
    assert a["runtime"].session_state == 2 and b["runtime"].session_state == 1

    {:ok, got} =
      HubSessions.rows(Path.join([o.topics_dir, "a", "edge_state.db"]), ["m1", "w1", "m2"])

    assert got |> Enum.map(&JSON.decode!(&1.body)["jsid"]) |> Enum.sort() == ["session_m1", "session_w1"]
  end

  test "a rerun adds no second copy of a pending command", %{o: o, store: store} do
    assert {:ok, _} = Export.run(o, ["a", "b"])
    assert {:ok, _} = Export.run(o, ["a", "b"])
    assert [%{"id" => "c-pending-a"}] = Inbox.pending(store, "a")
    assert [%{"id" => "c-pending-b"}] = Inbox.pending(store, "b")
  end

  test "cleanup supersedes the re-enqueued commands and removes the dirs", %{o: o, store: store} do
    assert {:ok, _} = Export.run(o, ["a", "b"])
    assert :ok = Export.cleanup(o, ["a", "b"])
    assert Inbox.pending(store, "a") == []
    assert %{"status" => "superseded"} = Inbox.status(store, "a", "c-pending-a")
    refute File.exists?(Path.join(o.topics_dir, "a"))
  end

  test "a directory that is not this export's is never touched", %{o: o} do
    File.mkdir_p!(Path.join(o.topics_dir, "a"))
    File.write!(Path.join([o.topics_dir, "a", "precious"]), "x")
    assert {:error, {:topic_dir_exists, _}} = Export.run(o, ["a", "b"])
    assert File.read!(Path.join([o.topics_dir, "a", "precious"])) == "x"
    refute File.exists?(Path.join(o.topics_dir, "b"))
    assert :ok = Export.cleanup(o, ["a", "b"])
    assert File.exists?(Path.join([o.topics_dir, "a", "precious"]))
  end

  test "the hub store is only read", %{o: o, store: store} do
    before = {Reader.last_seq(store, "a"), Reader.last_seq(store, "b")}
    assert {:ok, _} = Export.run(o, ["a", "b"])
    assert {Reader.last_seq(store, "a"), Reader.last_seq(store, "b")} == before
  end
end
