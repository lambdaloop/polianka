defmodule Polianka.Access.AuditNotifyTest do
  use ExUnit.Case, async: true
  alias Polianka.Root.AuditScan

  def sink(pid, a, b, c), do: send(pid, {:emit, a, b, c})
  def sink(pid, a, b, c, d), do: send(pid, {:notify, a, b, c, d})

  setup do
    repo = Path.join(System.tmp_dir!(), "audit-notify-#{System.unique_integer([:positive])}")
    File.mkdir_p!(repo)
    git = fn args -> {_, 0} = System.cmd("git", ["-C", repo | args], stderr_to_stdout: true) end
    git.(["init", "-q"])
    git.(["config", "user.email", "t@t"])
    git.(["config", "user.name", "t"])
    File.write!(Path.join(repo, "a.txt"), "1\n")
    git.(["add", "."])
    git.(["commit", "-qm", "init"])
    on_exit(fn -> File.rm_rf(repo) end)
    {:ok, repo: repo}
  end

  test "an unauthorized change tells each suspect via polianka.audit", %{repo: repo} do
    File.write!(Path.join(repo, "a.txt"), "2\n")
    me = self()

    sessions = [
      %{"id" => "s1", "name" => "one", "write" => ["src/**"]},
      %{"id" => "s2", "name" => "two", "write" => []}
    ]

    o = %{
      repo: repo,
      swap: fn _ -> [] end,
      sessions: sessions,
      suspect_sids: ["s1"],
      root_sid: "root",
      now: 1_700_000_000_000,
      emit: {__MODULE__, :sink, [me]},
      notify: {__MODULE__, :sink, [me]}
    }

    assert {:ok, _, ask} = AuditScan.scan(o)
    assert_receive {:emit, "ask.created", "s1", _}
    assert_receive {:notify, "s1", "polianka.audit", text, %{"ask" => id, "paths" => ["a.txt"]}}
    assert id == ask["id"]
    assert text =~ "outside your access: a.txt" and text =~ "hub_worktree" and text =~ "(ask #{id})"
    refute_receive {:notify, "s2", _, _, _}
  end

  test "a change nobody is suspected of raises no card, the patch is still saved (case 12)", %{repo: repo} do
    File.write!(Path.join(repo, "a.txt"), "3\n")

    o = %{
      repo: repo,
      swap: fn _ -> [] end,
      sessions: [%{"id" => "s1", "name" => "one", "write" => []}],
      suspect_sids: ["root"],
      root_sid: "root",
      now: 1_700_000_000_000,
      emit: {__MODULE__, :sink, [self()]},
      notify: {__MODULE__, :sink, [self()]}
    }

    assert {:ok, _, nil} = AuditScan.scan(o)
    refute_receive {:emit, "ask.created", _, _}
    assert [_] = Path.wildcard(Path.join(repo, "dev/guards/*.patch"))
  end

  test "message falls back to pending without an ask id" do
    assert AuditScan.message(["x"], nil) =~ "(ask pending)"
  end
end
