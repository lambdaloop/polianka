defmodule Polianka.BrokerTest do
  use ExUnit.Case, async: true
  alias Polianka.Broker

  @moduletag :tmp_dir

  defp start(ctx, opts \\ []) do
    me = self()
    name = :"broker_#{System.unique_integer([:positive])}"

    base = [
      name: name,
      data_dir: Path.join(ctx.tmp_dir, "data"),
      writable_roots: [ctx.tmp_dir],
      deliver: fn s, r -> send(me, {:delivered, s, r}) end
    ]

    {:ok, pid} = Broker.start_link(Keyword.merge(base, opts))
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    name
  end

  defp work(ctx) do
    w = Path.join(ctx.tmp_dir, "work")
    File.mkdir_p!(w)
    # the broker resolves symlinks, and tmp/ may be a link to local disk (see test_helper.exs)
    Polianka.TestPaths.real(w)
  end

  test "card text is exact", ctx do
    b = start(ctx)
    w = work(ctx)

    req = %{
      argv: ["git", "push", "origin", "it's main"],
      cwd: w,
      class: "publish",
      paths: [w],
      reason: "ship fix"
    }

    assert {:ask, spec} = Broker.request(b, "s1", req)
    assert spec["irreversible_class"] == "publish"
    assert spec["takeaway"] == "Run `git push origin 'it'\"'\"'s main'`?"

    assert spec["body"] =~
             """
             Runs once, outside the session sandbox:

                 $ git push origin 'it'"'"'s main'

             cwd: #{w}
             paths (writable):
               - #{w}

             Why: ship fix

             Not on the hard floor (checked: $RELEASE_ROOT/releases/COOKIE,\
             """

    assert spec["body"] =~ "Pushes branch it's main to origin"

    assert Polianka.Persist.get(:broker_request, Path.join([ctx.tmp_dir, "data", "broker", spec["id"] <> ".json"]))[
             "id"
           ] == spec["id"]
  end

  test "validation", ctx do
    b = start(ctx)
    w = work(ctx)
    assert {:error, _} = Broker.request(b, "s", %{argv: [], cwd: w, class: "publish"})
    assert {:error, _} = Broker.request(b, "s", %{argv: ["x"], cwd: "rel", class: "publish"})
    # any cwd outside the hard floor, and any class (it is read from the argv), is the manager's call
    assert {:ask, %{"irreversible_class" => "jobs"}} =
             Broker.request(b, "s", %{argv: ["x"], cwd: "/usr", class: "nope"})

    assert {:error, _} =
             Broker.request(b, "s", %{argv: ["x"], cwd: w, class: "jobs", paths: ["rel"]})
  end

  test "data_delete with an rm target outside paths is refused", ctx do
    b = start(ctx)
    w = work(ctx)
    d = Path.join(w, "d")

    assert {:error, msg} =
             Broker.request(b, "s", %{
               argv: ["rm", "-f", "--", "#{d}/a", "../other"],
               cwd: d,
               class: "data_delete",
               paths: [d]
             })

    assert msg =~ "../other"

    assert {:ask, _} =
             Broker.request(b, "s", %{
               argv: ["rm", "-rf", "a"],
               cwd: d,
               class: "data_delete",
               paths: [d]
             })
  end

  @tag :bwrap
  test "standing grant short-circuits and runs", ctx do
    w = work(ctx)

    b =
      start(ctx,
        grants: fn "s" -> [%{class: "publish"}, %{class: "jobs", pattern: "sbatch *"}] end
      )

    assert {:run, id} = Broker.request(b, "s", %{argv: ["git", "push", "--dry-run"], cwd: w, class: "publish"})
    assert_receive {:delivered, "s", %{id: ^id}}, 5000
    # the publish grant does not cover a plain command: its kind is read from the argv
    assert {:ask, _} = Broker.request(b, "s", %{argv: ["true"], cwd: w, class: "jobs"})
    assert {:run, _} = Broker.request(b, "s", %{argv: ["sbatch", "x"], cwd: w, class: "jobs"})
  end

  @tag :bwrap
  test "approve twice runs once; deny never runs", ctx do
    b = start(ctx)
    w = work(ctx)
    log = Path.join(w, "log")

    {:ask, %{"id" => id}} =
      Broker.request(b, "s", %{
        argv: ["sh", "-c", "echo x >> log; echo hi"],
        cwd: w,
        class: "jobs"
      })

    assert {:ok, :running} = Broker.approve(b, id)
    assert_receive {:delivered, "s", %{id: ^id, exit: 0, output_tail: "hi\n"}}, 5000
    assert {:ok, %{exit: 0, state: "done"}} = Broker.approve(b, id)
    refute_receive {:delivered, _, _}, 300
    assert File.read!(log) == "x\n"

    {:ask, %{"id" => id2}} =
      Broker.request(b, "s", %{argv: ["sh", "-c", "echo y >> log"], cwd: w, class: "jobs"})

    assert :ok = Broker.deny(b, id2)
    # deny wakes the waiter once with the outcome; nothing runs
    assert_receive {:delivered, "s", %{id: ^id2, denied: true}}, 2000
    assert {:error, :denied} = Broker.approve(b, id2)
    refute_receive {:delivered, _, _}, 300
    assert File.read!(log) == "x\n"
  end

  @tag :bwrap
  test "bwrap confinement: listed file deletable, sibling not", ctx do
    b = start(ctx)
    w = work(ctx)
    d = Path.join(ctx.tmp_dir, "data_area")
    File.mkdir_p!(d)
    keep = Path.join(d, "keep")
    gone = Path.join(d, "gone")
    File.write!(keep, "k")
    File.write!(gone, "g")

    {:ask, %{"id" => id}} =
      Broker.request(b, "s", %{argv: ["rm", gone], cwd: w, class: "data_delete", paths: [gone]})

    Broker.approve(b, id)
    assert_receive {:delivered, _, %{id: ^id, exit: 0}}, 5000
    refute File.exists?(gone)

    File.write!(gone, "g")

    {:ask, %{"id" => id}} =
      Broker.request(b, "s", %{
        argv: ["sh", "-c", "rm #{gone}; rm -f #{keep}"],
        cwd: w,
        class: "jobs",
        paths: [gone]
      })

    Broker.approve(b, id)
    assert_receive {:delivered, _, %{id: ^id, exit: code, output_tail: out}}, 5000
    # the sibling rm is refused and stops the run; the listed file was removed before it
    assert code != 0
    assert out =~ "rm"
    assert File.exists?(keep)
    refute File.exists?(gone)
  end

  @tag :bwrap
  test "bwrap confinement: listed empty dirs removable with rm -d, unlisted sibling dir stays", ctx do
    b = start(ctx)
    w = work(ctx)
    tree = Path.join(w, "tree")
    a = Path.join(tree, "a")
    bb = Path.join(tree, "b")
    c = Path.join(tree, "c")
    Enum.each([a, bb, c], &File.mkdir_p!/1)

    {:ask, %{"id" => id}} =
      Broker.request(b, "s", %{argv: ["rm", "-d", a, bb], cwd: w, class: "data_delete", paths: [a, bb]})

    Broker.approve(b, id)
    assert_receive {:delivered, _, %{id: ^id, exit: 0}}, 5000
    refute File.exists?(a)
    refute File.exists?(bb)
    assert File.dir?(c)
  end

  @tag :bwrap
  test "timeout kills the process group", ctx do
    b = start(ctx, timeout_ms: 700)
    w = work(ctx)
    pidf = Path.join(w, "pid")

    {:ask, %{"id" => id}} =
      Broker.request(b, "s", %{
        argv: ["sh", "-c", "sleep 60 & echo $! > #{pidf}; wait"],
        cwd: w,
        class: "jobs"
      })

    Broker.approve(b, id)
    assert_receive {:delivered, _, %{id: ^id, exit: nil, output_tail: out}}, 10_000
    assert out =~ "timed out"
    pid = pidf |> File.read!() |> String.trim()

    alive? = fn ->
      case File.read("/proc/#{pid}/stat") do
        {:ok, stat} -> not (stat =~ ") Z ")
        _ -> false
      end
    end

    Polianka.TestWait.until(fn -> not alive?.() end)
    refute alive?.()
  end

  test "restart mid-run: reported unknown, not re-run", ctx do
    w = work(ctx)
    log = Path.join(w, "log")
    dir = Path.join([ctx.tmp_dir, "data", "broker"])
    File.mkdir_p!(dir)

    rec = %{
      "id" => "brX",
      "session" => "s",
      "state" => "started",
      "argv" => ["sh", "-c", "echo x >> #{log}"],
      "cwd" => w,
      "class" => "jobs",
      "paths" => [],
      "reason" => ""
    }

    File.write!(Path.join(dir, "brX.json"), JSON.encode!(rec))
    b = start(ctx)

    assert_receive {:delivered, "s", %{id: "brX", exit: nil, output_tail: "state unknown, not re-run"}},
                   2000

    assert {:ok, %{state: "unknown"}} = Broker.approve(b, "brX")
    refute File.exists?(log)
    assert Polianka.Persist.get(:broker_request, Path.join(dir, "brX.json"))["state"] == "unknown"
  end

  test "finished request rows older than the keep window are deleted on start, newer and stamp-less ones stay", ctx do
    dir = Path.join([ctx.tmp_dir, "data", "broker"])
    File.mkdir_p!(dir)
    old = DateTime.utc_now() |> DateTime.add(-8 * 86_400) |> DateTime.to_iso8601()
    fresh = DateTime.utc_now() |> DateTime.to_iso8601()

    base = %{
      "session" => "s",
      "class" => "jobs",
      "argv" => ["true"],
      "cwd" => ctx.tmp_dir,
      "paths" => [],
      "reason" => ""
    }

    for {id, extra} <- [
          {"old", %{"state" => "done", "settled_at" => old}},
          {"new", %{"state" => "denied", "settled_at" => fresh}},
          {"legacy", %{"state" => "done"}}
        ] do
      File.write!(Path.join(dir, id <> ".json"), JSON.encode!(Map.merge(base, Map.put(extra, "id", id))))
    end

    _ = start(ctx)
    get = &Polianka.Persist.get(:broker_request, Path.join(dir, &1 <> ".json"))
    assert get.("old") == nil
    assert get.("new")["state"] == "denied"
    assert is_binary(get.("legacy")["settled_at"])
  end

  defp ev(ctx, opts \\ []) do
    me = self()
    start(ctx, Keyword.merge([emit: fn t, m -> send(me, {:ev, t, m}) end], opts))
  end

  defp git_repo(dir, url) do
    File.mkdir_p!(dir)
    {_, 0} = System.cmd("git", ["init", "-q", dir])
    {_, 0} = System.cmd("git", ["-C", dir, "remote", "add", "origin", url])
    dir
  end

  test "card offers topic (no expiry) / once / deny", ctx do
    b = start(ctx)
    {:ask, spec} = Broker.request(b, "s", %{argv: ["true"], cwd: work(ctx), class: "jobs"})

    assert Enum.map(spec["options"], &{&1["id"], &1["label"]}) == [
             {"topic", "Allow for this topic (until you revoke it)"},
             {"once", "Allow once"},
             {"deny", "Deny"}
           ]
  end

  @tag :bwrap
  test "topic24 creates a grant per class; later matching requests run without a card", ctx do
    {:ok, ag} = Agent.start_link(fn -> [] end)
    me = self()

    b =
      start(ctx,
        grants: fn _ -> Agent.get(ag, & &1) end,
        create_grant: fn s, gr ->
          send(me, {:grant, s, gr})
          Agent.update(ag, &[gr | &1])
        end
      )

    repo = git_repo(Path.join(ctx.tmp_dir, "repo"), "git@example.org:x/y.git")
    other = git_repo(Path.join(ctx.tmp_dir, "other"), "git@example.org:x/z.git")

    {:ask, %{"id" => id}} =
      Broker.request(b, "s", %{
        argv: ["git", "push", "origin", "main"],
        cwd: repo,
        class: "publish"
      })

    Broker.approve(b, id, "lili", "topic24")

    # grants have no expiry (until revoked)
    assert_receive {:grant, "s", %{class: "publish", pattern: "git@example.org:x/y.git"} = gr}
    refute Map.has_key?(gr, :ttl_ms)

    assert_receive {:delivered, "s", %{id: ^id}}, 5000
    assert {:run, _} = Broker.request(b, "s", %{argv: ["git", "push", "--dry-run"], cwd: repo, class: "publish"})
    assert {:ask, _} = Broker.request(b, "s", %{argv: ["true"], cwd: repo, class: "publish"})
    assert {:ask, _} = Broker.request(b, "s", %{argv: ["git", "push", "--dry-run"], cwd: other, class: "publish"})

    d = Path.join(ctx.tmp_dir, "dd")
    File.mkdir_p!(Path.join(d, "a"))
    File.mkdir_p!(Path.join(d, "b"))
    for f <- ["a/1", "b/2", "a/3"], do: File.write!(Path.join(d, f), "x")
    # the broker resolves symlinks, and tmp/ may be a link to local disk
    d = Polianka.TestPaths.real(d)
    w = work(ctx)

    {:ask, %{"id" => id}} =
      Broker.request(b, "s", %{
        argv: ["rm", "#{d}/a/1", "#{d}/b/2"],
        cwd: w,
        class: "data_delete",
        paths: ["#{d}/a/1", "#{d}/b/2"]
      })

    Broker.approve(b, id, "lili", "topic24")
    assert_receive {:grant, "s", %{class: "data_delete", pattern: ^d}}
    assert_receive {:delivered, "s", %{id: ^id, exit: 0}}, 5000

    assert {:run, _} =
             Broker.request(b, "s", %{
               argv: ["rm", "#{d}/a/3"],
               cwd: w,
               class: "data_delete",
               paths: ["#{d}/a/3"]
             })

    assert {:ask, _} =
             Broker.request(b, "s", %{
               argv: ["rm", "#{w}/q"],
               cwd: w,
               class: "data_delete",
               paths: ["#{w}/q"]
             })

    {:ask, %{"id" => id}} =
      Broker.request(b, "s", %{argv: ["sbatch", "a"], cwd: w, class: "jobs"})

    Broker.approve(b, id, "lili", "topic24")
    assert_receive {:grant, "s", %{class: "jobs", pattern: "local: " <> _}}
    assert {:run, _} = Broker.request(b, "s", %{argv: ["sbatch", "b"], cwd: w, class: "jobs"})
    assert {:ask, _} = Broker.request(b, "s", %{argv: ["true"], cwd: w, class: "jobs"})
  end

  @tag :bwrap
  test "identical pending requests attach to one card and run once", ctx do
    b = start(ctx)
    w = work(ctx)
    req = %{argv: ["sh", "-c", "echo x >> log; echo hi"], cwd: w, class: "jobs"}
    {:ask, %{"id" => id}} = Broker.request(b, "s", req)
    assert {:attached, ^id} = Broker.request(b, "s", req)
    assert {:attached, ^id} = Broker.request(b, "s", req)
    assert {:ask, %{"id" => id2}} = Broker.request(b, "s", %{req | cwd: ctx.tmp_dir})
    assert id2 != id
    assert {:ask, _} = Broker.request(b, "s2", req)
    Broker.approve(b, id)
    for _ <- 1..3, do: assert_receive({:delivered, "s", %{id: ^id, output_tail: "hi\n"}}, 5000)
    refute_receive {:delivered, "s", %{id: ^id}}, 300
    assert File.read!(Path.join(w, "log")) == "x\n"
    # once done, a new identical request gets a new card
    assert {:ask, %{"id" => id3}} = Broker.request(b, "s", req)
    assert id3 != id
  end

  @tag :bwrap
  test "publish run: ~/.ssh read-only, writable seeded known_hosts, private /tmp", ctx do
    home = Path.join(ctx.tmp_dir, "home")
    File.mkdir_p!(Path.join(home, ".ssh"))
    File.write!(Path.join([home, ".ssh", "known_hosts"]), "seed\n")
    File.write!(Path.join([home, ".ssh", "id_x"]), "KEY")
    b = start(ctx, home: home)
    w = work(ctx)
    marker = "/tmp/broker-test-#{System.unique_integer([:positive])}"

    script = """
    cat ~/.ssh/id_x; echo
    touch ~/.ssh/new 2>/dev/null && echo ssh-writable || echo ssh-ro
    kh=$(echo "$GIT_SSH_COMMAND" | sed 's/.*UserKnownHostsFile=\\([^ ]*\\).*/\\1/')
    cat "$kh"; echo added >> "$kh" && echo kh-ok
    echo "$GIT_SSH_COMMAND"
    touch #{marker} && echo tmp-ok
    """

    # the kind is read from argv: a `git push` gets the publish sandbox, here a stand-in git
    # inside the cwd: the run gets a private /tmp, and tmp_dir may sit there
    git = Path.join([Polianka.TestPaths.real(w), "bin", "git"])
    File.mkdir_p!(Path.dirname(git))
    File.write!(git, "#!/bin/sh\n" <> script)
    File.chmod!(git, 0o755)

    {:ask, %{"id" => id}} =
      Broker.request(b, "s", %{argv: [git, "push"], cwd: w, class: "publish"})

    Broker.approve(b, id)
    assert_receive {:delivered, _, %{id: ^id, exit: 0, output_tail: out}}, 5000
    assert out =~ "KEY\nssh-ro\nseed\nkh-ok\n"
    assert out =~ "ssh -o UserKnownHostsFile="
    assert out =~ "-o StrictHostKeyChecking=accept-new"
    assert out =~ "tmp-ok"
    refute File.exists?(marker)
    refute File.exists?(Path.join([home, ".ssh", "new"]))
    assert File.read!(Path.join([home, ".ssh", "known_hosts"])) == "seed\n"
  end

  @tag :bwrap
  test "events: requested, approved, ran, denied with the ask id", ctx do
    b = ev(ctx)
    w = work(ctx)
    {:ask, %{"id" => id}} = Broker.request(b, "s", %{argv: ["echo", "hi"], cwd: w, class: "jobs"})
    assert_receive {:ev, "broker.requested", %{id: ^id}}
    Broker.approve(b, id, "lili")
    assert_receive {:ev, "broker.approved", %{id: ^id, approver: "lili", option: "once"}}
    sha = :crypto.hash(:sha256, "hi\n") |> Base.encode16(case: :lower)
    assert_receive {:ev, "broker.ran", %{id: ^id, exit: 0, ms: ms, output_sha256: ^sha}}, 5000
    assert is_integer(ms)

    {:ask, %{"id" => id2}} =
      Broker.request(b, "s", %{argv: ["echo", "no"], cwd: w, class: "jobs"})

    Broker.deny(b, id2)
    assert_receive {:ev, "broker.denied", %{id: ^id2}}
  end

  @tag :bwrap
  test "data_delete: a symlink is removed as itself, siblings of a listed file cannot be removed or renamed",
       ctx do
    b = start(ctx)
    w = work(ctx)
    d = Path.join(ctx.tmp_dir, "area")
    File.mkdir_p!(d)
    target = Path.join(d, "real")
    File.write!(target, "r")
    link = Path.join(d, "link")
    File.ln_s!(target, link)

    # data_delete asks like any delete; the link goes and its target stays
    {:ask, %{"id" => link_id}} =
      Broker.request(b, "s", %{
        argv: ["rm", link],
        cwd: w,
        class: "data_delete",
        paths: [link]
      })

    Broker.approve(b, link_id)
    assert_receive {:delivered, _, %{id: ^link_id}}, 5000
    assert {:error, :enoent} = File.lstat(link)
    assert File.read!(target) == "r"

    gone = Path.join(d, "gone")
    File.write!(gone, "g")

    {:ask, %{"id" => id}} =
      Broker.request(b, "s", %{
        argv: [
          "sh",
          "-c",
          "rm -f #{link}; rm #{gone}; touch #{d}/new; mv #{target} #{d}/moved; rm -f #{target}"
        ],
        cwd: w,
        class: "jobs",
        paths: [gone]
      })

    Broker.approve(b, id)
    assert_receive {:delivered, _, %{id: ^id, exit: code, output_tail: _}}, 5000
    # the sibling mv is refused and stops the run, so the steps after it do not run
    assert code != 0
    assert File.read!(target) == "r"
    refute File.exists?(gone)
    # documented gap: new entries can be created next to a listed file
    assert File.exists?(Path.join(d, "new"))
  end
end
