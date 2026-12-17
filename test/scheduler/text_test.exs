defmodule Polianka.Scheduler.TextTest do
  # under job_scheduler = "none" no agent-facing text names LSF, its commands or a lab login host
  use ExUnit.Case, async: false
  alias Polianka.Broker.ShellRun
  alias Polianka.Config

  @lsf ~r/\b(bsub|bjobs|bkill|bpeek|LSF|lsf_job|login[12]|janelia)\b/i

  setup do
    Config.put_test(:job_scheduler, "none")
    Config.put_test(:job_host_example, "")
  end

  defp texts do
    specs = Polianka.Tools.Defs.specs() |> Jason.encode!()

    [
      specs,
      inspect(Polianka.Access.routes(%{"job_hosts" => ["h1"]})),
      inspect(ShellRun.detached(["sh", "-c", "sleep 9 &"], "/tmp")),
      inspect(Polianka.Tools.Hub.AccessDelta.unknown_routes(["bsub"])),
      Polianka.Capture.Classifier.template()
    ]
  end

  test "tool specs, routes, refusals, hints and the capture template name no scheduler" do
    for t <- texts(), do: refute(t =~ @lsf, "LSF text left: " <> (Regex.run(@lsf, t) |> inspect()))
  end

  test "no placeholder is left unfilled under either scheduler" do
    for s <- ["none", "lsf"] do
      Config.put_test(:job_scheduler, s)
      for t <- texts(), do: refute(t =~ "{{job_", "placeholder left under #{s}")
    end
  end

  test "the lsf host example follows job_host_example" do
    Config.put_test(:job_scheduler, "lsf")
    Config.put_test(:job_host_example, "head.example.org")
    assert Polianka.Scheduler.sub("{{job_check}}") =~ "e.g. head.example.org"
    Config.put_test(:job_host_example, "")
    refute Polianka.Scheduler.sub("{{job_check}}") =~ "e.g."
  end
end
