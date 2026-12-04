defmodule Polianka.Migrate.PreflightTest do
  use ExUnit.Case, async: false

  alias Polianka.Migrate.{FakeLive, Preflight}
  alias Polianka.TopicLink.Catalog

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-pf-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    {spec, store} = FakeLive.store(dir)
    start_supervised!(spec)
    FakeLive.flag(["a", "b"])

    on_exit(fn ->
      FakeLive.unflag()
      FakeLive.stop()
      File.rm_rf(dir)
    end)

    FakeLive.start(%{"a" => [sessions: [%{"id" => "s1", "status" => "stopped"}]], "b" => []})
    opts = FakeLive.preflight_opts(dir) ++ [live: FakeLive, store: store]
    %{opts: opts, dir: dir, store: store}
  end

  defp failing(res), do: for(%{ok?: false} = i <- res.items, do: {i.scope, i.check})

  test "a clean setup passes and changes nothing", %{opts: opts} do
    res = Preflight.run(opts)
    assert res.ok?, inspect(Preflight.lines(res))
    assert res.topics == ["a", "b"]
    assert Preflight.lines(res) == []
    assert FakeLive.calls() == []
  end

  describe "what a smoke boot and a node need" do
    test "a launcher that is not executable blocks", %{opts: opts, dir: dir} do
      File.chmod!(opts[:node_bin], 0o644)
      assert [{"all", "node launcher"}] = failing(Preflight.run(opts))
      assert [{"all", "node launcher"}] = failing(Preflight.run(Keyword.put(opts, :node_bin, Path.join(dir, "nope"))))
      assert [{"all", "node launcher"}] = failing(Preflight.run(Keyword.delete(opts, :node_bin)))
    end

    test "a missing tool blocks and is named", %{opts: opts} do
      opts = Keyword.put(opts, :find_fun, fn name -> if name == "jq", do: nil, else: "/usr/bin/" <> name end)
      res = Preflight.run(opts)
      assert [{"all", "node tools"}] = failing(res)
      assert Enum.any?(Preflight.lines(res), &(&1 =~ "jq"))
    end

    test "no node.env, a wrong machine name or a missing jcode home block", %{opts: opts, dir: dir} do
      env = Path.join([dir, "topics", "node.env"])
      good = File.read!(env)

      File.rm!(env)
      assert {"all", "node environment"} in failing(Preflight.run(opts))

      File.write!(env, String.replace(good, "NODE_HOST=testhost", "NODE_HOST=other"))
      res = Preflight.run(opts)
      assert [{"all", "node environment"}] = failing(res)
      assert Enum.any?(Preflight.lines(res), &(&1 =~ "the catalog will say testhost"))

      File.write!(env, String.replace(good, "jhome", "no-such-home"))
      assert [{"all", "node environment"}] = failing(Preflight.run(opts))
    end

    test "a hub link that is off, not running or without a valid token blocks", %{opts: opts} do
      off = Keyword.put(opts, :hub_fun, fn -> %{enabled: false, hub: false} end)
      res = Preflight.run(off)
      assert [{"all", "hub link"}] = failing(res)
      assert Enum.any?(Preflight.lines(res), &(&1 =~ "topic_link_enabled is off"))
      assert Enum.any?(Preflight.lines(res), &(&1 =~ "TopicLink.Hub is not running"))

      assert [{"all", "hub link"}] = failing(Preflight.run(Keyword.put(opts, :token_ok_fun, fn _, _ -> :error end)))
    end
  end

  test "open cluster jobs are listed as a note, they do not block and nothing kills them", %{opts: opts} do
    jobs = fn
      "a" -> ["77 (req1)"]
      _ -> []
    end

    res = Preflight.run(Keyword.put(opts, :jobs_fun, jobs))
    assert res.ok?
    assert Preflight.lines(res) == []
    assert [note] = Preflight.notes(res)
    assert note =~ "a: open cluster jobs: still running, the window does not touch them: 77 (req1)"
    assert FakeLive.calls() == []
  end

  test "a busy child process is listed against its topic and nothing is stopped", %{opts: opts} do
    FakeLive.update(&put_in(&1, [:topics, "a", :runs], ["/run/a"]))
    opts = Keyword.put(opts, :procs_fun, fn "/run/a" -> [{"4242", "sleep 1000"}] end)
    res = Preflight.run(opts)
    refute res.ok?
    assert [{"a", "child processes"}] = failing(res)
    assert Enum.any?(Preflight.lines(res), &(&1 =~ "4242 sleep 1000"))
    assert FakeLive.calls() == []
  end

  test "a session still starting blocks", %{opts: opts} do
    FakeLive.update(&put_in(&1, [:topics, "b", :sessions], [%{"id" => "s9", "status" => "starting"}]))
    assert [{"b", "sessions starting"}] = failing(Preflight.run(opts))
  end

  test "a fresh presence file of a live pid blocks, --ignore-tuis downgrades only that", %{opts: opts, dir: dir} do
    file = Path.join([dir, "presence", "k1", "host.#{System.pid()}"])
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "")
    assert [{"all", "open TUI"}] = failing(Preflight.run(opts))
    assert Preflight.run(Keyword.put(opts, :ignore_tuis, true)).ok?

    FakeLive.update(&%{&1 | attached: MapSet.new(["a"])})
    assert [{"a", "lease"}, {"all", "open TUI"}] = Enum.sort(failing(Preflight.run(opts)))
    res = Preflight.run(Keyword.put(opts, :ignore_tuis, true))
    assert res.ok?

    # a hard failure still fails under --ignore-tuis
    opts2 = opts |> Keyword.put(:ignore_tuis, true) |> Keyword.put(:pjcode, Path.join(dir, "missing"))
    assert [{"all", "pjcode version"}] = failing(Preflight.run(opts2))
  end

  test "an old pjcode, a missing backup, a full disk and an unpinned release each fail", %{opts: opts, dir: dir} do
    old = Path.join(dir, "pj-old")
    File.write!(old, "#!/bin/sh\necho pjcode 1\n")
    File.chmod!(old, 0o755)
    assert [{"all", "pjcode version"}] = failing(Preflight.run(Keyword.put(opts, :pjcode, old)))

    File.write!(Path.join(opts[:data_dir], "core.db"), String.duplicate("x", 1000))
    assert [{"all", "disk space"}] = failing(Preflight.run(Keyword.put(opts, :free_fun, fn _ -> 1 end)))

    blocked = Path.join(dir, "not-a-release")
    File.write!(blocked, "a file where a release directory should be")
    assert [{"all", "release pinned"}] = failing(Preflight.run(Keyword.put(opts, :release_dir, blocked)))

    File.rm_rf!(Path.join(dir, "bk"))
    assert [{"all", "core.db backup"}] = failing(Preflight.run(opts))
  end

  test "the preflight takes the release pin itself and keeps it for the life of the process", %{opts: opts, dir: dir} do
    fresh = Path.join(dir, "fresh-release")
    refute File.exists?(Path.join(fresh, ".in-use"))
    assert Preflight.run(Keyword.put(opts, :release_dir, fresh)).ok?
    assert File.exists?(Path.join(fresh, ".in-use"))
    # held now: nobody can take it exclusively (the janitor skips this release)
    assert Polianka.TopicNode.Flock.held?(Path.join(fresh, ".in-use"))
    # a second run in the same process reuses the pin
    assert Preflight.run(Keyword.put(opts, :release_dir, fresh)).ok?
  end

  test "the topic must be on the same filesystem as the data dir", %{opts: opts} do
    # /dev/shm is a different filesystem from the tmp dir on the test hosts; elsewhere the check passes, test moot
    other = "/dev/shm/pe-pf-#{System.unique_integer([:positive])}"

    if File.dir?("/dev/shm") and File.stat!("/dev/shm").minor_device != File.stat!(opts[:data_dir]).minor_device do
      assert {"all", "same filesystem"} in failing(Preflight.run(Keyword.put(opts, :topics_dir, other)))
    end
  end

  test "a window that already ran blocks a second one", %{opts: opts, store: store} do
    :ok = Catalog.window_put(store, %{"state" => "done", "epoch" => 1})
    assert [{"all", "window"}] = failing(Preflight.run(opts))
    :ok = Catalog.window_put(store, %{"state" => "rolled_back", "epoch" => 1})
    assert Preflight.run(opts).ok?
  end

  test "the strict flag must be on for every topic", %{opts: opts} do
    FakeLive.flag(["a"])
    assert [{"b", "strict_no_autostart"}] = failing(Preflight.run(opts))
  end

  test "wait rechecks until the blocker goes", %{opts: opts} do
    FakeLive.update(&put_in(&1, [:topics, "b", :sessions], [%{"id" => "s9", "status" => "starting"}]))
    me = self()

    spawn_link(fn ->
      receive do
      after
        60 ->
          FakeLive.update(&put_in(&1, [:topics, "b", :sessions], []))
          send(me, :cleared)
      end
    end)

    res = Preflight.wait(Keyword.put(opts, :poll_ms, 20), 5_000)
    assert res.ok?
    assert_received :cleared
  end
end
