defmodule Polianka.WatchesTest do
  use ExUnit.Case, async: true
  alias Polianka.Watches
  alias Polianka.Watches.Core
  alias Polianka.Watches.Digest

  defp r(out, exit \\ 0), do: %{exit: exit, stdout: out, stderr: "", ms: 1, error: false}

  describe "core" do
    test "parse_duration" do
      assert Core.parse_duration("5m", 0) == 300
      assert Core.parse_duration("1.5h", 0) == 5400.0
      assert Core.parse_duration(nil, 60) == 60
      assert_raise ArgumentError, fn -> Core.parse_duration("soon", 1) end
    end

    test "normalize refuses a digest whose counters or tail_lines would crash the watch at its end" do
      base = %{name: "a", check: "x", done_when: %{regex: "DONE"}, wake: "w"}

      assert_raise ArgumentError, ~r/log_counters.oom: not a valid regex/, fn ->
        Core.normalize(Map.put(base, :digest, %{log_counters: %{oom: "("}}))
      end

      assert_raise ArgumentError, ~r/log_counters: a map/, fn ->
        Core.normalize(Map.put(base, :digest, %{log_counters: "x"}))
      end

      assert_raise ArgumentError, ~r/tail_lines/, fn -> Core.normalize(Map.put(base, :digest, %{tail_lines: "20"})) end
      assert %{"digest" => _} = Core.normalize(Map.put(base, :digest, %{log_counters: %{oom: "oom"}, tail_lines: 5}))

      # an already stored bad spec no longer crashes the digest
      w = %{"spec" => %{"digest" => %{"log_counters" => %{"a" => "(", "b" => "x"}, "tail_lines" => "9"}}}
      assert Digest.log_part(w, "l1\nx\nl3") =~ "l1"
      assert Digest.log_counts(w, "x\nx") == "b=2"
    end

    test "normalize validates and fills" do
      s = Core.normalize(%{name: "train", check: "cat log", done_when: %{regex: "DONE"}, wake: "look", every: "1m"})
      assert s["every"] == 60 and s["timeout"] == 60 and s["guard"] == "default"
      assert "done" in s["wake_on"]
      assert_raise ArgumentError, ~r/name/, fn -> Core.normalize(%{name: "Bad Name"}) end

      assert_raise ArgumentError, ~r/every: at least/, fn ->
        Core.normalize(%{name: "a", check: "x", done_when: %{}, wake: "w", every: 5})
      end

      assert_raise ArgumentError, ~r/check_has_side_effects/, fn ->
        Core.normalize(%{name: "a", check: "rm -rf x", done_when: %{}, wake: "w"})
      end
    end

    test "a done or fail regex that matches empty output is refused" do
      assert_raise ArgumentError, ~r/fail_when.regex "" matches empty output/, fn ->
        Core.normalize(%{name: "a", check: "x", done_when: %{regex: "DONE"}, fail_when: %{regex: ""}, wake: "w"})
      end

      assert_raise ArgumentError, ~r/done_when.regex/, fn ->
        Core.normalize(%{name: "a", check: "x", done_when: %{regex: "(ok)?"}, wake: "w"})
      end

      assert %{"name" => "a"} = Core.normalize(%{name: "a", check: "x", done_when: %{regex: "^ok$"}, wake: "w"})
    end

    test "kind job and kind timer fill the check and rules" do
      s =
        Core.normalize(%{
          name: "j",
          kind: "job",
          jobs: ["155417294", 155_417_295],
          host: "login1.int.janelia.org",
          wake: "w"
        })

      assert s["check"] =~
               ~s(ssh -o BatchMode=yes -o ConnectTimeout=20 login1.int.janelia.org "bjobs -a -noheader -o 'jobid stat' 155417294 155417295 2>&1")

      assert Core.side_effect_reason(s["check"]) == nil
      assert Core.cond_matches(s["done_when"], r("jobs 2/2 finished: active=0 done=2 exit=0 lost=0"))
      refute Core.cond_matches(s["done_when"], r("jobs 1/2 finished: active=1 done=1 exit=0 lost=0"))
      assert Core.cond_matches(s["fail_when"], r("jobs 2/2 finished: active=0 done=1 exit=1 lost=0"))
      assert s["every"] == 120

      assert_raise ArgumentError, ~r/jobs:/, fn ->
        Core.normalize(%{name: "j", kind: "job", jobs: ["1; rm -rf ~"], wake: "w"})
      end

      assert_raise ArgumentError, ~r/host:/, fn ->
        Core.normalize(%{name: "j", kind: "job", jobs: [1], host: "a b", wake: "w"})
      end

      t = Core.normalize(%{name: "t", kind: "timer", in: "30m", wake: "w"})
      assert t["check"] =~ ~r/^test "\$\(date \+%s\)" -ge \d+ && echo "timer due"/
      assert Core.cond_matches(t["done_when"], r("timer due"))
      refute Core.cond_matches(t["done_when"], r("timer waiting until 2026"))
      assert t["max_runtime"] >= 1800 + 3600 - 5
      assert_raise ArgumentError, ~r/timer:/, fn -> Core.normalize(%{name: "t", kind: "timer", wake: "w"}) end
      assert_raise ArgumentError, ~r/kind:/, fn -> Core.normalize(%{name: "t", kind: "nope", wake: "w"}) end
    end

    test "kind file: present, contains and exit-code files, run through bash" do
      d = Path.join(System.tmp_dir!(), "wfile_#{System.unique_integer([:positive])}")
      File.mkdir_p!(d)
      on_exit(fn -> File.rm_rf(d) end)
      f = Path.join(d, "run.exit")

      sh = fn s ->
        {out, _} = System.cmd("bash", ["-c", s["check"]])
        %{exit: 0, stdout: out, stderr: "", ms: 1, error: false}
      end

      state = fn s ->
        o = sh.(s)

        cond do
          s["fail_when"] && Core.cond_matches(s["fail_when"], o) -> :failed
          Core.cond_matches(s["done_when"], o) -> :done
          true -> :waiting
        end
      end

      plain = Core.normalize(%{name: "f", kind: "file", path: f, wake: "w"})
      ex = Core.normalize(%{name: "f", kind: "file", path: f, exit_code: true, wake: "w"})
      has = Core.normalize(%{name: "f", kind: "file", path: f, contains: "^all \\d+ epochs done", wake: "w"})
      assert Enum.map([plain, ex, has], state) == [:waiting, :waiting, :waiting]
      File.write!(f, "0\n")
      assert Enum.map([plain, ex, has], state) == [:done, :done, :waiting]
      File.write!(f, "137\n")
      assert state.(ex) == :failed
      File.write!(f, "log\nall 12 epochs done\n")
      assert state.(has) == :done

      assert_raise ArgumentError, ~r/path:/, fn ->
        Core.normalize(%{name: "f", kind: "file", path: "a'b", wake: "w"})
      end
    end

    test "side effects" do
      assert Core.side_effect_reason("squeue -u me") == nil
      assert Core.side_effect_reason("cat x > /tmp/y") == nil
      assert Core.side_effect_reason("echo hi > out.txt") =~ "redirect"
      assert Core.side_effect_reason("sbatch job.sh") =~ "compute_submit"
    end

    test "cond_matches" do
      assert Core.cond_matches(%{"regex" => "DONE"}, r("all DONE")) =~ "regex matched"
      assert Core.cond_matches(%{"exit_code" => [1]}, r("", 1)) == "exit code 1"
      assert Core.cond_matches(%{"json" => %{"path" => "$.state", "equals" => "ok"}}, r(~s({"state":"ok"}))) =~ "json"
      assert Core.cond_matches(%{"regex" => "DONE"}, r("running")) == nil
    end

    test "progress emits on 5% steps" do
      s =
        Core.normalize(%{
          name: "p",
          check: "x",
          done_when: %{regex: "Z"},
          wake: "w",
          progress: %{regex: "(?<pct>\\d+)%", source: "check"}
        })

      w = Core.new_watch(s, %{owner: "o", node: "o"}, 0, id: "w_1")
      {w, e} = Core.update_progress(w, r("10%"), 1000)
      assert {%{"pct" => 10}, "watch p: 10%"} = e
      {w, e} = Core.update_progress(w, r("12%"), 2000)
      assert e == nil
      {_, e} = Core.update_progress(w, r("20%"), 3000)
      assert {%{"pct" => 20}, _} = e
    end

    test "clean redacts secrets" do
      assert Core.clean("token=abcdefghijklmnopqrstuvwxyz0123") =~ "[redacted]"
    end
  end

  defp start(cfg) do
    name = :"wh_#{System.unique_integer([:positive])}"
    me = self()

    base = %{
      emit: fn t, n, p, tk -> send(me, {:emit, t, n, p, tk}) end,
      wake: fn o, text, d, mode ->
        send(me, {:wake, o, text, d, mode})
        :delivered
      end,
      batch_ms: 20,
      min_every: 1
    }

    start_supervised!({Watches, name: name, cfg: Map.merge(base, cfg)})
    name
  end

  defp script(outs) do
    {:ok, a} = Agent.start_link(fn -> outs end)

    fn _cmd, _cwd, _t, _env ->
      Agent.get_and_update(a, fn
        [x] -> {x, [x]}
        [x | rest] -> {x, rest}
      end)
    end
  end

  @spec_ %{
    name: "job",
    check: "squeue",
    done_when: %{regex: "DONE"},
    fail_when: %{regex: "FAILED"},
    wake: "check results",
    every: 1
  }

  test "register runs a first check and reports" do
    hub = start(%{run: script([r("RUNNING")])})
    assert {:ok, text, d} = Watches.register(hub, @spec_, %{owner: "s1", node: "s1"})
    assert text =~ ~s("job" armed: every 1s, first check exit 0 → "RUNNING")
    assert d["first_check"]["matched"] == false
    assert_receive {:emit, "watch.registered", "s1", %{"name" => "job"}, nil}
    assert {:error, "name_taken" <> _} = Watches.register(hub, @spec_, %{owner: "s1", node: "s1"})
    assert [%{"name" => "job"}] = Watches.list(hub)
  end

  test "register warns when the check command is broken or fail_when fires at once" do
    hub =
      start(%{run: script([%{exit: 127, stdout: "", stderr: "sh: squeue: command not found", ms: 1, error: false}])})

    {:ok, text, d} = Watches.register(hub, @spec_, %{owner: "s1", node: "s1"})
    assert text =~ "check command looks broken (exit 127"
    assert [_ | _] = d["warnings"]

    hub = start(%{run: script([r("job FAILED", 2)])})

    {:ok, text, %{"first_check" => %{"matched" => true}}} =
      Watches.register(hub, %{@spec_ | name: "j2", fail_when: %{exit_code: 2}}, %{owner: "s1", node: "s1"})

    assert text =~ "fail_when matched on the very first check"
    assert Watches.list(hub) == []
  end

  test "register keeps a watch armed when fail_when matches output already there" do
    hub = start(%{run: script([r("job FAILED earlier")])})

    {:ok, text, d} = Watches.register(hub, @spec_, %{owner: "s1", node: "s1"})
    assert d["first_check"]["matched"] == false
    assert text =~ "already in the output at registration"
    assert [%{"name" => "job", "state" => "armed"}] = Watches.list(hub)

    {:ok, _} = Watches.check_now(hub, "job")
    assert %{"state" => "armed"} = Watches.get(hub, "job")
  end

  test "register explains a refused sandbox and a failed hub ssh instead of calling the command broken" do
    refused = %{
      exit: nil,
      stdout: "",
      stderr:
        "check not run: the owner's sandbox is unknown: the hub holds no runtime for session s1 (check exit null)\n",
      ms: 0,
      error: true
    }

    hub = start(%{run: script([refused])})
    {:ok, text, d} = Watches.register(hub, @spec_, %{owner: "s1", node: "s1"})
    assert text =~ "could not find this session's sandbox"
    refute text =~ "looks broken"
    assert [_] = d["warnings"]

    ssh = %{exit: 255, stdout: "", stderr: "jobs unknown: Host key verification failed.\n", ms: 1, error: false}
    hub = start(%{run: script([ssh])})
    {:ok, text, _} = Watches.register(hub, %{@spec_ | name: "j3"}, %{owner: "s1", node: "s1"})
    assert text =~ "ssh to the cluster login node failed"
    refute text =~ "looks broken"
  end

  test "done ends the watch and wakes the owner" do
    hub = start(%{run: script([r("RUNNING"), r("all DONE")])})
    {:ok, _, _} = Watches.register(hub, @spec_, %{owner: "s1", node: "s1"})
    assert_receive {:emit, "watch.event", "s1", %{"kind" => "done"}, "watch job: done — regex matched" <> _}, 3000
    assert_receive {:wake, "s1", text, %{"kinds" => ["done"]}, :followUp}, 1000
    assert text =~ "DONE after"
    assert text =~ ~s(Your wake note: "check results")
    Process.sleep(50)
    assert Watches.list(hub) == []
  end

  test "failures trip the advisory guard; success clears it" do
    hub = start(%{run: script([r("FAILED", 2)])})

    for i <- 1..3 do
      {:ok, _, %{"first_check" => %{"matched" => true}}} =
        Watches.register(hub, %{@spec_ | name: "j#{i}", fail_when: %{exit_code: 2}}, %{owner: "s1", node: "s1"})
    end

    assert_receive {:emit, "watch.guard", _, %{"state" => "tripped", "kind" => "advisory"}, _}
    assert_receive {:wake, "s1", _, _, :steer}, 1000
    assert %{"default" => %{"state" => "tripped"}} = Watches.guards(hub)
    Watches.reset_guard(hub, "default")
    assert %{"default" => %{"state" => "ok"}} = Watches.guards(hub)
  end

  test "check errors back off and alert after 3" do
    err = %{exit: 127, stdout: "", stderr: "nope", ms: 1, error: true}
    hub = start(%{run: script([err])})
    {:ok, _, _} = Watches.register(hub, @spec_, %{owner: "s1", node: "s1"})
    for _ <- 1..2, do: {:ok, _} = Watches.check_now(hub, "job")
    assert_receive {:emit, "watch.event", _, %{"kind" => "error"}, _}
    w = Watches.get(hub, "job")
    assert w["alerts"]["error"]["consecutive"] == 3
    assert w["checks"]["backoff_s"] >= 1
  end

  test "an erroring check still expires at max_runtime (TS 24c06ab)" do
    err = %{exit: 127, stdout: "", stderr: "nope", ms: 1, error: true}
    {:ok, clock} = Agent.start_link(fn -> System.system_time(:millisecond) end)
    hub = start(%{run: script([r("RUNNING"), err]), now: fn -> Agent.get(clock, & &1) end})
    {:ok, _, _} = Watches.register(hub, Map.put(@spec_, :max_runtime, "1h"), %{owner: "s1", node: "s1"})
    Agent.update(clock, &(&1 + 2 * 3_600_000))
    Watches.check_now(hub, "job")
    assert_receive {:emit, "watch.event", "s1", %{"kind" => "expired"}, _}, 2000
  end

  test "web watch_ctl clears a hard-stopped guard" do
    me = self()
    hub = start(%{run: script([r("FAILED", 2)]), hard_stop: fn g, _ -> send(me, {:hard, g}) end})

    for i <- 1..9 do
      {:ok, _, _} =
        Watches.register(hub, %{@spec_ | name: "h#{i}", fail_when: %{exit_code: 2}}, %{owner: "s1", node: "s1"})
    end

    assert_receive {:hard, "default"}, 2000
    assert %{"default" => %{"state" => "tripped", "kind" => "hard"}} = Watches.guards(hub)
    assert {:ok, "ok"} = Watches.ctl(hub, %{"op" => "reset_guard", "guard" => "default"}, nil)

    assert %{"default" => %{"state" => "ok", "kind" => "advisory", "reset" => %{"by" => "human", "via" => "web"}}} =
             Watches.guards(hub)

    assert {:error, _} = Watches.ctl(hub, %{"op" => "nope"}, nil)
  end

  test "a watch ends with its owner session unless on_owner_end is keep" do
    hub = start(%{run: script([r("RUNNING")])})
    {:ok, _, _} = Watches.register(hub, @spec_, %{owner: "s1", node: "s1"})

    {:ok, _, _} =
      Watches.register(hub, Map.merge(@spec_, %{name: "kept", on_owner_end: "keep"}), %{owner: "s1", node: "s1"})

    {:ok, _, _} = Watches.register(hub, %{@spec_ | name: "other"}, %{owner: "s2", node: "s2"})
    Watches.owner_ended(hub, "s1", "completed")

    assert_receive {:emit, "watch.removed", "s1", %{"reason" => "owner session completed", "by" => "system"},
                    "watch job removed"},
                   1000

    Process.sleep(50)
    assert Watches.list(hub) |> Enum.map(& &1["name"]) |> Enum.sort() == ["kept", "other"]

    assert_raise ArgumentError, ~r/on_owner_end/, fn ->
      Core.normalize(Map.merge(@spec_, %{every: 60, on_owner_end: "x"}))
    end
  end

  test "edit and unregister" do
    hub = start(%{run: script([r("x")])})
    {:ok, _, _} = Watches.register(hub, @spec_, %{owner: "s1", node: "s1"})
    assert {:ok, w} = Watches.edit(hub, "job", %{every: 30, check: "rm x"})
    assert w["spec"]["every"] == 30 and w["spec"]["check"] == "squeue"
    assert {:ok, %{"state" => "removed"}} = Watches.unregister(hub, "job", "no longer needed")
    assert_receive {:emit, "watch.removed", "s1", %{"reason" => "no longer needed"}, _}
    assert Watches.list(hub) == []
  end

  test "archive pauses a topic's watches and unarchive resumes them" do
    hub = start(%{run: script([r("x")])})
    assert {:ok, _, _} = Watches.register(hub, @spec_, %{owner: "s1", node: "s1"})
    assert_receive {:emit, "watch.registered", "s1", %{"name" => "job"}, nil}

    Watches.topic_pause(hub, true, "topic_archived")
    assert_receive {:emit, "watch.registered", "s1", %{"paused_by" => "topic_archived"}, nil}
    assert %{"paused_by" => "topic_archived"} = Watches.get(hub, "job")

    Watches.topic_pause(hub, false, "topic_archived")
    assert_receive {:emit, "watch.registered", "s1", %{"name" => "job"} = w, nil}
    refute Map.has_key?(w, "paused_by")
    refute Map.has_key?(Watches.get(hub, "job"), "paused_by")
  end

  test "a paused hub keeps its buffered wakes until it is resumed" do
    st = %{paused: true, wake_buf: %{"s1" => %{items: [:wake]}}}
    assert Polianka.Watches.Hub.Wakes.flush(st, "s1") == st
  end

  test "restore rearms armed rows from the projection" do
    hub = start(%{run: script([r("x")])})
    spec = Core.normalize(@spec_, min_every: 1)

    row = %{
      "id" => "w_old",
      "name" => "job",
      "owner" => "s1",
      "spec" => JSON.encode!(spec),
      "state" => "armed",
      "created_at" => Core.iso(System.system_time(:millisecond))
    }

    assert {:ok, 1} = Watches.restore(hub, [row, %{row | "id" => "w_done", "state" => "done"}], [])
    assert %{"id" => "w_old"} = Watches.get(hub, "job")
  end

  defp legacy_row(id, name, spec, extra \\ %{}) do
    now = Core.iso(System.system_time(:millisecond))

    Map.merge(
      %{
        "id" => id,
        "name" => name,
        "owner" => "s1",
        "spec" => JSON.encode!(spec),
        "state" => "armed",
        "created_at" => now
      },
      extra
    )
  end

  test "restore converts a pre-v3 (TS-era) row into a running v3 watch with the same id, owner and name" do
    hub = start(%{run: script([r("RUNNING")])})
    ts = %{"check" => "squeue", "every" => 120, "timeout" => 600, "done_when" => %{"regex" => "DONE"}, "wake" => "look"}
    assert {:ok, 1} = Watches.restore(hub, [legacy_row("w_ts", "r4merge-eval", ts)], [])
    assert %{started: 1, converted: 1, closed: 0, failed: 0} = Watches.carryover(hub)
    assert_receive {:emit, "watch.registered", "s1", %{"id" => "w_ts", "spec" => %{"v" => 3}}, _}

    assert [%{"id" => "w_ts", "owner" => "s1", "name" => "r4merge-eval", "spec" => %{"v" => 3, "check" => "squeue"}}] =
             Watches.list(hub)

    assert Watches.list_text(hub) =~ "r4merge-eval"
  end

  test "carryover does not count the time the hub was down against max_runtime" do
    spec = Core.normalize(%{@spec_ | every: 60}, min_every: 15) |> Map.put("v", 3)
    max = spec["max_runtime"]
    now = System.system_time(:millisecond)
    created = now - (max + 100) * 1000

    ckpt = fn down_s -> JSON.encode!(%{"at" => now - down_s * 1000}) end
    row = fn extra -> Map.merge(legacy_row("w_dn", "down", spec, %{"created_at" => Core.iso(created)}), extra) end

    # down for max+50 s: only 50 s of runtime were used
    assert {:ok, _w, false} = Core.carryover(row.(%{"checkpoint" => ckpt.(max + 50)}), now)
    # no checkpoint (no recorded downtime): ran past its max_runtime
    assert {:close, _w, "it ran past its max_runtime" <> _} = Core.carryover(row.(%{}), now)
  end

  test "restore closes unconvertible or expired rows visibly instead of leaving them armed" do
    hub = start(%{run: script([r("x")])})
    good = Core.normalize(@spec_, min_every: 1)

    rows = [
      legacy_row("w_bad", "nocheck", %{"every" => 60}),
      legacy_row("w_old", "ancient", good, %{"created_at" => Core.iso(0)}),
      legacy_row("w_orphan", "orphan", good, %{"owner" => nil}),
      legacy_row("w_ok", "job", good),
      legacy_row("w_dup", "job", good, %{"created_at" => Core.iso(System.system_time(:millisecond) + 1)})
    ]

    assert {:ok, 1} = Watches.restore(hub, rows, [])
    c = Watches.carryover(hub)
    assert %{started: 1, converted: 0, closed: 4, failed: 0} = c
    assert Enum.sort(c.ids.closed) == ~w(w_bad w_dup w_old w_orphan)

    for id <- ~w(w_bad w_dup w_old w_orphan) do
      assert_receive {:emit, "watch.removed", _,
                      %{"watch" => ^id, "reason" => "closed at hub restart: " <> _, "by" => "system"}, _}
    end

    assert_receive {:wake, "s1", text, _, _}, 1000
    assert text =~ "closed at hub restart"

    # the hub's listing (hub_watches) equals what the projection keeps armed (Jobs): every armed input row is
    # either listed or removed
    removed = MapSet.new(c.ids.closed)
    still_armed = rows |> Enum.map(& &1["id"]) |> Enum.reject(&MapSet.member?(removed, &1))
    assert Enum.map(Watches.list(hub), & &1["id"]) == still_armed
  end
end
