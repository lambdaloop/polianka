defmodule Polianka.Records.NodeBackupTest do
  # lane rec-nbak: a topic's store backed up by the node that holds its file lock (`backup` on cli.sock), from the
  # hub (`Migrate.backup_topic/2`), and the backup a flip to new takes first
  use ExUnit.Case, async: false
  alias Polianka.EventStore
  alias Polianka.MachineNodeFx
  alias Polianka.Records.{Migrate, ReconcilerKit, Switch}

  @tid "nbak1"

  setup do
    dir = Path.join(System.tmp_dir!(), "nbak-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    node = MachineNodeFx.start(dir, @tid)
    for i <- 1..25, do: {:ok, _} = EventStore.append(node.store, @tid, [%{"type" => "a.x", "payload" => %{"i" => i}}])
    {:ok, dir: dir, node: node, db: Path.join([dir, @tid, "topic.db"])}
  end

  defp store_opts(path, name), do: [path: path, name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off]

  defp count(store) do
    {:ok, r} = EventStore.pool_read(store, "SELECT count(*) FROM events", [], 10_000)
    r |> List.flatten() |> hd()
  end

  defp ask(dir, req) do
    {:ok, s} = :gen_tcp.connect({:local, Path.join([dir, @tid, "cli.sock"])}, 0, [:binary, active: false], 2_000)
    :ok = :gen_tcp.send(s, JSON.encode!(req) <> "\n")
    bin = recv(s, "")
    :gen_tcp.close(s)
    JSON.decode!(bin)
  end

  defp recv(s, acc) do
    case :gen_tcp.recv(s, 0, 30_000) do
      {:ok, b} -> recv(s, acc <> b)
      {:error, :closed} -> acc
    end
  end

  # another OS process reading the file is refused while the node holds it
  defp outside_read(db) do
    case System.find_executable("python3") do
      nil ->
        :no_python

      py ->
        code = "import sqlite3,sys; c=sqlite3.connect(sys.argv[1], timeout=0.2); c.execute('select 1 from events')"
        {out, rc} = System.cmd(py, ["-c", code, db], stderr_to_stdout: true, env: [{"RELEASE_COOKIE", nil}])
        {rc, out}
    end
  end

  test "the node backs up its own store under its lock: a valid store with the same events", c do
    n = count(c.node.store)
    assert n == 25

    case outside_read(c.db) do
      :no_python -> :ok
      {rc, out} -> assert rc != 0 and out =~ "locked", out
    end

    assert %{"ok" => true, "path" => path, "events" => ^n, "bytes" => bytes} = ask(c.dir, %{"verb" => "backup"})
    assert bytes > 0
    assert Path.dirname(path) == Path.join([c.dir, @tid, "backups"])
    assert Path.basename(path) =~ ~r/^records-\d{8}T\d{6}\.\d{3}Z\.db$/
    assert File.stat!(Path.dirname(path)).mode |> Bitwise.band(0o777) == 0o700

    # the copy opens as a store of its own, with the same events
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    copy = :"nbak_copy_#{System.unique_integer([:positive])}"
    start_supervised!({EventStore, store_opts(path, copy)}, id: copy)
    :ok = EventStore.await_ready(copy, 30_000)
    assert count(copy) == n
    # the node kept its store meanwhile
    assert {:ok, _} = EventStore.append(c.node.store, @tid, [%{"type" => "a.x", "payload" => %{}}])
  end

  test "a dest outside the topic dir is refused, an existing one too", c do
    assert %{"ok" => false, "error" => e} = ask(c.dir, %{"verb" => "backup", "dest" => Path.join(c.dir, "x.db")})
    assert e =~ "dest_outside_topic_dir"
    up = Path.join([c.dir, @tid, "..", "y.db"])
    assert %{"ok" => false, "error" => e2} = ask(c.dir, %{"verb" => "backup", "dest" => up})
    assert e2 =~ "dest_outside_topic_dir"
    refute File.exists?(Path.join(c.dir, "x.db"))

    dest = Path.join([c.dir, @tid, "backups", "one.db"])
    assert %{"ok" => true, "path" => ^dest} = ask(c.dir, %{"verb" => "backup", "dest" => dest})
    assert %{"ok" => false, "error" => e3} = ask(c.dir, %{"verb" => "backup", "dest" => dest})
    assert e3 =~ "exists"
  end

  test "backup_topic asks the owning node; a node that does not answer is node_down", c do
    assert {:ok, path} = Migrate.backup_topic(@tid, topics_dir: c.dir)
    assert File.exists?(path) and String.starts_with?(path, Path.join([c.dir, @tid, "backups"]) <> "/")

    # a topic.db with no node, and a stale socket
    File.mkdir_p!(Path.join(c.dir, "nbak2"))
    File.write!(Path.join([c.dir, "nbak2", "topic.db"]), "")
    assert {:error, :node_down} = Migrate.backup_topic("nbak2", topics_dir: c.dir)
    File.write!(Path.join([c.dir, "nbak2", "cli.sock"]), "")
    assert {:error, :node_down} = Migrate.backup_topic("nbak2", topics_dir: c.dir)
    assert {:error, {:bad_topic, "../x"}} = Migrate.backup_topic("../x", topics_dir: c.dir)
  end

  test "a hub-hosted topic is backed up from the hub-held store", c do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    hub = :"nbak_hub_#{System.unique_integer([:positive])}"
    start_supervised!({EventStore, store_opts(Path.join(c.dir, "core.db"), hub)}, id: hub)
    :ok = EventStore.await_ready(hub, 30_000)
    {:ok, _} = EventStore.append(hub, "hubonly", [%{"type" => "a.x", "payload" => %{}}])
    bdir = Path.join(c.dir, "hub-backups")
    opts = [topics_dir: c.dir, backup_dir: bdir, topic_store: hub, catalog_store: hub, hub: :nbak_no_hub]

    assert {:ok, path} = Migrate.backup_topic("hubonly", opts)
    assert Path.dirname(path) == Path.join([bdir, "records", "hubonly"])
    assert File.exists?(path)

    # a topic the hub holds no event of, and one the catalog homes on a node whose link is down, are refused:
    # copying the hub store would "back up" nothing of them and let the flip go ahead
    assert {:error, {:unknown_topic, "nosuch"}} = Migrate.backup_topic("nosuch", opts)
    {:ok, _} = EventStore.append(hub, "away", [%{"type" => "a.x", "payload" => %{}}])

    assert :ok =
             EventStore.entity_put(hub, "topic_owner", "away", "hub:owners", %{
               "owner" => "topic_node",
               "home" => "elsewhere"
             })

    assert {:error, :node_not_local} = Migrate.backup_topic("away", opts)
    assert File.ls!(Path.join(bdir, "records")) == ["hubonly"]
  end

  describe "a hub-hosted backup" do
    setup c do
      # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
      hub = :"nbak_hub_#{System.unique_integer([:positive])}"
      start_supervised!({EventStore, store_opts(Path.join(c.dir, "core.db"), hub)}, id: hub)
      :ok = EventStore.await_ready(hub, 30_000)
      opts = [topics_dir: c.dir, backup_dir: Path.join(c.dir, "hub-backups"), topic_store: hub, catalog_store: hub]
      {:ok, hub: hub, opts: opts}
    end

    test "reads the catalog without writing it: an old-mode record is not handed back", c do
      {:ok, _} = EventStore.append(c.hub, "away2", [%{"type" => "a.x", "payload" => %{}}])
      row = Polianka.TopicLink.Catalog.moved_row("elsewhere", 1, nil, nil)
      fields = [owner: "node:away2", topic: "away2", data: row]
      assert {:ok, _} = Polianka.Records.Store.want(c.hub, "hub", "topic_home", "away2", fields)

      assert {:error, :node_not_local} = Migrate.backup_topic("away2", c.opts)
      assert EventStore.Reader.entity_get(c.hub, "topic_owner", "away2") == nil
      assert EventStore.Reader.entity_get(c.hub, "topic_owner_handback", "away2") == nil
    end

    test "an unreadable catalog is a catalog error, a broken topic store a store error", c do
      {:ok, _} = EventStore.append(c.hub, "hub2", [%{"type" => "a.x", "payload" => %{}}])

      assert {:error, {:catalog, msg}} =
               Migrate.backup_topic("hub2", Keyword.put(c.opts, :catalog_store, :nbak_no_catalog))

      assert msg =~ "unreadable"

      assert {:error, {:store, _}} =
               Migrate.backup_topic("hub2", Keyword.put(c.opts, :topic_store, :nbak_no_store))

      refute File.exists?(Path.join(c.dir, "hub-backups"))
    end

    test "a failed snapshot is a snapshot error, not a catalog one", c do
      {:ok, _} = EventStore.append(c.hub, "hub3", [%{"type" => "a.x", "payload" => %{}}])
      # a file where the backup dir should be: the snapshot cannot create its dest
      File.write!(Path.join(c.dir, "hub-backups"), "")
      assert {:error, {:snapshot, _}} = Migrate.backup_topic("hub3", c.opts)
    end
  end

  describe "a flip to new" do
    setup c do
      hub = ReconcilerKit.start_store(:event_store)
      {:ok, _} = Switch.set(hub, "hub", "presence", @tid, "shadow")
      clean = %{same: 40, differ: 0, explained: 1, first_ms: 0, last_diff_ms: nil, last_diffs: []}

      opts = [
        store: hub,
        monitors: %{rows: []},
        wait_ms: 2_000,
        poll_ms: 10,
        backfill: false,
        now_ms: 10 * 3_600_000,
        shadow: fn _, _ -> clean end,
        topics_dir: c.dir
      ]

      {:ok, hub: hub, fopts: opts}
    end

    test "takes a backup of the topic first", c do
      backups = Path.join([c.dir, @tid, "backups"])
      _ = Migrate.flip("presence", @tid, "new", c.fopts)
      assert [f] = File.ls!(backups)
      assert f =~ ~r/^records-.*\.db$/
      assert Switch.stored_mode(c.hub, "presence", @tid) == "new"
    end

    test "is refused when the backup fails, and writes nothing", c do
      {:ok, _} = Switch.set(c.hub, "hub", "presence", "nbak9", "shadow")

      assert {:error, {:backup_failed, :node_down}} =
               Migrate.flip("presence", "nbak9", "new", Keyword.put(c.fopts, :backup, fn _ -> {:error, :node_down} end))

      assert Switch.stored_mode(c.hub, "presence", "nbak9") == "shadow"

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          Migrate.cli_flip("presence", "nbak9", "new", Keyword.put(c.fopts, :backup, fn _ -> {:error, :node_down} end))
        end)

      assert out =~ "records-flip: no flip: the backup before new failed (:node_down); --no-backup to skip it"
    end

    test "backup: false skips it, and shadow or old never back up", c do
      fail = fn _ -> flunk("no backup expected") end
      _ = Migrate.flip("presence", @tid, "old", Keyword.put(c.fopts, :backup, fail))
      _ = Migrate.flip("presence", @tid, "shadow", Keyword.put(c.fopts, :backup, fail))
      _ = Migrate.flip("presence", @tid, "new", Keyword.put(c.fopts, :backup, false))
      assert Switch.stored_mode(c.hub, "presence", @tid) == "new"
      refute File.exists?(Path.join([c.dir, @tid, "backups"]))
    end
  end

  describe "scripts/records-flip.sh" do
    setup do
      dir = Path.join(System.tmp_dir!(), "nbak-rpc-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      rpc = Path.join(dir, "rpc.sh")
      File.write!(rpc, "#!/usr/bin/env bash\nprintf '%s\\n' \"$1\" >> \"$(dirname \"$0\")/calls\"\necho \"$RPC_OUT\"\n")
      File.chmod!(rpc, 0o755)
      on_exit(fn -> File.rm_rf!(dir) end)
      {:ok, rpc: rpc, calls: Path.join(dir, "calls")}
    end

    defp script(c, args, out \\ "") do
      System.cmd("bash", ["scripts/records-flip.sh" | args],
        env: [{"RECORDS_RPC", c.rpc}, {"RPC_OUT", out}],
        stderr_to_stdout: true
      )
    end

    test "usage lists --backup and --no-backup", c do
      {out, 2} = script(c, ["-h"])
      assert out =~ "scripts/records-flip.sh --backup TOPIC"
      assert out =~ "--no-backup"
      assert out =~ "Machine kinds"
    end

    test "--backup and a flip to new go through the checked rpc", c do
      assert {_, 0} = script(c, ["--backup", "t1"], "records-flip: backup /x/records-1.db")
      assert {_, 1} = script(c, ["--backup", "t1"], "records-flip: no backup: :node_down")
      assert {out, 1} = script(c, ["presence", "t1", "new"], "records-flip: no flip: the backup before new failed")
      assert out =~ "the backup before new failed"
      assert {_, 0} = script(c, ["presence", "t1", "new", "--no-backup"], "{:ok, %{}}")

      assert File.read!(c.calls) |> String.split("\n", trim: true) == [
               ~s|Polianka.Records.Migrate.cli_backup("t1")|,
               ~s|Polianka.Records.Migrate.cli_backup("t1")|,
               ~s|Polianka.Records.Migrate.cli_flip("presence", "t1", "new", backup: true)|,
               ~s|Polianka.Records.Migrate.cli_flip("presence", "t1", "new", backup: false)|
             ]
    end
  end
end
