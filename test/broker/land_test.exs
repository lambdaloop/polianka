defmodule Polianka.Broker.LandTest do
  @moduledoc """
  The case from chat-load-fast: the gate stamped the branch tip, then another session landed first, so the stamped
  commit is no longer a fast-forward of main. Real git repos, a stub `scripts/gate.sh`, the broker's own-branch
  merge path with its exec stubbed to run the argv without bwrap.
  """
  use ExUnit.Case, async: true
  alias Polianka.Broker

  @moduletag :tmp_dir
  @branch "polianka/wt/t1/w1"
  @env [
    {"GIT_AUTHOR_NAME", "t"},
    {"GIT_AUTHOR_EMAIL", "t@example.com"},
    {"GIT_COMMITTER_NAME", "t"},
    {"GIT_COMMITTER_EMAIL", "t@example.com"}
  ]
  @gate_pass """
  #!/bin/bash
  # stub gate: stamps the clean tip as PASS, like scripts/gate.sh
  mkdir -p tmp
  printf '{"commit":"%s","result":"PASS"}' "$(git rev-parse HEAD)" > tmp/gate-stamp.json
  """
  @gate_red """
  #!/bin/bash
  echo "mix lint: 3 problems"
  exit 1
  """

  setup %{tmp_dir: tmp} do
    me = self()
    tmp = Polianka.TestPaths.real(tmp)
    main = Path.join(tmp, "main")
    wt = Path.join(tmp, "wts/w1")
    File.mkdir_p!(Path.join(main, "scripts"))
    git!(main, ["init", "-q", "-b", "main"])
    File.write!(Path.join(main, "a.txt"), "a\n")
    File.write!(Path.join(main, "scripts/gate.sh"), @gate_pass)
    git!(main, ["add", "."])
    git!(main, ["commit", "-q", "-m", "init"])
    git!(main, ["worktree", "add", "-q", "-b", @branch, wt])
    File.write!(Path.join(git!(wt, ["rev-parse", "--absolute-git-dir"]), "polianka-owner"), "session s1\ntopic t1\n")
    File.write!(Path.join(wt, "b.txt"), "b\n")
    git!(wt, ["add", "b.txt"])
    git!(wt, ["commit", "-q", "-m", "chat load fast"])
    stamped = git!(wt, ["rev-parse", "HEAD"])
    stamp(wt, stamped)

    # the exec stub runs what the bwrap argv wraps (everything after "--"), with the cwd of the run
    exec = fn argv, opts ->
      [prog | args] = argv |> Enum.drop_while(&(&1 != "--")) |> tl()
      {out, code} = System.cmd(prog, args, cd: opts.cwd, stderr_to_stdout: true, env: @env)
      opts.on_output.(out)
      %{code: code}
    end

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"broker_land_#{System.unique_integer([:positive])}"

    {:ok, pid} =
      Broker.start_link(
        name: name,
        data_dir: Path.join(tmp, "data"),
        writable_roots: [tmp],
        deliver: fn s, r -> send(me, {:delivered, s, r}) end,
        emit: fn type, m -> send(me, {:emit, type, m}) end,
        exec: exec
      )

    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    %{b: name, pid: pid, main: main, wt: wt, stamped: stamped}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-c", "commit.gpgsign=false", "-C", dir | args], stderr_to_stdout: true, env: @env)
    String.trim(out)
  end

  defp stamp(wt, commit) do
    File.mkdir_p!(Path.join(wt, "tmp"))
    File.write!(Path.join(wt, "tmp/gate-stamp.json"), Jason.encode!(%{"commit" => commit, "result" => "PASS"}))
  end

  # another session lands first: main moves on
  defp main_moves(main, file \\ "other.txt", body \\ "other\n") do
    File.write!(Path.join(main, file), body)
    git!(main, ["add", file])
    git!(main, ["commit", "-q", "-m", "someone else landed"])
    git!(main, ["rev-parse", "HEAD"])
  end

  defp ask_merge(b, main) do
    {:run, id} =
      Broker.request(b, "s1", %{argv: ["git", "merge", "--ff-only", @branch], cwd: main, class: nil, topic: "t1"})

    id
  end

  defp lands, do: collect([])

  defp collect(acc) do
    receive do
      {:emit, "land.event", m} -> collect([m | acc])
      {:emit, _, _} -> collect(acc)
    after
      50 -> Enum.reverse(acc)
    end
  end

  test "main moved after the gate and the rebase is clean: the broker re-stamps and lands, the session gets one message",
       %{b: b, main: main, wt: wt, stamped: stamped} do
    moved = main_moves(main)
    id = ask_merge(b, main)

    assert_receive {:delivered, "s1", %{id: ^id, exit: 0, text: text}}, 20_000
    refute_receive {:delivered, _, _}, 200

    new = git!(wt, ["rev-parse", "HEAD"])
    assert new != stamped
    # main fast-forwarded to the rebased tip, which sits on top of the commit that moved main
    assert git!(main, ["rev-parse", "HEAD"]) == new
    assert git!(main, ["merge-base", "--is-ancestor", moved, new]) == ""
    assert File.exists?(Path.join(main, "b.txt")) and File.exists?(Path.join(main, "other.txt"))
    assert text =~ "rebased" and text =~ stamped and text =~ new

    events = lands()
    assert Enum.map(events, & &1.state) == ["stamped", "not_ff", "restamped", "landed"]
    assert Enum.all?(events, &(&1.text =~ "[polianka]"))
    # muted: none of the lines may carry a manager wake word
    refute Enum.any?(events, &(&1.text =~ ~r/fail|reject|not run|error|denied|timed out/i))
    assert List.last(events).sha == new
  end

  test "a rebase conflict goes back to the session once: reason, stamped sha, new main sha, what to do",
       %{b: b, main: main, wt: wt, stamped: stamped} do
    moved = main_moves(main, "b.txt", "main wrote b.txt too\n")
    id = ask_merge(b, main)

    assert_receive {:delivered, "s1", %{id: ^id, exit: code, text: text}}, 20_000
    refute_receive {:delivered, _, _}, 200

    assert code != 0
    assert text =~ "land of #{@branch} not done"
    assert text =~ "b.txt"
    assert text =~ stamped and text =~ moved
    assert text =~ "re-run scripts/gate.sh"

    # nothing was forced and the tree is not left in a half-finished rebase
    assert git!(wt, ["rev-parse", "HEAD"]) == stamped
    assert git!(main, ["rev-parse", "HEAD"]) == moved
    assert git!(wt, ["status", "--porcelain", "--untracked-files=no"]) == ""

    states = Enum.map(lands(), & &1.state)
    assert states == ["stamped", "not_ff", "stopped"]
  end

  test "a red gate after the rebase stops the land and tells the session once, main is untouched",
       %{b: b, main: main, wt: wt, stamped: stamped} do
    moved = main_moves(main)
    # the gate that the rebase triggers is red: the branch carries a gate.sh that fails
    File.write!(Path.join(wt, "scripts/gate.sh"), @gate_red)
    git!(wt, ["commit", "-q", "-am", "break the gate"])
    broken = git!(wt, ["rev-parse", "HEAD"])
    stamp(wt, broken)

    id = ask_merge(b, main)
    assert_receive {:delivered, "s1", %{id: ^id, exit: code, text: text}}, 20_000
    refute_receive {:delivered, _, _}, 200

    assert code != 0
    assert text =~ "gate"
    assert text =~ "mix lint: 3 problems"
    assert text =~ broken and text =~ moved
    assert git!(main, ["rev-parse", "HEAD"]) == moved
    refute git!(wt, ["rev-parse", "HEAD"]) == stamped
  end

  test "the manager hears of a land that nobody picked up, once, with names and shas",
       %{b: b, pid: pid, main: main, stamped: stamped} do
    moved = main_moves(main, "b.txt", "main wrote b.txt too\n")
    id = ask_merge(b, main)
    assert_receive {:delivered, "s1", %{id: ^id}}, 20_000
    lands()

    # the nudge deadline passes and the branch is still not on main
    send(pid, {:land_nudge, id})
    assert_receive {:emit, "land.event", %{state: "stuck", session: "s1", text: text} = ev}, 5_000
    assert text =~ "needs the manager"
    assert text =~ String.slice(stamped, 0, 10) and text =~ String.slice(moved, 0, 10)
    assert text =~ ~r/fail/
    assert ev.stamped == stamped and ev.main == moved

    # a second timer for the same record says nothing more
    send(pid, {:land_nudge, id})
    refute_receive {:emit, "land.event", %{state: "stuck"}}, 300
  end

  test "three failed lands of the same branch wake the manager at once",
       %{b: b, main: main} do
    main_moves(main, "b.txt", "main wrote b.txt too\n")

    for _ <- 1..2 do
      id = ask_merge(b, main)
      assert_receive {:delivered, "s1", %{id: ^id}}, 20_000
    end

    assert Enum.all?(lands(), &(&1.state != "stuck"))

    id = ask_merge(b, main)
    assert_receive {:delivered, "s1", %{id: ^id}}, 20_000
    assert_receive {:emit, "land.event", %{state: "stuck", text: text}}, 5_000
    assert text =~ "failed 3 times"
  end

  test "a land that the nudge finds already on main stays quiet", %{b: b, pid: pid, main: main} do
    id = ask_merge(b, main)
    assert_receive {:delivered, "s1", %{id: ^id, exit: 0}}, 20_000
    lands()

    send(pid, {:land_nudge, id})
    refute_receive {:emit, "land.event", %{state: "stuck"}}, 300
  end
end
