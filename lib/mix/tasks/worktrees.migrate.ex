defmodule Mix.Tasks.Worktrees.Migrate do
  @shortdoc "Move first-layout var/worktrees trees (pe/<session>) into dev/worktrees on polianka/wt/<topic>/"
  @moduledoc """
  `mix worktrees.migrate --repo PATH --topic TOPIC [--apply]`

  Lists the first-layout trees of the repo and what would happen to each (landed and clean: removed, else moved and
  renamed). Without `--apply` nothing changes. Run it once per repo before deploying the build that no longer reads
  the old layout. See `Polianka.Worktrees.Migrate`.
  """
  use Mix.Task

  @impl true
  def run(args) do
    {o, _, _} = OptionParser.parse(args, strict: [repo: :string, topic: :string, apply: :boolean])
    repo = o[:repo] || Mix.raise("usage: mix worktrees.migrate --repo PATH --topic TOPIC [--apply]")
    topic = o[:topic] || Mix.raise("--topic is required: the topic the moved trees belong to")
    Mix.Task.run("app.config")
    Application.ensure_all_started(:telemetry)

    for {s, r} <- Polianka.Worktrees.Migrate.run(repo, topic, o[:apply] == true) do
      Mix.shell().info("#{s.action} #{s.path} (#{s.branch}) -> #{s.to_branch}: #{inspect(r)} (#{s.reason})")
    end

    :ok
  end
end
