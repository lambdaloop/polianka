defmodule Polianka.Watches.StepTest do
  use ExUnit.Case, async: true
  alias Polianka.Watches.{Core, Step}

  defp r(out, exit \\ 0), do: %{exit: exit, stdout: out, stderr: "", ms: 1, error: false}
  defp err(msg), do: %{exit: nil, stdout: "", stderr: msg, ms: 1, error: true}

  defp watch(extra \\ %{}) do
    s =
      Core.normalize(
        Map.merge(
          %{
            name: "s",
            check: "x",
            done_when: %{regex: "DONE"},
            fail_when: %{regex: "Traceback"},
            wake: "w",
            max_runtime: "2h"
          },
          extra
        )
      )

    Core.new_watch(s, %{owner: "o", node: "o"}, 0, id: "w_1")
  end

  defp kinds(fx), do: Enum.map(fx, fn t -> elem(t, 0) end)

  # a watch past its registration dry run: the dry run's output is the fail baseline
  defp armed(extra \\ %{}) do
    {w, _} = Step.run(watch(extra), %{result: r("step")}, 0)
    w
  end

  test "done, failed, still running: one observation each" do
    for {out, want} <- [{"all DONE", [{:end, "done"}]}, {"Traceback DONE", [{:end, "failed"}]}, {"step 5", []}] do
      {w, fx} = Step.run(armed(), %{result: r(out)}, 1000)
      assert Enum.map(fx, fn {:end, s, _, _} -> {:end, s} end) == want
      assert w["checks"]["count"] == 2 and w["checks"]["next_at"] == 1000 + w["spec"]["every"] * 1000
    end
  end

  test "fail_when text already in the registration check stays armed, a later match fails" do
    {w, fx} = Step.run(watch(), %{result: r("Traceback old\nstep")}, 0)
    assert fx == [] and w["state"] == "armed"
    assert w["checks"]["fail_base"] == %{Integer.to_string(:erlang.phash2("Traceback old", 4_294_967_296)) => 1}

    {w, fx} = Step.run(w, %{result: r("Traceback old\nstep 2")}, 1000)
    assert fx == [] and w["state"] == "armed"

    {_, fx} = Step.run(w, %{result: r("Traceback old\nTraceback new")}, 2000)
    assert [{:end, "failed", _, "regex matched: \"Traceback new\""}] = fx
  end

  test "a repeated stale line fails only past its baseline count" do
    {w, _} = Step.run(watch(), %{result: r("Traceback a")}, 0)
    {w, fx} = Step.run(w, %{result: r("Traceback a")}, 1000)
    assert fx == []
    {_, fx} = Step.run(w, %{result: r("Traceback a\nTraceback a")}, 2000)
    assert [{:end, "failed", _, _}] = fx
  end

  test "an exit_code fail rule still fires on the registration check" do
    {_, fx} = Step.run(watch(%{fail_when: %{exit_code: 2}}), %{result: r("x", 2)}, 0)
    assert [{:end, "failed", _, _}] = fx
  end

  test "errors back off, alert once at the third, recover with one effect" do
    w = watch()
    {w, fx1} = Step.run(w, %{result: err("boom")}, 1000)
    {w, fx2} = Step.run(w, %{result: err("boom")}, 2000)
    {w, fx3} = Step.run(w, %{result: err("boom")}, 3000)
    {w, fx4} = Step.run(w, %{result: err("boom")}, 4000)
    assert {fx1, fx2, kinds(fx3), fx4} == {[], [], [:event], []}
    assert [{:event, "error", _, "check failed to run 3 times: boom"}] = fx3
    assert w["checks"]["backoff_s"] > w["spec"]["every"]
    {w, fx} = Step.run(w, %{result: r("step")}, 5000)
    assert fx == [{:recovered}] and w["checks"]["backoff_s"] == 0
  end

  test "near limit then expiry, also while erroring" do
    w = watch()
    {w, fx} = Step.run(w, %{result: r("step")}, 2 * 3600_000 - 20 * 60_000)
    assert [{:event, "near_limit", nil, _}] = fx
    {_, fx} = Step.run(w, %{result: err("x")}, 2 * 3600_000)
    assert [{:end, "expired", nil, "max_runtime 2h00m reached"}] = fx
  end

  test "stall uses the observed size and wants it only when the watch goes on" do
    w = watch(%{stalled_when: %{no_log_growth: "10m"}, check: "tail -1 /x/log"})
    assert Step.wants(w, r("step"), 0) == [:size]
    assert Step.wants(w, r("DONE"), 0) == []
    {w, []} = Step.run(w, %{result: r("a"), size: 10}, 1000)
    {w, []} = Step.run(w, %{result: r("a"), size: 10}, 5 * 60_000)
    {w, fx} = Step.run(w, %{result: r("a"), size: 10}, 12 * 60_000)
    assert [{:event, "stalled", _, "no log growth for " <> _}] = fx
    {_, fx} = Step.run(w, %{result: r("a"), size: 11}, 13 * 60_000)
    assert fx == []
  end

  test "idle waits out its grace, then fires after the metric stays below for the window" do
    w = watch(%{idle_when: %{cmd: "echo 1", threshold: 5, below: true, for: "10m", every: "1m"}})
    g = 1800_000
    assert Step.wants(w, r("x"), 0) == []
    assert Step.wants(w, r("x"), g) == [:idle]
    {w, []} = Step.run(w, %{result: r("x"), idle: r("1")}, g)
    assert Step.wants(w, r("x"), g + 1000) == []
    {_, fx} = Step.run(w, %{result: r("x"), idle: r("1")}, g + 11 * 60_000)
    assert [{:event, "idle", _, "metric 1.0 < 5 for " <> _}] = fx
  end
end
