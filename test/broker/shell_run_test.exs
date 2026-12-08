defmodule Polianka.Broker.ShellRunTest do
  use ExUnit.Case, async: true
  alias Polianka.Broker.ShellRun

  @moduletag :tmp_dir

  describe "strict/1" do
    test "sh runs with -e so the first failing step ends the run" do
      assert ShellRun.strict(["sh", "-c", "a; b"]) == ["sh", "-e", "-c", "a; b"]
    end

    test "bash also turns on pipefail" do
      assert ShellRun.strict(["bash", "-c", "a | b"]) == ["bash", "-e", "-o", "pipefail", "-c", "a | b"]
    end

    test "a shell that already sets -e is left alone" do
      assert ShellRun.strict(["sh", "-ec", "a"]) == ["sh", "-ec", "a"]
      assert ShellRun.strict(["sh", "-e", "-c", "a"]) == ["sh", "-e", "-c", "a"]
    end

    test "a shell given by full path is matched by its basename" do
      assert ShellRun.strict(["/bin/sh", "-c", "a"]) == ["/bin/sh", "-e", "-c", "a"]
    end

    test "a script file run by sh gets the same flags" do
      assert ShellRun.strict(["sh", "gate.sh"]) == ["sh", "-e", "gate.sh"]
    end

    test "non-shell argv is untouched" do
      assert ShellRun.strict(["sbatch", "job.sh"]) == ["sbatch", "job.sh"]
    end
  end

  describe "detached/2" do
    test "refuses the reported detached gate launch", ctx do
      argv = ["sh", "-c", "setsid nohup sh gate.sh > log 2>&1 & echo started $!"]
      assert ShellRun.detached(argv, ctx.tmp_dir) =~ "detached"
    end

    test "refuses setsid as the program" do
      assert ShellRun.detached(["setsid", "sh", "gate.sh"], "/tmp") =~ "detached"
    end

    test "refuses a plain background job in a -c string" do
      assert ShellRun.detached(["sh", "-c", "sleep 100 & echo $!"], "/tmp") =~ "detached"
    end

    test "allows a foreground run with redirects and &&" do
      assert ShellRun.detached(["sh", "-c", "make > log 2>&1 && echo ok"], "/tmp") == nil
    end

    test "allows background jobs that are joined with wait" do
      assert ShellRun.detached(["sh", "-c", "sleep 1 & sleep 1 & wait"], "/tmp") == nil
    end

    test "a quoted ampersand is not a background job" do
      assert ShellRun.detached(["sh", "-c", "echo 'a & b'"], "/tmp") == nil
    end

    test "a script file under cwd is read for a background launch", ctx do
      File.write!(Path.join(ctx.tmp_dir, "gate.sh"), "setsid nohup sleep 9 &\n")
      assert ShellRun.detached(["sh", "gate.sh"], ctx.tmp_dir) =~ "detached"
    end

    test "non-shell argv is never detached" do
      assert ShellRun.detached(["sbatch", "job.sh"], "/tmp") == nil
    end
  end

  describe "stop_note/2" do
    test "says the run stopped at its first failing step, with the exit code" do
      note = ShellRun.stop_note(["sh", "-e", "-c", "echo start; false"], 1)
      assert note =~ "stopped at its first failing step (exit 1)"
    end

    test "adds nothing for a passing run, a timed-out run, or a non-shell argv" do
      assert ShellRun.stop_note(["sh", "-e", "-c", "echo ok"], 0) == ""
      assert ShellRun.stop_note(["sh", "-e", "-c", "sleep 9"], nil) == ""
      assert ShellRun.stop_note(["sbatch", "job.sh"], 1) == ""
    end
  end
end
