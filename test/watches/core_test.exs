defmodule Polianka.Watches.CoreTest do
  use ExUnit.Case, async: true

  alias Polianka.Watches.Core

  test "error_hint names a refused sandbox, an unbuildable sandbox and a failed hub ssh, and nothing else" do
    assert Core.error_hint(
             "check not run: the owner's sandbox is unknown: the hub holds no runtime for session s1 (check exit null)"
           ) =~
             "could not find this session's sandbox"

    assert Core.error_hint("check not run: the owner's sandbox could not be built (no bwrap)") =~ "could not be built"
    assert Core.error_hint("jobs unknown: Host key verification failed.") =~ "ssh to the cluster login node failed"

    assert Core.error_hint("ssh: Could not resolve hostname login1.int.janelia.org") =~
             "ssh to the cluster login node failed"

    assert Core.error_hint("Permission denied (publickey,password).") =~ "ssh to the cluster login node failed"
    assert Core.error_hint("boom") == nil
    assert Core.error_hint("sh: squeue: command not found") == nil
    assert Core.error_hint(nil) == nil
  end

  test "the digest puts the hint on its own line so the wake shows the next step" do
    now = System.system_time(:millisecond)

    w = %{
      "name" => "du-recheck",
      "id" => "w_1",
      "created_at" => Core.iso(now - 120_000),
      "progress" => %{},
      "checks" => %{"count" => 3},
      "spec" => %{}
    }

    r = %{
      exit: nil,
      stdout: "",
      stderr: "check not run: the owner's sandbox is unknown: the hub holds no runtime (check exit null)",
      ms: 0,
      error: true
    }

    d = Core.digest(w, "error", r, "check failed to run 3 times: check not run", now, "s1")
    assert d =~ "\nHint: the hub could not find this session's sandbox"

    plain = Core.digest(w, "error", %{r | stderr: "boom"}, "check failed to run 3 times: boom", now, "s1")
    refute plain =~ "Hint:"
  end

  test "a near-flat progress fit leaves the ETA out instead of raising on a date past year 9999" do
    now = System.system_time(:millisecond)

    flat = [
      [Core.iso(now - 180_000), 33.3],
      [Core.iso(now - 120_000), 33.3],
      [Core.iso(now - 60_000), 33.3 + 1.0e-12]
    ]

    w = %{
      "name" => "flat-fit",
      "id" => "w_flat",
      "created_at" => Core.iso(now - 600_000),
      "progress" => %{"samples" => flat},
      "checks" => %{"count" => 4},
      "spec" => %{"progress" => %{"regex" => "(?<pct>[0-9.]+)%"}}
    }

    r = %{exit: 0, stdout: "33.3%\n", stderr: "", ms: 0, error: false}
    {w, _} = Core.update_progress(w, r, now)

    assert w["progress"]["pct"] == 33.3
    assert w["progress"]["eta"] == nil
  end
end
