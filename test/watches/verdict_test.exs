defmodule Polianka.Watches.VerdictTest do
  use ExUnit.Case, async: true
  alias Polianka.Watches.{Core, Scan, Step, Templates, Verdict}

  defp r(out), do: %{exit: 0, stdout: out, stderr: "", ms: 1, error: false}

  defp tmp do
    d = Path.join(System.tmp_dir!(), "wverdict_#{System.unique_integer([:positive])}")
    File.mkdir_p!(d)
    on_exit(fn -> File.rm_rf(d) end)
    d
  end

  describe "verdict (NoFalseDone)" do
    test "done only when all jobs finished cleanly and all outputs are clean" do
      ok = "jobs 2/2 finished: active=0 done=2 exit=0 lost=0"
      assert Verdict.decide(Verdict.parse(ok)) == :done
      assert Verdict.decide(Verdict.parse("jobs 1/2 finished: active=1 done=1 exit=0 lost=0")) == :running
      assert {:failed, _} = Verdict.decide(Verdict.parse("jobs 2/2 finished: active=0 done=1 exit=1 lost=0"))
      assert {:failed, _} = Verdict.decide(Verdict.parse("jobs 1/2 finished: active=1 done=0 exit=0 lost=1"))
      assert {:unknown, _} = Verdict.decide(Verdict.parse("jobs unknown: boom"))

      # DONE with a traceback in the output (a wrapper that ends with echo) is failed, not done
      tb = ok <> "\noutput /x/log: markers=1 first=\"Traceback (most recent call last):\""
      assert {:failed, why} = Verdict.decide(Verdict.parse(tb), 1)
      assert why =~ "failure marker"
      assert {:failed, _} = Verdict.decide(Verdict.parse(ok <> "\noutput /x/log: markers=missing"), 1)
      assert {:failed, _} = Verdict.decide(Verdict.parse(ok <> "\noutput /x/log: markers=refused (outside)"), 1)
      assert Verdict.decide(Verdict.parse(ok <> "\noutput /x/log: markers=0"), 1) == :done
      # an output still being scanned, or not scanned at all, never makes it done
      assert {:unknown, _} = Verdict.decide(Verdict.parse(ok <> "\noutput /x/log: markers=scanning (9 bytes read)"), 1)
      assert {:unknown, _} = Verdict.decide(Verdict.parse(ok), 1)
    end

    test "no output text, no job, or an unparseable check is never done" do
      for out <- ["", "jobs 0/0 finished: active=0 done=0 exit=0 lost=0", "garbage"] do
        refute Verdict.decide(Verdict.parse(out), 0) == :done
      end
    end
  end

  describe "scan" do
    test "counts failure markers incrementally and refuses paths outside the roots" do
      d = tmp()
      log = Path.join(d, "train.log")
      File.write!(log, "step 1/10\nstep 2/10\n")
      assert {["output " <> _ = l], st} = Scan.lines([log], [d], d, nil, %{})
      assert l =~ "markers=0"
      off = st[log]["offset"]
      File.write!(log, "Traceback (most recent call last):\nValueError: bad\n", [:append])
      {[l], st} = Scan.lines([log], [d], d, nil, st)
      assert l =~ "markers=2" and l =~ "Traceback"
      assert st[log]["offset"] > off

      assert {[l], _} = Scan.lines([Path.join(d, "nope")], [d], d, nil, %{})
      assert l =~ "markers=missing"
      other = tmp()
      File.write!(Path.join(other, "x"), "ok\n")
      assert {[l], _} = Scan.lines([Path.join(other, "x")], [d], d, nil, %{})
      assert l =~ "markers=refused"
      # owner folders unknown: no line (the verdict waits)
      assert {[], %{}} = Scan.lines([log], nil, d, nil, %{})
    end

    test "custom markers and rewritten files" do
      d = tmp()
      log = Path.join(d, "o.txt")
      File.write!(log, "all good\nloss=nan\n")
      {[l], st} = Scan.lines([log], [d], d, ["FATAL"], %{})
      assert l =~ "markers=0"
      File.write!(log, "FATAL\n")
      {[l], _} = Scan.lines([log], [d], d, ["FATAL"], st)
      assert l =~ "markers=1"
    end
  end

  describe "job kind through the step" do
    defp last({_w, fx}), do: List.last(fx)
    defp watch(spec), do: Core.new_watch(spec, %{owner: "o", node: "o"}, 0, id: "w_1")

    test "a typed job watch ends failed on DONE plus marker, even at the first check" do
      s = Core.normalize(%{name: "j", kind: "lsf_job", jobs: [1], outputs: ["/x/log"], wake: "w"})
      assert s["verdict"] == "job" and s["template"] == "lsf_job" and s["max_runtime"] == 3 * 86_400
      assert s["error_after"] == 2
      out = "jobs 1/1 finished: active=0 done=1 exit=0 lost=0\noutput /x/log: markers=1 first=\"Killed\""
      assert {:end, "failed", _, why} = last(Step.run(watch(s), %{result: r(out)}, 1_000))
      assert why =~ "marker"

      clean = "jobs 1/1 finished: active=0 done=1 exit=0 lost=0\noutput /x/log: markers=0"
      assert {:end, "done", _, _} = last(Step.run(watch(s), %{result: r(clean)}, 1_000))
      # an exit already present at registration is a failure (no baseline for typed jobs)
      ex = "jobs 1/1 finished: active=0 done=0 exit=1 lost=0"
      assert {:end, "failed", _, _} = last(Step.run(watch(s), %{result: r(ex)}, 1_000))
    end

    test "a plain job watch keeps the old query and verdict" do
      s = Core.normalize(%{name: "j", kind: "job", jobs: [7], wake: "w"})
      assert s["check"] =~ "-o 'jobid stat' 7"
      refute Map.has_key?(s, "verdict")
      assert s["max_runtime"] == 14 * 86_400
    end

    test "the check reads the exit code column" do
      s = Core.normalize(%{name: "j", kind: "lsf_job", jobs: [7], wake: "w"})
      assert s["check"] =~ "-o 'jobid stat exit_code' 7" and s["verdict"] == "job"
      awk = s["check"] |> String.split(" | ", parts: 2) |> List.last()
      run = fn input -> elem(System.cmd("bash", ["-c", "printf '#{input}' | #{awk}"], env: []), 0) end
      assert run.("7 DONE -\\n") =~ "active=0 done=1 exit=0 lost=0"
      assert run.("7 DONE 3\\n") =~ "active=0 done=0 exit=1 lost=0"
      assert run.("7 RUN -\\n") =~ "active=1"
    end
  end

  describe "templates" do
    test "fill the check, rules and deadline; explicit fields win" do
      o = Core.normalize(%{name: "o", kind: "outputs", paths: ["/a", "/b"], wake: "w"})
      assert o["check"] =~ "[ -e '/a' ]" and o["max_runtime"] == 86_400
      assert Core.cond_matches(o["done_when"], r("outputs 2/2 present"))
      refute Core.cond_matches(o["done_when"], r("outputs 1/2 present"))
      assert Core.side_effect_reason(o["check"]) == nil

      dl = Core.normalize(%{name: "d", kind: "download_copy", path: "/a", size: 100, wake: "w", max_runtime: "2h"})
      assert dl["max_runtime"] == 7200 and dl["stalled_when"]["log_path"] == "/a"

      lr = Core.normalize(%{name: "l", kind: "local_run", exit_file: "/r.exit", wake: "w"})
      assert Core.cond_matches(lr["fail_when"], r("exit code 2"))

      su = Core.normalize(%{name: "s", kind: "service_up", url: "http://localhost:8080/health", wake: "w"})
      assert su["max_runtime"] == 3600 and Core.side_effect_reason(su["check"]) == nil
      assert Core.cond_matches(su["done_when"], r("status 200"))

      tr = Core.normalize(%{name: "t", kind: "training_run", jobs: [5], log: "/l.log", wake: "w"})
      assert tr["outputs"] == ["/l.log"] and tr["max_runtime"] == 7 * 86_400 and tr["verdict"] == "job"

      assert_raise ArgumentError, ~r/session: the id/, fn ->
        Core.normalize(%{name: "w", kind: "wait_session", wake: "w"})
      end

      assert_raise ArgumentError, ~r/url/, fn ->
        Core.normalize(%{name: "s", kind: "service_up", url: "x'y", wake: "w"})
      end

      assert "lsf_job" in Templates.names()
    end

    test "hand checks keep the old 14 day deadline (templates set their own)" do
      s = Core.normalize(%{name: "h", check: "cat x", done_when: %{regex: "DONE"}, wake: "w"})
      assert s["max_runtime"] == 14 * 86_400
    end
  end

  describe "templates (J10)" do
    @tag :tmp_dir
    test "outputs: dir + glob + count, counted by the check", %{tmp_dir: dir} do
      o = Core.normalize(%{name: "o", kind: "outputs", dir: dir, glob: "*.h5", count: 2, wake: "w"})
      assert Core.side_effect_reason(o["check"]) == nil
      run = fn -> elem(System.cmd("bash", ["-c", o["check"]], env: []), 0) end
      File.write!(Path.join(dir, "a.h5"), "")
      File.write!(Path.join(dir, "a.txt"), "")
      refute Core.cond_matches(o["done_when"], r(run.()))
      assert run.() =~ "outputs 1/2 present"
      File.write!(Path.join(dir, "b.h5"), "")
      assert Core.cond_matches(o["done_when"], r(run.()))

      assert_raise ArgumentError, ~r/glob/, fn ->
        Core.normalize(%{name: "o", kind: "outputs", dir: dir, glob: "*; rm x", count: 2, wake: "w"})
      end
    end

    @tag :tmp_dir
    test "outputs with jobs: fewer files than count when the jobs ended is failed", %{tmp_dir: dir} do
      s = Core.normalize(%{name: "o", kind: "outputs", dir: dir, glob: "*.h5", count: 2, jobs: [3], wake: "w"})
      assert s["verdict"] == "job" and s["files"] == %{"dir" => dir, "glob" => "*.h5", "count" => 2}
      assert Verdict.want(s) == 1
      File.write!(Path.join(dir, "a.h5"), "")
      jobs = "jobs 1/1 finished: active=0 done=1 exit=0 lost=0\n"
      line = Scan.files_line(s["files"], [dir], dir)
      assert line == "files #{dir}/*.h5: 1/2"
      assert {:end, "failed", _, why} = last(Step.run(watch(s), %{result: r(jobs <> line)}, 1_000))
      assert why =~ "only 1/2"
      File.write!(Path.join(dir, "b.h5"), "")
      line = Scan.files_line(s["files"], [dir], dir)
      assert {:end, "done", _, _} = last(Step.run(watch(s), %{result: r(jobs <> line)}, 1_000))
      # no count line (owner folders unknown): never done
      refute match?({:end, "done", _, _}, last(Step.run(watch(s), %{result: r(jobs)}, 1_000)))
      assert Scan.files_line(s["files"], ["/elsewhere"], "/") =~ "refused"
    end

    @tag :tmp_dir
    test "training_run: ETA from the median step time, stalled at 3x it", %{tmp_dir: dir} do
      log = Path.join(dir, "train.log")
      s = Core.normalize(%{name: "t", kind: "training_run", jobs: [5], log: log, wake: "w"}, min_every: 1)
      assert s["stalled_when"]["step_median_x"] == 3
      running = r("jobs 0/1 finished: active=1 done=0 exit=0 lost=0")

      # steps 10, 20, 30, 40 of 100, one minute apart (6 s per step)
      # the watch process resolves the log inside the owner's folders (log.real); here it is given
      {w, _} =
        Enum.reduce(1..4, {put_in(watch(s), ["log", "real"], log), []}, fn i, {w, _} ->
          File.write!(log, "step #{i * 10}/100\n", [:append])
          Step.run(w, %{result: running, size: i}, i * 60_000)
        end)

      assert Core.step_median_ms(w["progress"]) == 6_000.0
      assert Core.parse_iso(w["progress"]["eta"]) == 4 * 60_000 + 60 * 6_000
      # 3x the median is 18 s, but never under a minute; log keeps growing, no new step
      {w2, fx} = Step.run(w, %{result: running, size: 5}, 4 * 60_000 + 30_000)
      refute Enum.any?(fx, &match?({:event, "stalled", _, _}, &1))
      {_w, fx} = Step.run(w2, %{result: running, size: 6}, 4 * 60_000 + 61_000)
      assert [{:event, "stalled", _, why}] = Enum.filter(fx, &match?({:event, "stalled", _, _}, &1))
      assert why =~ "no new step" and why =~ "3x the median"
    end

    test "wait_session: done when the other session reports done" do
      s = Core.normalize(%{name: "ws", kind: "wait_session", session: "s_other", wake: "w"})
      assert s["template"] == "wait_session" and s["max_runtime"] == 86_400
      assert Core.cond_matches(s["done_when"], r("session s_other: done\nall good"))
      refute Core.cond_matches(s["done_when"], r("session s_other: running"))
    end
  end
end
