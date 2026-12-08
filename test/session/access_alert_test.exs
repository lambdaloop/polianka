defmodule Polianka.Session.AccessAlertTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Polianka.Session.AccessAlert

  @access %{"write" => ["/work/topic/**", "/data/shared"], "data_write" => ["/vault/notes"]}

  defp bash(out), do: %{"name" => "bash", "input" => %{"command" => "x"}, "output" => out, "is_error" => true}

  describe "refused_paths/3" do
    test "a shell refusal on a path inside recorded write access is found" do
      ev = bash("touch: cannot touch '/work/topic/out/a.txt': Read-only file system")
      assert AccessAlert.refused_paths(ev, @access, "/work/topic") == ["/work/topic/out/a.txt"]
    end

    test "data_write entries and plain write entries both count" do
      assert AccessAlert.refused_paths(bash("/vault/notes/x.md: Permission denied"), @access, "/") == [
               "/vault/notes/x.md"
             ]

      assert AccessAlert.refused_paths(bash("open /data/shared: EROFS"), @access, "/") == ["/data/shared"]
    end

    test "a failed write tool resolves its relative path against the cwd" do
      ev = %{
        "name" => "write",
        "input" => %{"file_path" => "out/a.txt"},
        "error" => "EACCES: permission denied, open 'out/a.txt'"
      }

      assert AccessAlert.refused_paths(ev, @access, "/work/topic") == ["/work/topic/out/a.txt"]
    end

    test "a successful write whose content mentions EROFS is not an alert" do
      ev = %{
        "name" => "write",
        "input" => %{"file_path" => "/work/topic/report.md"},
        "output" =>
          "Created /work/topic/report.md (3 lines):\n1+ # Bugs\n2+ writes fail with EROFS: Read-only file system\n"
      }

      assert AccessAlert.refused_paths(ev, @access, "/") == []
      failed = %{ev | "output" => "Failed to write /work/topic/report.md: Read-only file system (os error 30)"}
      assert AccessAlert.refused_paths(failed, @access, "/") == ["/work/topic/report.md"]
    end

    test "a refusal outside recorded access is not an alert" do
      assert AccessAlert.refused_paths(bash("/etc/passwd: Permission denied"), @access, "/work/topic") == []
      assert AccessAlert.refused_paths(bash("/work/topic-other/a: Read-only file system"), @access, "/") == []
    end

    test "output without a refusal, or without recorded access, is ignored" do
      assert AccessAlert.refused_paths(bash("wrote /work/topic/a"), @access, "/") == []
      assert AccessAlert.refused_paths(bash("/work/topic/a: Read-only file system"), nil, "/") == []
      assert AccessAlert.refused_paths(bash("/work/topic/a: Read-only file system"), %{}, "/") == []
    end
  end

  describe "check/2" do
    test "alerts once per path and session" do
      d = %{id: "s-alert", cwd: "/work/topic", sandbox: %{access: @access, cwd: "/work/topic"}}
      ev = bash("touch: cannot touch '/work/topic/a': Read-only file system")

      log = capture_log(fn -> AccessAlert.check(d, ev) end)
      assert log =~ "access.erofs s-alert"
      assert Process.get({:erofs_alerted, "/work/topic/a"})
      assert capture_log(fn -> AccessAlert.check(d, ev) end) == ""
    end

    test "a session without a sandbox is skipped" do
      d = %{id: "s-none", cwd: "/work/topic", sandbox: nil}
      assert capture_log(fn -> AccessAlert.check(d, bash("/work/topic/a: Read-only file system")) end) == ""
    end
  end
end
