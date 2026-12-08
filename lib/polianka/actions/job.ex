defmodule Polianka.Actions.Job do
  @moduledoc """
  The process that runs one action. Kept tiny and stable on purpose: it is started by MFA
  (`spawn_link(Job, :run, [...])`), so no fun from `Polianka.Actions.Server` sits on its stack
  and a hot load of the Server cannot purge code it is executing. It reports back with
  `{:run_done, id, result}`. If it dies anyway, the Server reports the run as aborted with its
  state unknown (never as an ordinary failure, never re-run).
  """

  @doc "Run `decl` with `values`; `opts`: `log` (path), `header`, `cwd`, `env`, `exec`, `sleep`, `now`."
  def run(server, id, decl, values, opts) do
    sink = Polianka.Actions.Runner.log_sink(opts.log)
    sink.(opts.header)

    res =
      try do
        Polianka.Actions.Runner.run(decl, values, %{
          exec:
            Polianka.Actions.HubRelease.exec_for(decl, values, opts.exec,
              run: id,
              tool_req: opts[:hub_req],
              manager: opts[:manager],
              topic: opts[:topic]
            ),
          sleep: opts.sleep,
          now: opts.now,
          log: sink,
          cwd: opts.cwd,
          env: opts.env
        })
      rescue
        e ->
          sink.("runner error: #{Exception.message(e)}")
          %{ok: false, outcome: "failed", failed_at: "run", steps: [], previous_ref: nil, ms: 0}
      end

    send(server, {:run_done, id, res})
  end
end
