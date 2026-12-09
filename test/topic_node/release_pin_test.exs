defmodule Polianka.TopicNode.ReleasePinTest do
  use ExUnit.Case, async: false

  alias Polianka.Janitor
  alias Polianka.TopicNode.{Flock, Holders}

  setup do
    base = Path.join(System.tmp_dir!(), "pe_pin_#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf(base) end)
    {:ok, base: base}
  end

  defp make_releases(root, names) do
    now = System.os_time(:second)

    for {n, i} <- Enum.with_index(names) do
      d = Path.join(root, "releases/#{n}")
      File.mkdir_p!(d)
      File.touch!(d, now - (i + 1) * 3600)
    end

    File.ln_s!(hd(names), Path.join(root, "releases/current"))
  end

  test "the janitor prunes an old release nobody runs and keeps the one a node pins", %{base: base} do
    root = Path.join(base, "var")
    make_releases(root, ["r1", "r2", "r3", "r4"])
    pinned = Path.join(root, "releases/r4")
    File.write!(Path.join(pinned, ".in-use"), "")
    # writing into the directory made it the newest: put its age back so keep_releases would prune it
    File.touch!(pinned, System.os_time(:second) - 5 * 3600)

    {:ok, pin} = Flock.take(Path.join(pinned, ".in-use"), mode: :shared)
    result = Janitor.sweep(root: root, keep_releases: 1, apply: false)
    assert Path.join(root, "releases/r3") in result.deleted
    assert Path.join(root, "releases/r2") in result.deleted
    refute pinned in result.deleted

    Flock.release(pin)
    Polianka.TestWait.until(fn -> not Flock.held?(Path.join(pinned, ".in-use")) end)
    # unpinned, and a stale .in-use file alone (no lock) does not protect it
    result = Janitor.sweep(root: root, keep_releases: 1, apply: false)
    assert pinned in result.deleted
  end

  test "a running node holds the pin and writes its release path; it drops the pin when it ends", %{base: base} do
    release = Path.join(base, "rel")
    topics = Path.join(base, "topics")
    File.mkdir_p!(Path.join(topics, "p1"))
    File.mkdir_p!(release)
    in_use = Path.join(release, ".in-use")

    pid =
      start_supervised!(
        {Holders,
         [
           name: :pin_holders,
           cfg: [id: "p1", topics_dir: topics, release_dir: release],
           cli: :none,
           holders_ms: 60_000,
           presence_dir: nil
         ]}
      )

    # a shared pin does not block other shared readers, an exclusive probe sees it
    assert File.read!(Path.join([topics, "p1", "release"])) == release
    Polianka.TestWait.until(fn -> File.exists?(in_use) end)
    assert Flock.held?(in_use)
    assert {:error, :busy} = Flock.take(in_use)

    :ok = stop_supervised(Holders)
    refute Process.alive?(pid)
    Polianka.TestWait.until(fn -> match?({:ok, _}, take_and_release(in_use)) end)
  end

  test "a hot load pins the new release too: the marker names it, both releases stay locked", %{base: base} do
    [old, new] = for n <- ["old", "new"], do: Path.join(base, n)
    topics = Path.join(base, "topics")
    File.mkdir_p!(Path.join(topics, "p1"))
    Enum.each([old, new], &File.mkdir_p!/1)
    opts = [name: :pin2, cfg: [id: "p1", topics_dir: topics, release_dir: old], cli: :none, holders_ms: 60_000]
    start_supervised!({Holders, opts ++ [presence_dir: nil]})

    assert Holders.pin_release(:pin2, new, topics)
    assert File.read!(Path.join([topics, "p1", "release"])) == new
    Polianka.TestWait.until(fn -> Flock.held?(Path.join(new, ".in-use")) end)
    assert Flock.held?(Path.join(old, ".in-use"))
  end

  test "a pin that fails at first is taken on a later check", %{base: base} do
    release = Path.join(base, "new")
    topics = Path.join(base, "topics")
    File.mkdir_p!(Path.join(topics, "p3"))
    File.mkdir_p!(release)
    in_use = Path.join(release, ".in-use")
    File.chmod!(release, 0o555)

    start_supervised!(
      {Holders,
       [name: :retry_holders, cfg: [id: "p3", topics_dir: topics], cli: :none, holders_ms: 100, presence_dir: nil]}
    )

    # a read-only directory refuses the lock file, as a release whose lock file is not yet creatable does;
    # root ignores the mode, so there is nothing to test there
    if writable?(release) do
      File.chmod!(release, 0o755)
    else
      refute Holders.pin_release(:retry_holders, release, topics)
      refute File.exists?(in_use)
      File.chmod!(release, 0o755)
      Polianka.TestWait.until(fn -> File.read(Path.join([topics, "p3", "release"])) == {:ok, release} end)
      assert Flock.held?(in_use)
    end
  end

  defp writable?(dir) do
    probe = Path.join(dir, "probe")

    case File.write(probe, "") do
      :ok -> File.rm!(probe) && true
      _ -> false
    end
  end

  test "a node holds the lock on the release it boots from, and drops it when it ends", %{base: base} do
    boot = Path.join(base, "boot")
    topics = Path.join(base, "topics")
    File.mkdir_p!(boot)
    File.mkdir_p!(Path.join(topics, "p2"))
    in_use = Path.join(boot, ".in-use")

    start_supervised!(
      {Holders,
       [
         name: :boot_holders,
         cfg: [id: "p2", topics_dir: topics],
         boot_release: boot,
         cli: :none,
         holders_ms: 60_000,
         presence_dir: nil
       ]}
    )

    Polianka.TestWait.until(fn -> Flock.held?(in_use) end)
    assert {:error, :busy} = Flock.take(in_use)

    :ok = stop_supervised(Holders)
    Polianka.TestWait.until(fn -> match?({:ok, _}, take_and_release(in_use)) end)
  end

  test "a boot release that appears after start is locked on a later check", %{base: base} do
    boot = Path.join(base, "late")
    topics = Path.join(base, "topics")
    File.mkdir_p!(Path.join(topics, "p3"))

    start_supervised!(
      {Holders,
       [
         name: :late_holders,
         cfg: [id: "p3", topics_dir: topics],
         boot_release: boot,
         cli: :none,
         holders_ms: 200,
         presence_dir: nil
       ]}
    )

    refute File.dir?(boot)
    File.mkdir_p!(boot)
    Polianka.TestWait.until(fn -> Flock.held?(Path.join(boot, ".in-use")) end)
  end

  defp take_and_release(path) do
    with {:ok, lock} <- Flock.take(path) do
      Flock.release(lock)
      {:ok, :free}
    end
  end
end
