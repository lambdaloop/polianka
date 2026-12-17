alias Polianka.Watches.Core

w = fn s ->
  Core.normalize(Map.merge(%{"name" => "j", "wake" => "w"}, s))
  |> Map.take(["check", "done_when", "fail_when", "progress", "every", "verdict", "outputs", "max_runtime", "kind"])
end

words = ~r/bsub|bjobs|bkill|LSF|lsf|janelia|login\d|cluster|squeue|sbatch/

strs = fn f, x ->
  case x do
    m when is_map(m) -> Enum.flat_map(Enum.sort(m), fn {_, v} -> f.(f, v) end)
    l when is_list(l) -> Enum.flat_map(l, &f.(f, &1))
    b when is_binary(b) -> if b =~ words, do: [b], else: []
    _ -> []
  end
end

g = %{
  job_programs: Polianka.Access.job_patterns(%{"job_hosts" => ["login1.int.janelia.org", "h2: python", "*"]}),
  kill_local: Polianka.Broker.JobKill.kill_argv(["bsub", "-J", "x", "run.sh"], ["11", "12"]),
  kill_ssh: Polianka.Broker.JobKill.kill_argv(["ssh", "-o", "BatchMode=yes", "login1", "bsub run.sh"], ["11"]),
  status_local: Polianka.Broker.JobKill.status_argv(["bsub", "x"], ["11"]),
  status_ssh: Polianka.Broker.JobKill.status_argv(["ssh", "login1", "bsub", "x"], ["11", "12"]),
  watch_plain: w.(%{"kind" => "job", "jobs" => ["123", "124[1-3]"]}),
  watch_host: w.(%{"kind" => "job", "jobs" => ["123"], "host" => "login1.int.janelia.org"}),
  watch_typed: w.(%{"kind" => "lsf_job", "jobs" => ["123"], "host" => "login2"}),
  watch_outputs: w.(%{"kind" => "job", "jobs" => ["9"], "outputs" => ["/tmp/a.log"]}),
  routes: Polianka.Access.routes(%{"job_hosts" => ["login1.int.janelia.org"]}),
  detached: Polianka.Broker.ShellRun.detached(["sh", "-c", "sleep 9 &"], "/tmp"),
  unknown: Polianka.Tools.Hub.AccessDelta.unknown_routes(["bsub"]),
  capture_template: Polianka.Capture.Classifier.template(),
  spec_strings: strs.(strs, Polianka.Tools.Defs.specs())
}

File.write!("tmp/lsf_golden.term", :erlang.term_to_binary(g))
IO.puts(inspect(g, limit: :infinity, printable_limit: :infinity, width: 140))
