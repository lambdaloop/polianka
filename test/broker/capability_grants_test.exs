defmodule Polianka.Broker.CapabilityGrantsTest do
  @moduledoc """
  Grants name capabilities, not command strings: wrappers are looked through, gh and hf map to a remote,
  the scheduler family is one jobs capability per host, reads need no grant, and no credential is stored.
  """
  use ExUnit.Case, async: true
  alias Polianka.Broker
  alias Polianka.Broker.{Creds, GrantArgs, Grants}

  @moduletag :tmp_dir

  @token_url "https://git:SECRETTOKEN123@git.overleaf.com/5f1e2d3c4b5a69788899aabb"
  @clean_url "https://git.overleaf.com/5f1e2d3c4b5a69788899aabb"

  defp req(class, argv), do: %{"class" => class, "argv" => argv, "cwd" => "/tmp"}
  defp granted?(grants, class, argv), do: Broker.granted?(grants, req(class, argv))

  describe "unwrap" do
    test "env, nohup, time, exec and sh -c are looked through, nested" do
      assert GrantArgs.unwrap(["env", "LANG=C", "git", "push"]) == ["git", "push"]
      assert GrantArgs.unwrap(["nohup", "bsub", "x"]) == ["bsub", "x"]
      assert GrantArgs.unwrap(["time", "-p", "gh", "pr", "view"]) == ["gh", "pr", "view"]
      assert GrantArgs.unwrap(["exec", "git", "push"]) == ["git", "push"]

      assert GrantArgs.unwrap(["bash", "-c", "env LANG=C nohup git push origin main"]) == [
               "git",
               "push",
               "origin",
               "main"
             ]

      assert GrantArgs.unwrap(["sh", "-c", "exec scp a h:/x"]) == ["scp", "a", "h:/x"]
      assert GrantArgs.unwrap(["sh", "-c", "LANG=C hf upload me/m ."]) == ["hf", "upload", "me/m", "."]
    end

    test "an assignment that runs or redirects something keeps the wrapper (so it matches no grant)" do
      for a <- [
            "GIT_SSH_COMMAND=touch /tmp/x",
            "LD_PRELOAD=/x.so",
            "PATH=/x",
            "HF_ENDPOINT=https://evil",
            "GH_HOST=evil"
          ] do
        argv = ["env", a, "git", "push"]
        assert GrantArgs.unwrap(argv) == argv, a
        assert GrantArgs.unwrap(["sh", "-c", a <> " git push"]) == ["sh", "-c", a <> " git push"]
      end

      assert GrantArgs.unwrap(["env", "-i", "git", "push"]) == ["env", "-i", "git", "push"]

      assert GrantArgs.unwrap(["/tmp/agent/env", "LANG=C", "git", "push"]) == [
               "/tmp/agent/env",
               "LANG=C",
               "git",
               "push"
             ]

      assert GrantArgs.unwrap(["sh", "-c", "git push; rm -rf x"]) == ["sh", "-c", "git push; rm -rf x"]
    end
  end

  describe "read-only requests need no grant" do
    test "git fetch, ls-remote and clone; gh views, lists and GET api; hf download" do
      for {class, argv} <- [
            {"publish", ["git", "fetch", "origin"]},
            {"publish", ["git", "-C", "/tmp/r", "ls-remote", "https://github.com/o/r"]},
            {"publish", ["git", "clone", @token_url, "x"]},
            {"publish", ["sh", "-c", "env LANG=C git fetch --all"]},
            {"publish", ["gh", "repo", "view", "o/r"]},
            {"publish", ["gh", "pr", "view", "12", "--json", "state"]},
            {"publish", ["gh", "pr", "list", "-R", "o/r"]},
            {"publish", ["gh", "issue", "view", "3"]},
            {"publish", ["gh", "api", "repos/o/r/pulls/3"]},
            {"upload", ["hf", "download", "me/model"]},
            {"jobs", ["bjobs", "-a"]},
            {"jobs", ["ssh", "login1", "bpeek 123"]},
            {"jobs", ["ssh", "login2", "env LANG=C bqueues"]},
            {"jobs", ["squeue", "-u", "me"]}
          ] do
        assert granted?([], class, argv), inspect(argv)
      end
    end

    test "anything that writes still needs a grant" do
      for {class, argv} <- [
            {"publish", ["git", "push", "origin", "main"]},
            {"publish", ["git", "-c", "core.sshCommand=touch /tmp/x", "fetch"]},
            {"publish", ["git", "clone", "--config", "core.sshCommand=x", "u"]},
            {"publish", ["git", "fetch", "--upload-pack=touch /tmp/x", "origin"]},
            {"publish", ["gh", "pr", "create", "--fill"]},
            {"publish", ["gh", "pr", "merge", "3"]},
            {"publish", ["gh", "repo", "delete", "o/r"]},
            {"publish", ["gh", "api", "-X", "POST", "repos/o/r/issues"]},
            {"publish", ["gh", "api", "repos/o/r/issues", "-f", "title=x"]},
            {"upload", ["hf", "upload", "me/model", "."]},
            {"jobs", ["bsub", "x"]},
            {"jobs", ["ssh", "login1", "bkill 1"]},
            {"jobs", ["ssh", "login1", "bjobs; rm -rf x"]},
            {"jobs", ["ssh", "-o", "ProxyCommand=touch /tmp/x", "login1", "bjobs"]},
            {"jobs", ["sbatch", "job.sh"]},
            {"jobs", ["scancel", "5"]}
          ] do
        refute granted?([], class, argv), inspect(argv)
      end
    end
  end

  describe "publish: gh and git share one remote" do
    @grant [%{class: "publish", pattern: "https://github.com/o/r"}]

    test "gh write calls to the granted repo are covered, other repos and destructive calls are not" do
      assert granted?(@grant, "publish", ["gh", "pr", "create", "-R", "o/r", "--fill"])
      assert granted?(@grant, "publish", ["gh", "issue", "comment", "--repo=o/r", "1", "-b", "x"])
      assert granted?(@grant, "publish", ["env", "LANG=C", "gh", "pr", "merge", "-R", "o/r", "3"])
      assert granted?(@grant, "publish", ["gh", "api", "-X", "POST", "repos/o/r/issues/1/comments", "-f", "body=x"])
      refute granted?(@grant, "publish", ["gh", "pr", "create", "-R", "o/other"])
      refute granted?(@grant, "publish", ["gh", "pr", "merge", "-R", "o/r", "3", "--delete-branch"])
      refute granted?(@grant, "publish", ["gh", "repo", "delete", "o/r", "--yes"])
      refute granted?(@grant, "publish", ["gh", "api", "-X", "DELETE", "repos/o/r/git/refs/heads/x"])
      refute granted?(@grant, "publish", ["gh", "pr", "create", "-R", "o/r", "--hostname", "evil"])
    end

    test "the key of a gh call is the repo url; the same remote in another spelling matches" do
      assert Broker.grant_key(req("publish", ["gh", "pr", "create", "-R", "o/r"])) == "https://github.com/o/r"

      assert Broker.grant_key(req("publish", ["gh", "api", "repos/o/r/issues", "-X", "POST"])) ==
               "https://github.com/o/r"

      ssh = [%{class: "publish", pattern: "git@github.com:o/r.git"}]
      assert granted?(ssh, "publish", ["gh", "pr", "create", "-R", "o/r"])
    end

    test "a git push to a wrapped remote url is covered by the stripped pattern", ctx do
      git = Path.join(ctx.tmp_dir, "r")
      File.mkdir_p!(git)
      grant = [%{class: "publish", pattern: @clean_url}]

      push = ["env", "LANG=C", "nohup", "git", "push", @token_url, "main"]
      assert granted?(grant, "publish", push)
      assert Broker.grant_key(%{"class" => "publish", "argv" => push, "cwd" => git}) == @clean_url
      refute granted?(grant, "publish", ["git", "push", "https://git.overleaf.com/other", "main"])
    end
  end

  describe "upload: hf maps to huggingface.co" do
    test "the key names the repo, options that take a value are not the repo" do
      assert Broker.grant_key(req("upload", ["hf", "upload", "--repo-type", "dataset", "me/ds", "./x"])) ==
               "huggingface.co/me/ds"

      assert Broker.grant_key(req("upload", ["env", "LANG=C", "hf", "upload", "me/model", "."])) ==
               "huggingface.co/me/model"
    end

    test "a host-only or org grant covers the repos under it, wrapped or not" do
      org = [%{class: "upload", pattern: "huggingface.co/ai-hhmi"}]
      assert granted?(org, "upload", ["hf", "upload", "ai-hhmi/model", "."])
      assert granted?(org, "upload", ["sh", "-c", "nohup hf upload ai-hhmi/model ./ckpt"])
      refute granted?(org, "upload", ["hf", "upload", "ai-hhmi-evil/model", "."])
      refute granted?(org, "upload", ["hf", "upload", "me/model", "."])
      assert granted?([%{class: "upload", pattern: "huggingface.co"}], "upload", ["hf", "upload", "me/model", "."])
    end

    test "user:token@ in an upload url is not part of the host" do
      assert Broker.upload_dest(["curl", "-T", "f", "https://me:tok@up.example.com/a"]) == "https://up.example.com"
      grant = [%{class: "upload", pattern: "https://up.example.com"}]
      assert granted?(grant, "upload", ["curl", "-T", "f", "https://me:tok@up.example.com/a"])
    end
  end

  describe "jobs: the scheduler family is one capability per host" do
    @jobs [%{class: "jobs", pattern: "login1: bsub"}]

    test "a grant for one scheduler program covers the family on that host only" do
      for prog <- ~w(bsub bjobs bkill bmod sbatch scancel squeue) do
        assert granted?(@jobs, "jobs", ["ssh", "login1", prog <> " x"]), prog
      end

      refute granted?(@jobs, "jobs", ["ssh", "login2", "sbatch x"])
      refute granted?(@jobs, "jobs", ["ssh", "login1", "python x.py"])

      assert Broker.grant_key(req("jobs", ["ssh", "login1", "sbatch x"])) ==
               Broker.grant_key(req("jobs", ["ssh", "login1", "bkill 1"]))
    end

    test "env, nohup and sh -c around the remote or local command are looked through" do
      assert granted?(@jobs, "jobs", ["ssh", "login1", "env LANG=C bsub -J x python a.py"])
      assert granted?(@jobs, "jobs", ["ssh", "login1", "nohup bsub x"])
      assert granted?(@jobs, "jobs", ["ssh", "login1", "sh -c 'bsub x'"])
      assert granted?([%{class: "jobs", pattern: "local: bsub"}], "jobs", ["env", "LANG=C", "sbatch", "j.sh"])
      refute granted?(@jobs, "jobs", ["ssh", "login1", "env LD_PRELOAD=/x.so bsub x"])
      refute granted?(@jobs, "jobs", ["ssh", "login1", "bash -c 'bsub x; rm y'"])
    end

    test "a wrapper program is never covered by a program list" do
      sh = [%{class: "jobs", pattern: "local: sh"}]
      refute granted?(sh, "jobs", ["sh", "-c", "bsub x; rm -rf y"])
      refute granted?(sh, "jobs", ["sh", "-c", "echo hi > /tmp/f"])
    end
  end

  describe "credentials never reach a stored pattern or a card" do
    test "strip removes userinfo and secret parameters" do
      assert Creds.strip(@token_url) == @clean_url
      assert Creds.strip("https://tok@github.com/o/r.git") == "https://github.com/o/r.git"
      assert Creds.strip("ssh://git:tok@host/o/r") == "ssh://host/o/r"
      assert Creds.strip("ssh://git@host/o/r") == "ssh://git@host/o/r"
      assert Creds.strip("https://h/p?token=abc&x=1") == "https://h/p?x=1"
      assert Creds.strip("https://h/p?access_token=abc") == "https://h/p"
      assert Creds.strip("login1: bsub bjobs") == "login1: bsub bjobs"
    end

    test "redact_argv hides auth headers and token options on a card" do
      argv = ["curl", "-H", "Authorization: Bearer abc", "--token", "xyz", "-u", "me:pw", @token_url]
      shown = Creds.redact_argv(argv)

      assert shown == [
               "curl",
               "-H",
               "Authorization: <redacted>",
               "--token",
               "<redacted>",
               "-u",
               "<redacted>",
               @clean_url
             ]

      card =
        Broker.card("br1", "s", %{
          "argv" => ["git", "push", @token_url, "main"],
          "cwd" => "/tmp",
          "paths" => [],
          "reason" => ""
        })

      refute inspect(card) =~ "SECRETTOKEN123"
      assert card["takeaway"] =~ "git.overleaf.com"
    end

    test "created_payload stores the stripped pattern" do
      p = Grants.created_payload(%{"class" => "publish", "pattern" => @token_url, "topic" => "t"})
      assert p["scope"]["pattern"] == @clean_url
    end

    test "loaded and restored grant rows are rewritten, and still match a request that carries the token", ctx do
      path = Path.join(ctx.tmp_dir, "broker_grants.json")

      row = fn id ->
        %{
          "id" => id,
          "state" => "open",
          "class" => "publish",
          "topic" => "paper",
          "scope" => %{"topic" => "paper", "pattern" => @token_url},
          "fields" => %{"scope" => %{"pattern" => @token_url}, "pattern" => @token_url},
          "pattern" => @token_url
        }
      end

      stored = fn p -> inspect(Polianka.Persist.get(:broker_grants, p)) end

      Grants.restore([row.("g1"), row.("g2")], path)
      refute stored.(path) =~ "SECRETTOKEN123"

      # an old cache written before the fix is cleaned when it is read, and again on its next write
      old = Path.join(ctx.tmp_dir, "old_grants.json")
      File.write!(old, JSON.encode!(%{"old" => row.("old")}))
      assert Grants.load(old)["old"]["pattern"] == @clean_url
      assert stored.(old) =~ "SECRETTOKEN123"
      Grants.restore([row.("g3")], old)
      refute stored.(old) =~ "SECRETTOKEN123"
      assert Grants.load(old)["old"]["scope"]["pattern"] == @clean_url

      [g | _] = Grants.list(path) |> Enum.filter(&(&1["id"] == "g1"))
      grants = [%{class: "publish", pattern: g["pattern"]}]
      assert g["pattern"] == @clean_url
      assert granted?(grants, "publish", ["git", "push", @token_url, "main"])
      assert granted?(grants, "publish", ["git", "push", @clean_url, "main"])
      # a row that still carries the token (an unmigrated copy) matches too
      assert granted?([%{class: "publish", pattern: @token_url}], "publish", ["git", "push", @clean_url, "main"])
    end
  end

  describe "the broker" do
    test "a read-only request runs at once, a writing one asks", ctx do
      name = __MODULE__

      {:ok, pid} =
        Broker.start_link(
          name: name,
          data_dir: Path.join(ctx.tmp_dir, "data"),
          home: ctx.tmp_dir,
          writable_roots: [ctx.tmp_dir],
          deliver: fn _, _ -> :ok end,
          exec: fn _, _ -> %{code: 0} end
        )

      on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
      cwd = ctx.tmp_dir

      assert {:run, _} = Broker.request(name, "s", %{argv: ["git", "fetch", "origin"], cwd: cwd, class: "publish"})
      assert {:run, _} = Broker.request(name, "s", %{argv: ["gh", "pr", "view", "1"], cwd: cwd, class: "publish"})
      assert {:run, _} = Broker.request(name, "s", %{argv: ["hf", "download", "me/m"], cwd: cwd, class: "publish"})
      assert {:run, _} = Broker.request(name, "s", %{argv: ["ssh", "login1", "bjobs"], cwd: cwd, class: "jobs"})

      assert {:ask, spec} = Broker.request(name, "s", %{argv: ["git", "push", @token_url], cwd: cwd, class: "publish"})
      refute inspect(spec) =~ "SECRETTOKEN123"
      assert {:ask, _} = Broker.request(name, "s", %{argv: ["gh", "pr", "create"], cwd: cwd, class: "publish"})
      assert {:ask, _} = Broker.request(name, "s", %{argv: ["ssh", "login1", "bsub x"], cwd: cwd, class: "jobs"})
    end
  end
end
