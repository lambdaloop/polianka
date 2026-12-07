defmodule Polianka.Watches.QuintWatchTest do
  # Replays Quint traces of test/watches/fixtures/watch_job.qnt through the real typed-watch code: each watchCheck
  # builds the job's output file, scans it (Scan), runs the check step (Step + Verdict) and records what the watch
  # said as the seen half of the "watch" record. The trace's watchSaid must match after every step.
  use ExUnit.Case, async: true

  alias Polianka.Records.Store
  alias Polianka.Test.QuintReplay, as: R
  alias Polianka.Watches.{Core, Scan, Step}

  @fixtures Path.expand("fixtures", __DIR__)

  @map %{
    actions: %{
      "jobStart" => &__MODULE__.job_start/1,
      "jobEnd" => &__MODULE__.none/1,
      "jobHang" => &__MODULE__.none/1,
      "watchBreak" => &__MODULE__.none/1,
      "idle" => &__MODULE__.none/1,
      "watchCheck" => &__MODULE__.watch_check/1
    },
    project: &__MODULE__.project/1,
    observe: &__MODULE__.read/1
  }

  @spec_ %{"name" => "j", "kind" => "lsf_job", "jobs" => [1], "wake" => "w"}

  def none(_), do: []

  def job_start(_),
    do: [{"session:s1", {:want, "watch", "w1", %{topic: "t1", owner: "node:t1", data: %{"spec" => @spec_}}}}]

  def watch_check(%{next: s}) do
    [{"node:t1", {:see, "watch", "w1", %{seen_version: 1, reason: said(s["jobSt"], s["jobOut"])}}}]
  end

  def project(s), do: %{said: if(s["watchSaid"] == "none", do: nil, else: s["watchSaid"])}

  def read(%{store: s}) do
    case Store.get(s, "watch", "w1", "seen") do
      nil -> %{said: nil}
      r -> %{said: r.reason}
    end
  end

  # What the real code says for a job in this model state.
  defp said(job, out) do
    dir = Path.join(System.tmp_dir!(), "qw_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    log = Path.join(dir, "job.log")
    File.write!(log, log_text(out))
    w = Core.new_watch(Core.normalize(Map.put(@spec_, "outputs", [log])), %{owner: "o", node: "o"}, 0, id: "w1")

    {line, t} =
      case job do
        "hung" -> {"jobs 1/1 finished: active=1 done=0 exit=0 lost=0", w["spec"]["max_runtime"] * 1000 + 1}
        "ended" -> {"jobs 1/1 finished: active=0 done=#{done(out)} exit=#{exits(out)} lost=0", 1000}
      end

    {lines, _} = Scan.lines([log], [dir], dir, nil, %{})
    File.rm_rf!(dir)
    step(w, Enum.join([line | lines], "\n"), t, 3)
  end

  defp step(_w, _out, _t, 0), do: "none"

  defp step(w, out, t, n) do
    {w, fx} = Step.run(w, %{result: %{exit: 0, stdout: out, stderr: "", ms: 1, error: false}}, t)

    case Enum.find(fx, &match?({:end, _, _, _}, &1)) do
      {:end, "done", _, _} -> "done"
      {:end, "failed", _, _} -> "failed"
      {:end, "expired", _, _} -> "deadline"
      nil -> step(w, out, t + 1000, n - 1)
    end
  end

  defp done("exit"), do: 0
  defp done(_), do: 1
  defp exits("exit"), do: 1
  defp exits(_), do: 0

  defp log_text("ok"), do: "epoch 1 loss 0.3\nSuccessfully completed.\n"

  defp log_text("marker"),
    do:
      "Traceback (most recent call last):\n  File \"t.py\", line 3\nValueError: bad\n" <>
        "Successfully completed.\ndone\n"

  defp log_text(_), do: "epoch 1\nExited with exit code 1.\n"

  setup do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    Polianka.Records.Sql.create!(db)
    %{store: {:conn, db}}
  end

  for name <- ~w(done marker exit hung) do
    test "replays the #{name} trace", %{store: store} do
      path = Path.join(@fixtures, "watch_job_#{unquote(name)}.itf.json")
      assert R.run(path, @map, %{store: store}) == :ok
    end
  end
end
