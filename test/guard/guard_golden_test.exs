defmodule Polianka.GuardGoldenTest do
  # Write-tool cases ported from polianka/ext/test/guards.test.ts (D51/D54/D56,
  # "access: data writes"), against the same fake world.
  use ExUnit.Case, async: true
  alias Polianka.Guard
  alias Polianka.Guard.Policy

  @repo "/repo"
  @files ~w(/data/existing.csv /data/meta.json /repo/src/x.py /repo/src/y.py /repo/README.md /repo/notes.local.txt
            /repo/dev/notes.md /repo/dev/sessions/s1/notes/a.md /repo/dev/draft.md /repo/dev/worktrees/x/src/a.py
            /repo/dev/worktrees/x/.git /repo/dev/worktrees/y/src/a.py /tmp/x/f /repo/.pi/skills/s/SKILL.md /repo/.pi/hub.json)
  @dirs ~w(/ /data /data/raw /nrs /nrs/data /repo /repo/src /repo/dev /repo/dev/sessions /repo/dev/sessions/s1
           /repo/dev/worktrees /repo/dev/worktrees/x /repo/dev/worktrees/x/src /repo/dev/scratch /home /home/u /tmp /tmp/x
           /repo/.git /repo/.pi /repo/.pi/skills)
  @links %{"/repo/dev/scratch/link" => "/data/raw"}

  defp fs do
    exists = MapSet.new(@files ++ @dirs)

    %{
      realpath: fn p ->
        Enum.find_value(@links, fn {l, t} ->
          if p == l or String.starts_with?(p, l <> "/"), do: t <> String.replace_prefix(p, l, "")
        end) ||
          if(MapSet.member?(exists, p), do: p)
      end
    }
  end

  defp pol(access, layout \\ %{}),
    do:
      Policy.from_access(
        Map.merge(%{write: [], data_write: [], commit: false, network: "on", jobs: false}, access),
        Map.merge(%{repo: @repo, home: "/home/u", tmp: "/tmp", mounts: ["/nrs"], scratch: ["dev/scratch/**"]}, layout)
      )

  @research %{}
  @b %{write: ["src/x.py", "notebooks/**"], commit: true, network: "hub-only", data_write: ["/data/out/**"]}
  @all %{write: ["**"], commit: true}
  @wt %{write: ["dev/worktrees/x/**"]}

  defp wr(path, access, tool \\ "write", layout \\ %{}),
    do: Guard.decide(pol(access, layout), tool, %{"path" => path, "content" => "x"}, @repo, fs())

  defp allowed?(:allow), do: true
  defp allowed?({:check_tracked, _}), do: true
  defp allowed?(_), do: false

  defp reason!({:block, r}), do: r
  defp reason!(other), do: flunk("expected a block, got #{inspect(other)}")

  test "research template: in-repo code is blocked with the access summary and a request hint" do
    r = reason!(wr("src/x.py", @research, "edit"))
    assert r =~ "outside your access (read-only · network: on · jobs: off)"
    assert r =~ ~s(hub_access_request{add:{write:["src/**"]}})
    assert reason!(wr("notes.local.txt", @research, "edit")) =~ ~s(write:["notes.local.txt"])
    assert reason!(wr("/data/out.csv", @research)) =~ ~s(data_write:["/data/**"])
  end

  test "dev/ is the topic's state: only polianka's tools write it" do
    assert reason!(wr("dev/notes.md", @research)) =~ "only polianka's tools write it"
    assert reason!(wr("dev/notes.md", @all)) =~ "only polianka's tools write it", "** never reaches dev/"
  end

  test "the root (manager) is not access-checked here" do
    assert wr("notes.local.txt", @research, "edit", %{root: true}) == :allow
  end

  test "a wider spec allows exactly its globs" do
    assert {:check_tracked, "/repo/src/x.py"} = wr("src/x.py", @b, "edit")
    assert allowed?(wr("notebooks/a/b.ipynb", @b))

    assert reason!(wr("src/y.py", @b, "edit")) =~
             "outside your access (write: src/x.py, notebooks/** · network: hub-only"

    assert wr("/data/out/run1/x.csv", @b) == :allow
    assert reason!(wr("/data/other.csv", @b)) =~ "outside your access"

    assert reason!(wr("/data2/x.csv", %{data_write: ["/data/**"]})) =~ "outside your access",
           "/data2 is not inside /data"
  end

  test "whole checkout: never .git internals, skills or .pi" do
    assert allowed?(wr("README.md", @all, "edit"))
    assert reason!(wr(".git/config", @all)) =~ "protected"
    assert reason!(wr(".pi/skills/s/SKILL.md", @all, "edit")) =~ "protected"
    assert reason!(wr(".pi/skills/x/SKILL.md", @research)) =~ "protected"
    assert reason!(wr("lib/node_modules/a.js", @all)) =~ "protected"
  end

  test "mode does not matter: the access spec decides" do
    assert reason!(wr("src/x.py", %{jobs: true}, "edit")) =~ "outside your access"
    assert allowed?(wr("src/x.py", %{write: ["src/**"], network: "off"}, "edit"))
  end

  test "worktrees are writable only when listed in the writes; their .git never" do
    assert reason!(wr("dev/worktrees/x/src/a.py", @research, "edit")) =~ "only polianka's tools"
    assert allowed?(wr("dev/worktrees/x/src/a.py", @wt, "edit"))
    assert allowed?(wr("dev/worktrees/x/src/new.py", @wt))
    assert reason!(wr("dev/worktrees/x/.git", @wt)) =~ "protected"
    assert reason!(wr("dev/worktrees/y/src/a.py", @wt)) =~ "only polianka's tools"
  end

  test "always-writable zones: private tmp and the session scratch" do
    assert wr("/tmp/x/y", @research) == :allow
    assert wr("dev/scratch/z", @research) == :allow
    assert wr("/tmp/../repo/src/x.py", @research) |> reason!() =~ "outside your access", ".. is normalized first"
  end

  test "a symlink out of a writable dir resolves and is checked at its target" do
    r = reason!(wr("dev/scratch/link/x.csv", @research))
    assert r =~ "/repo/dev/scratch/link/x.csv resolves to /data/raw/x.csv"
    assert r =~ ~s(data_write:["/data/raw/**"])
    assert wr("dev/scratch/link/x.csv", %{data_write: ["/data/raw/**"]}) == :allow
  end

  test "data writes: granted dirs only, by path segments" do
    assert reason!(wr("/nrs/data/converted/a.mp4", @research)) =~ ~s(data_write:["/nrs/data/converted/**"])
    assert wr("/nrs/data/converted/a.mp4", %{data_write: ["/nrs/data/converted/**"]}) == :allow

    assert wr("/nrs/data/converted/a.mp4", %{data_write: ["/nrs/data/converted"]}) == :allow,
           "a bare dir means everything under it"
  end

  test "home and relative paths expand before the check; a missing path blocks" do
    assert reason!(wr("~/x.txt", @research)) =~ "/home/u/x.txt is outside"
    assert Guard.decide(pol(@research), "write", %{"content" => "x"}, @repo, fs()) == {:block, "write without a path"}
    assert Guard.decide(pol(@research), "read", %{"path" => "/etc/x"}, @repo, fs()) == :allow
  end

  test "J38: apply_patch is decided per file it touches" do
    env = "*** Begin Patch\n*** Update File: src/x.py\n@@\n-a\n+b\n*** Add File: notebooks/n.py\n+x\n*** End Patch"
    assert Guard.patch_targets(env) == ["src/x.py", "notebooks/n.py"]
    assert Guard.patch_targets("--- a/old.py\n+++ b/new.py\n@@") == ["new.py", "old.py"]
    assert Guard.patch_targets("--- /dev/null\n+++ b/n.py\n") == ["n.py"]
    ap = fn text, access -> Guard.decide(pol(access), "apply_patch", %{"patch_text" => text}, @repo, fs()) end
    assert allowed?(ap.(env, @b))
    assert {:block, r} = ap.(env <> "\n*** Delete File: src/y.py", @b)
    assert r =~ "src/y.py"
    assert {:block, "[polianka] Not run: no file paths" <> _} = ap.("hello", @b)
  end

  test "tracked-file check fails closed on timeout" do
    assert {:block, _} = Guard.decide_tracked(pol(@all), "/repo/src/x.py", :timeout)
    assert Guard.decide_tracked(pol(@all), "/repo/src/x.py", true) == :allow
  end
end
