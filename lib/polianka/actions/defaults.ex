defmodule Polianka.Actions.Defaults do
  @moduledoc """
  Default deps for `Polianka.Actions.Server`, as external function captures. External funs
  (`&Mod.fun/arity`) resolve by name at call time, so reloading the Server (or this module)
  never leaves a running job or the server holding a fun into purged code.
  """
  require Logger

  @doc "Publish a hub event for the session through the edge link (no-op without a link)."
  def emit(type, sid, payload, takeaway), do: Polianka.Broker.Glue.publish(sid, nil, type, payload || %{}, takeaway)
  def note(_sid, _text, _wake), do: :ok
  def manager_line(_sid, _text), do: :ok
  def post(_attrs, _sid), do: nil
  def restart_root(_sid, _why), do: :ok
  def who(_sid), do: nil
  @doc "Open grants from the edge projection of `grant.changed` events (`Polianka.Broker.Grants`)."
  def grants, do: Polianka.Broker.Grants.list()
  @doc "Open action grants for `topic`, in the `Decl.grant_covers?/6` view."
  def grants(topic), do: Polianka.Broker.Grants.action_grants(topic)
  @doc "Create a grant: a `grant.changed` hub event plus the edge projection; returns its id."
  def create_grant(attrs), do: Polianka.Broker.Glue.create_grant(attrs)
  def log(m), do: Logger.info(m)
  def now_ms, do: System.system_time(:millisecond)
  def env, do: Polianka.Actions.Runner.runner_env() |> Enum.to_list()

  @doc "git in `repo` with a hard timeout; `{stdout, exit_code}`, or `{\"\", :error}` when git cannot run or times out."
  def git(repo, args, timeout_ms \\ 2_000) do
    # Worktrees.Git: GIT_OPTIONAL_LOCKS=0 for reads, TERM-then-KILL on timeout, write lock
    case Polianka.Worktrees.Git.code(repo, args, timeout: timeout_ms, stderr: false) do
      {:ok, code, out} -> {out, code}
      # timeout or lock timeout: not an exit code, so callers can refuse instead of reading it as "not found"
      _ -> {"", :error}
    end
  rescue
    _ -> {"", :error}
  end

  def deps do
    %{
      emit: &__MODULE__.emit/4,
      note: &__MODULE__.note/3,
      manager_line: &__MODULE__.manager_line/2,
      post: &__MODULE__.post/2,
      restart_root: &__MODULE__.restart_root/2,
      who: &__MODULE__.who/1,
      grants: &__MODULE__.grants/0,
      create_grant: &__MODULE__.create_grant/1,
      log: &__MODULE__.log/1,
      exec: &Polianka.Actions.Runner.default_exec/2,
      sleep: &Process.sleep/1,
      now_ms: &__MODULE__.now_ms/0,
      env: &__MODULE__.env/0,
      known_repos: nil,
      git: &__MODULE__.git/2
    }
  end

  @doc "Drop deps that are anonymous funs of `mod` (stale after a reload) in favour of the defaults."
  def refresh(deps, mod) do
    fresh = deps()

    Map.new(Map.merge(fresh, deps || %{}), fn {k, f} ->
      if is_function(f) and Function.info(f, :type) == {:type, :local} and Function.info(f, :module) == {:module, mod},
        do: {k, fresh[k]},
        else: {k, f}
    end)
  end
end
