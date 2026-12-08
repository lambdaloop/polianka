defmodule Polianka.TopicNode.BootTest do
  # B3a: what a topic node checks and prepares before it starts any process
  use ExUnit.Case, async: false
  alias Exqlite.Sqlite3
  alias Polianka.EventStore.Sql
  alias Polianka.Flags
  alias Polianka.Topic.Store
  alias Polianka.TopicNode
  alias Polianka.TopicNode.{Boot, Paths}

  # local disk, short path: ExUnit's tmp_dir sits in the repo (NFS here), which a topic node refuses
  setup do
    dir = Path.join(System.tmp_dir!(), "pe-tn-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, tmp_dir: dir}
  end

  @mounts "/dev/sda1 / ext4 rw 0 0\nsrv:/export /groups nfs4 rw 0 0\n/dev/nvme0 /groups/local ext4 rw 0 0\n/dev/x /mnt/my\\040disk nfs rw 0 0\n"

  defp cfg(dir, id, extra \\ []), do: Boot.config([id: id, topics_dir: dir, halt: false] ++ extra)

  defp topic_db(dir, id, schema) do
    p = Paths.layout(dir, id)
    File.mkdir_p!(p.dir)
    {:ok, db} = Sqlite3.open(p.topic_db)
    Enum.each(Sql.schema(), &Sql.exec!(db, &1))
    Sql.exec!(db, "INSERT INTO meta (k, v) VALUES ('schema_version', '#{schema}')")
    Sqlite3.close(db)
    p
  end

  describe "Paths" do
    test "layout names every file of the topic under its directory" do
      p = Paths.layout("/data/topics", "t1")
      assert p.dir == "/data/topics/t1"
      assert p.topic_db == "/data/topics/t1/topic.db"
      assert p.cli_sock == "/data/topics/t1/cli.sock"
      assert p.lock == "/data/topics/t1/node.lock"
      assert p.release == "/data/topics/t1/release"
    end

    test "topic ids must be safe directory names" do
      assert Paths.valid_id?("t_01M7XDFDD2KVA2AVE6Y65G7JGF")
      refute Paths.valid_id?("../x")
      refute Paths.valid_id?(".hidden")
      refute Paths.valid_id?("a/b")
      refute Paths.valid_id?("")
      refute Paths.valid_id?(nil)
    end

    test "the longest mount point decides whether a path is on a network file system" do
      assert {:error, {:remote_fs, "nfs4", "/groups"}} = Paths.check_local_disk("/groups/karashchuk/x", @mounts)
      assert :ok = Paths.check_local_disk("/groups/local/topics", @mounts)
      assert :ok = Paths.check_local_disk("/home/me", @mounts)
      assert {:error, {:remote_fs, "nfs", "/mnt/my disk"}} = Paths.check_local_disk("/mnt/my disk/t", @mounts)
    end

    test "a cli.sock path over the unix socket limit is refused" do
      assert Paths.sock_ok?("/tmp/short/cli.sock")
      refute Paths.sock_ok?("/" <> String.duplicate("a", 110) <> "/cli.sock")
    end
  end

  describe "preflight" do
    test "a fresh topic passes", %{tmp_dir: dir} do
      assert :ok = Boot.preflight(cfg(dir, "t1", mounts: @mounts |> String.replace("/groups", "/nowhere")))
    end

    test "a bad id, a remote disk and a too long socket path are refused", %{tmp_dir: dir} do
      assert {:error, {:bad_topic_id, "../x"}} = Boot.preflight(cfg(dir, "../x"))
      assert {:error, {:remote_fs, "nfs4", _}} = Boot.preflight(cfg("/groups/x", "t1", mounts: @mounts))
      long = Path.join(dir, String.duplicate("d", 120))
      assert {:error, {:sock_path_too_long, _}} = Boot.preflight(cfg(long, "t1"))
    end

    test "a topic.db written by a newer schema is refused, an equal or older one is not", %{tmp_dir: dir} do
      topic_db(dir, "new", Store.schema_version() + 1)
      topic_db(dir, "same", Store.schema_version())
      assert {:error, {:schema_newer, v, mine}} = Boot.preflight(cfg(dir, "new"))
      assert v == Store.schema_version() + 1 and mine == Store.schema_version()
      assert :ok = Boot.preflight(cfg(dir, "same"))
    end

    test "the refusal tells the user to update", %{tmp_dir: dir} do
      topic_db(dir, "new", 99)
      assert {:error, reason} = Boot.preflight(cfg(dir, "new"))
      assert Boot.message(reason) =~ "update: rerun pjcode"
      assert {:error, ^reason} = Boot.refuse(cfg(dir, "new"), reason)
    end
  end

  describe "prepare" do
    test "normal mode creates the 0700 directory, opens topic.db and records the meta", %{tmp_dir: dir} do
      id = "tb#{System.unique_integer([:positive])}"
      on_exit(fn -> Store.close_file(id) && :persistent_term.erase({Flags, :strict_no_autostart}) end)

      assert :ok = Boot.prepare(cfg(dir, id))
      p = Paths.layout(dir, id)
      assert File.stat!(p.dir).mode |> Bitwise.band(0o777) == 0o700
      assert File.regular?(p.topic_db)
      assert Store.file?(id)
      assert Boot.stored_schema(p.topic_db) == Store.schema_version()
      assert Flags.on?(id, :strict_no_autostart)
      refute Flags.on?("some-other-topic", :strict_no_autostart)
    end

    test "smoke mode creates nothing", %{tmp_dir: dir} do
      assert :ok = Boot.prepare(cfg(dir, "ts", mode: :smoke))
      refute File.exists?(Paths.layout(dir, "ts").dir)
    end

    test "starting the node on a newer topic.db returns the refusal and starts nothing", %{tmp_dir: dir} do
      topic_db(dir, "tn", Store.schema_version() + 1)
      assert {:error, {:schema_newer, _, _}} = TopicNode.start_link(id: "tn", topics_dir: dir, halt: false)
      refute Process.whereis(TopicNode)
    end
  end

  test "a node with a hub url gets a valid hub link child spec", %{tmp_dir: dir} do
    # the link entry once skipped the {name, spec} wrapper, so the bare options became the child and boot crashed
    cfg = [id: "tl", topics_dir: dir, hub_url: "ws://127.0.0.1:1/ws/topic", hub_token: "t"]
    assert {:ok, {_, specs}} = TopicNode.init(cfg)

    assert %{id: Polianka.TopicNode.Link, start: {Polianka.TopicNode.Link, :start_link, [opts]}} =
             Enum.find(specs, &(&1.id == Polianka.TopicNode.Link))

    assert opts[:topic] == "tl"
    assert opts[:window_epoch] == 0
  end

  test "a node runs a session start guard before its runtime and hands it to the runtime", %{tmp_dir: dir} do
    # records lane A: a topic node runs no Machine.Agent, so its launches once skipped the guard (old retries)
    assert {:ok, {_, specs}} = TopicNode.init(id: "tg", topics_dir: dir)
    ids = Enum.map(specs, & &1.id)
    g = Enum.find_index(specs, &match?(%{start: {Polianka.Machine.Daemon, _, [[name: Polianka.TopicNode.Daemon]]}}, &1))
    rt = Enum.find_index(ids, &(&1 == Polianka.Edge.Runtime))
    assert g && rt && g < rt
    %{start: {_, _, [o]}} = Enum.at(specs, rt)
    assert o[:daemon] == Polianka.TopicNode.Daemon
  end

  test "a node with a hub url points its records users at its own topic store", %{tmp_dir: dir} do
    # Records.Link once read Polianka.EventStore, which a topic node does not run: it crashed every tick and the
    # rest_for_one restarts took the whole node (runtime included) down every 8 s
    cfg = [id: "tl", topics_dir: dir, hub_url: "ws://127.0.0.1:1/ws/topic", hub_token: "t"]
    assert {:ok, {_, specs}} = TopicNode.init(cfg)
    store = Polianka.Topic.Stores.via("tl")

    %{start: {_, _, [rl]}} = Enum.find(specs, &(&1.id == Polianka.Records.Link))
    assert rl[:store] == store
    %{start: {_, _, [link]}} = Enum.find(specs, &(&1.id == Polianka.TopicNode.Link))
    assert link[:records_store] == store
    %{start: {_, _, [cli]}} = Enum.find(specs, &(&1.id == Polianka.TopicNode.CliSocket))
    assert cli[:records_store] == store
  end

  test "a migrated node says the window epoch of its export in hello", %{tmp_dir: dir} do
    # the hub nacks stale_owner when the hello epoch is below the catalog row's, so a moved topic never linked
    File.mkdir_p!(Path.join(dir, "tl"))
    File.write!(Path.join([dir, "tl", "export.json"]), ~s({"epoch":2,"topics":[]}))
    cfg = [id: "tl", topics_dir: dir, hub_url: "ws://127.0.0.1:1/ws/topic", hub_token: "t"]
    assert {:ok, {_, specs}} = TopicNode.init(cfg)
    %{start: {_, _, [opts]}} = Enum.find(specs, &(&1.id == Polianka.TopicNode.Link))
    assert opts[:window_epoch] == 2
  end

  test "a node runs the machine services its tools need, the broker keeping requests in the topic dir",
       %{tmp_dir: dir} do
    # without them hub_run_approved said "broker not running on this edge" and spawn into a worktree crashed
    cfg = [id: "tm", topics_dir: dir]
    kids = TopicNode.machine_children(cfg)
    assert Enum.map(kids, &elem(&1, 0)) == [Polianka.Worktrees, Polianka.BuildSlots, Polianka.Broker]
    {Polianka.Broker, {Polianka.Broker, opts}} = List.last(kids)
    assert opts[:data_dir] == Path.join(dir, "tm")
  end
end
