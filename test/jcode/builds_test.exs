defmodule Polianka.Jcode.BuildsTest do
  use ExUnit.Case, async: false

  alias Polianka.Jcode.{Builds, Daemon}

  setup do
    root = Path.join(System.tmp_dir!(), "pe-builds-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    old = Path.join([root, "versions", "aaa111", "jcode"])
    new = Path.join([root, "versions", "bbb222", "jcode"])
    cur = Path.join([root, "current", "jcode"])
    Enum.each([old, new, cur], &File.mkdir_p!(Path.dirname(&1)))
    File.write!(old, "old build")
    File.write!(new, "new build")
    File.ln_s!(new, cur)
    on_exit(fn -> Builds.put(nil) end)
    {:ok, root: root, old: old, new: new, cur: cur}
  end

  test "label is the versions directory of the binary a symlink resolves to", c do
    assert Builds.label(c.cur) == "bbb222"
    assert Builds.label(c.old) == "aaa111"
    assert Builds.label(Path.join(c.root, "elsewhere/jcode")) == "unknown"
  end

  test "classify marks the current build, an old one and a run with no record", c do
    cur_id = Daemon.bin_id(c.cur)
    assert Builds.classify(cur_id, cur_id) == :current
    assert Builds.classify(Daemon.bin_id(c.old), cur_id) == :stale
    assert Builds.classify(nil, cur_id) == :unknown
  end

  test "old_label names the sibling build a recorded id came from", c do
    assert Builds.old_label(Daemon.bin_id(c.old), c.cur) == "aaa111"
    assert Builds.old_label(nil, c.cur) == "unknown"
  end

  test "rows plan a restart only for an idle stale session with no busy peer, child or helper",
       c do
    cur_id = Daemon.bin_id(c.cur)
    old_id = Daemon.bin_id(c.old)

    probe = fn id, run, launched, extra ->
      Map.merge(
        %{
          id: id,
          role: "manager",
          run: run,
          launched: launched,
          busy: false,
          kids: 0,
          swarm: false
        },
        extra
      )
    end

    probes = [
      probe.("current", "/r/a", cur_id, %{}),
      probe.("unknown", "/r/b", nil, %{}),
      probe.("idle", "/r/c", old_id, %{}),
      probe.("working", "/r/d", old_id, %{busy: true}),
      probe.("peer-busy", "/r/e", old_id, %{}),
      probe.("peer", "/r/e", old_id, %{busy: true}),
      probe.("kids", "/r/f", old_id, %{kids: 1}),
      probe.("helper", "/r/g", old_id, %{swarm: true})
    ]

    actions =
      Builds.rows(probes, c.cur, cur_id) |> Map.new(&{&1["session"], {&1["state"], &1["action"]}})

    assert actions["current"] == {"current", "skip_current"}
    assert actions["unknown"] == {"unknown", "skipped: no build record"}
    assert actions["idle"] == {"stale", "would_restart"}
    assert actions["working"] == {"stale", "waiting: a turn, ask or background task runs"}
    assert actions["peer-busy"] == {"stale", "waiting: shared run busy"}
    assert actions["kids"] == {"stale", "waiting: a child process runs"}
    assert actions["helper"] == {"stale", "waiting: a swarm helper runs"}

    [kid] =
      Builds.rows([probe.("k2", "/r/h", old_id, %{kids: 1, kid_cmd: "sleep 999"})], c.cur, cur_id)

    assert kid["action"] == "waiting: a child process runs (sleep 999)"

    [w] =
      Builds.rows(
        [probe.("w2", "/r/i", old_id, %{busy: true, busy_why: "connecting"})],
        c.cur,
        cur_id
      )

    assert w["action"] == "waiting: a turn, ask or background task runs (connecting)"
  end

  test "idle code kernels do not block a relaunch but a background job does" do
    procs = [
      {1, "/home/u/.local/bin/uv run --no-project"},
      {2, "/tmp/.cache/uv/builds-v0/.tmp2HAkrc/bin/python -u /tmp/.cache/jcode/ipython/ipyt"},
      {3, "python -m ipykernel_launcher -f k.json"},
      {4, "python train.py --epochs 90"}
    ]

    assert Builds.blocking_procs("/r/x", fn "/r/x" -> procs end) == [
             {4, "python train.py --epochs 90"}
           ]

    assert Builds.blocking_procs("/r/x", fn _ -> Enum.take(procs, 3) end) == []
  end

  test "health counts the live sessions per state and warns only while some run an old build",
       c do
    cur_id = Daemon.bin_id(c.cur)
    old_id = Daemon.bin_id(c.old)

    row = fn id, launched ->
      %{
        id: id,
        role: "manager",
        run: "/r/#{id}",
        launched: launched,
        busy: false,
        kids: 0,
        swarm: false
      }
    end

    :ok =
      Builds.put(
        Builds.snapshot(
          [row.("abcdef1234567", old_id), row.("fedcba7654321", cur_id)],
          c.cur,
          cur_id
        )
      )

    h = Builds.health()
    assert h.current == "bbb222"
    assert h.stale == 1
    assert h.stale_sessions == ["abcdef12"]
    assert h.probed == true
    assert [%{topic: nil, warning: warning}] = Builds.warnings()
    assert warning =~ "old jcode build"
    # nothing waits on a busy turn or helper here, so nothing is reported as held
    assert h.blocked == []
    refute warning =~ "Held now"

    :ok =
      Builds.put(
        Builds.snapshot(
          [
            Map.merge(row.("abcdef1234567", old_id), %{kids: 1, kid_cmd: "python train.py"}),
            row.("fedcba7654321", cur_id)
          ],
          c.cur,
          cur_id
        )
      )

    assert [%{session: "abcdef12", held_by: "a child process runs (python train.py)"}] =
             Builds.health().blocked

    assert [%{warning: held}] = Builds.warnings()
    assert held =~ "Held now: abcdef12: a child process runs (python train.py)."

    :ok = Builds.put(Builds.snapshot([row.("fedcba7654321", cur_id)], c.cur, cur_id))
    assert Builds.warnings() == []
    assert Builds.health().stale == 0
  end
end
