defmodule Polianka.Broker.SafeguardsTest do
  use ExUnit.Case, async: true
  alias Polianka.Broker

  @moduletag :tmp_dir

  @git_env [
    {"GIT_AUTHOR_NAME", "t"},
    {"GIT_AUTHOR_EMAIL", "t@example.org"},
    {"GIT_COMMITTER_NAME", "t"},
    {"GIT_COMMITTER_EMAIL", "t@example.org"}
  ]

  defp git(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, env: @git_env, stderr_to_stdout: true)
    String.trim(out)
  end

  defp start(ctx, opts \\ []) do
    me = self()
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"broker_sg_#{System.unique_integer([:positive])}"

    base = [
      name: name,
      data_dir: Path.join(ctx.tmp_dir, "data"),
      writable_roots: [ctx.tmp_dir],
      deliver: fn s, r -> send(me, {:delivered, s, r}) end,
      emit: fn type, map -> send(me, {:ev, type, map}) end,
      exec: fn argv, %{cwd: cwd} ->
        send(me, {:exec, argv, cwd})
        %{code: 0}
      end
    ]

    {:ok, pid} = Broker.start_link(Keyword.merge(base, opts))
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    name
  end

  defp dir(ctx, name) do
    d = Path.join(ctx.tmp_dir, name)
    File.mkdir_p!(d)
    Polianka.TestPaths.real(d)
  end

  describe "regenerable deletes (D2)" do
    test "a build directory is deleted at once, as auto: regenerable, with an audit row", ctx do
      b = start(ctx)
      modules = Path.join(dir(ctx, "proj"), "node_modules")
      File.mkdir_p!(modules)
      File.write!(Path.join(modules, "a.js"), "12345")

      assert {:run, id} =
               Broker.request(b, "s", %{class: "data_delete", paths: [modules], reason: "clean", topic: "t1"})

      assert Broker.get(b, id)["approver"] == "auto: regenerable"

      assert_receive {:ev, "broker.ran", %{id: ^id, approver: "auto: regenerable", deleted: [_], bytes: 5, files: 1}},
                     5000

      assert_receive {:ev, "approval.delegated",
                      %{kind: "broker_safeguard", broker: ^id, actor: "auto: regenerable", safeguard: sg}},
                     5000

      assert sg["measured"] == %{"bytes" => 5, "files" => 1}
      assert sg["regenerable"] =~ "build output"
    end

    test "a plain folder still asks, and the card carries its facts", ctx do
      b = start(ctx)
      p = Path.join(dir(ctx, "data"), "results")
      File.mkdir_p!(p)
      File.write!(Path.join(p, "x.csv"), "abcdef")

      assert {:ask, %{"id" => id, "body" => body}} =
               Broker.request(b, "s", %{class: "data_delete", paths: [p], reason: "old"})

      assert body =~ "results"
      assert body =~ "6 B"
      assert body =~ "1 file"
      refute_received {:ev, "broker.ran", _}

      assert {:ok, :running} = Broker.approve(b, id, "manager")
      assert_receive {:ev, "broker.ran", %{id: ^id, approver: "manager"}}, 5000

      assert_receive {:ev, "approval.delegated", %{broker: ^id, actor: "manager", outcome: "ran", safeguard: sg}}, 5000
      assert sg["measured"]["bytes"] == 6
    end

    test "a denial writes a decision row too", ctx do
      b = start(ctx)
      p = Path.join(dir(ctx, "data"), "keep")
      File.mkdir_p!(p)
      assert {:ask, %{"id" => id}} = Broker.request(b, "s", %{class: "data_delete", paths: [p]})
      Broker.deny(b, id, "manager")
      assert_receive {:ev, "approval.delegated", %{broker: ^id, actor: "manager", outcome: "denied"}}, 5000
      refute_received {:exec, _, _}
    end
  end

  describe "upload safeguards (F2b)" do
    test "an upload of a masked credential file is refused at request time", ctx do
      b = start(ctx)
      w = dir(ctx, "out")
      File.write!(Path.join(w, ".netrc"), "machine x password y")

      assert {:error, msg} =
               Broker.request(b, "s", %{argv: ["scp", "-r", ".", "h.example:/x"], cwd: w, class: "upload", paths: [w]})

      assert msg =~ "masked credential"
      assert msg =~ ".netrc"
    end

    test "a clean upload asks with the local listing and size on the card", ctx do
      b = start(ctx)
      w = dir(ctx, "out")
      File.write!(Path.join(w, "r.txt"), "hello")

      assert {:ask, %{"body" => body}} =
               Broker.request(b, "s", %{argv: ["scp", "r.txt", "h.example:/x"], cwd: w, class: "upload", paths: [w]})

      assert body =~ "r.txt"
      assert body =~ "5 B"
    end
  end

  describe "publish backup ref (F2c)" do
    setup ctx do
      origin = Path.join(ctx.tmp_dir, "origin.git")
      File.mkdir_p!(origin)
      System.cmd("git", ["init", "-q", "--bare", "-b", "main"], cd: origin, env: @git_env)
      repo = dir(ctx, "repo")
      git(repo, ["init", "-q", "-b", "main"])
      File.write!(Path.join(repo, "a"), "1")
      git(repo, ["add", "."])
      git(repo, ["commit", "-q", "-m", "one"])
      git(repo, ["remote", "add", "origin", origin])
      git(repo, ["push", "-q", "origin", "main"])
      old = git(repo, ["rev-parse", "HEAD"])
      File.write!(Path.join(repo, "a"), "2")
      git(repo, ["commit", "-q", "-am", "two"])
      %{repo: repo, old: old}
    end

    test "a force push makes a backup ref first, and restoring it brings back the old tip", ctx do
      %{repo: repo, old: old} = ctx
      me = self()

      exec = fn argv, %{cwd: cwd} ->
        send(
          me,
          {:refs_at_run, git(cwd, ["for-each-ref", "--format=%(refname) %(objectname)", "refs/polianka-backup"])}
        )

        send(me, {:exec, argv, cwd})
        %{code: 0}
      end

      b = start(ctx, exec: exec)

      assert {:ask, %{"id" => id}} =
               Broker.request(b, "s", %{
                 argv: ["git", "push", "--force", "origin", "main"],
                 cwd: repo,
                 class: "publish",
                 paths: [repo]
               })

      Broker.approve(b, id, "manager")

      # The bound is wide on purpose: a loaded machine can stall the broker's git chain (fetch, rev-parse,
      # update-ref, up to 3 s each), so 5 s was too tight. A hung broker still fails here. The safeguard
      # map is checked first, so a backup error reaches the failure with its text, not as a bare timeout.
      assert_receive {:ev, "approval.delegated", %{broker: ^id, safeguard: safeguard}}, 30_000
      assert safeguard["error"] == nil, "the backup failed, so the push did not run: #{safeguard["error"]}"

      assert_receive {:refs_at_run, refs}, 30_000
      assert [ref, sha] = String.split(refs, " ")
      assert ref =~ ~r|^refs/polianka-backup/\d{8}T\d{6}Z/main$|
      assert sha == old

      assert %{"backups" => [%{"branch" => "main", "ref" => ^ref}]} = safeguard

      git(repo, ["branch", "restored", ref])
      assert git(repo, ["rev-parse", "restored"]) == old
    end

    test "a plain push makes no backup", ctx do
      b = start(ctx)

      assert {:ask, %{"id" => id}} =
               Broker.request(b, "s", %{
                 argv: ["git", "push", "origin", "main"],
                 cwd: ctx.repo,
                 class: "publish",
                 paths: [ctx.repo]
               })

      Broker.approve(b, id, "manager")
      assert_receive {:exec, _, _}, 5000
      assert git(ctx.repo, ["for-each-ref", "refs/polianka-backup"]) == ""
    end

    test "deleting a branch that does not exist makes no backup entry", ctx do
      b = start(ctx)

      assert {:ask, %{"id" => id}} =
               Broker.request(b, "s", %{
                 argv: ["git", "branch", "-D", "no-such-branch"],
                 cwd: ctx.repo,
                 class: "publish",
                 paths: [ctx.repo]
               })

      Broker.approve(b, id, "manager")
      assert_receive {:ev, "broker.ran", %{id: ^id, safeguard: sg}}, 5000
      assert sg["backups"] in [nil, []]
    end

    test "a backup that cannot be written stops the command", ctx do
      me = self()

      git = fn _dir, args ->
        send(me, {:git, args})
        if hd(args) == "update-ref", do: {:error, :denied}, else: {:ok, "abc123\n"}
      end

      rec = %{"class" => "publish", "argv" => ["git", "push", "--force", "origin", "main"], "cwd" => ctx.repo}
      sg = Polianka.Broker.Safeguard.before(rec, git: git)
      assert sg["error"] =~ "backup of main failed"
    end
  end
end
