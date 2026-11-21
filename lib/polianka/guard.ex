defmodule Polianka.Guard do
  @moduledoc """
  Pure tool-gate decisions. Runs inside each session's own process, so one
  session's guard work never waits on another's. Hot-loadable: a new version of
  this module applies to the next call without reconnecting.
  """

  @version 1
  def version, do: @version

  @write_tools ~w(write edit multiedit apply_patch patch)

  @doc """
  Decide one gated call. Returns `:allow`, `{:block, reason}`, or
  `{:check_tracked, path}` when the decision needs a git lookup, which the
  session runs off its loop with a timeout (`decide_tracked/3` finishes it).
  """
  def decide(policy, tool, input, cwd) do
    cond do
      tool == "bash" -> bash(policy, input["command"] || "")
      tool in @write_tools -> write(policy, path_of(input), cwd)
      true -> :allow
    end
  end

  def decide_tracked(_policy, _path, tracked?) do
    if tracked? == :timeout, do: {:block, "tracked-file check timed out; the call was not run"}, else: :allow
  end

  defp bash(_policy, cmd) do
    cond do
      Regex.match?(~r/\bgit\s+push\b/, cmd) -> {:block, "git push needs Lili"}
      Regex.match?(~r/\brm\s+-rf\s+\/(\s|$)/, cmd) -> {:block, "refusing rm -rf /"}
      true -> :allow
    end
  end

  defp write(policy, nil, _cwd), do: if(policy[:writes], do: :allow, else: {:block, "no write access"})

  defp write(policy, path, cwd) do
    abs = Path.expand(path, cwd || "/")
    roots = policy[:writes] || []

    if Enum.any?(roots, &String.starts_with?(abs, &1)),
      do: {:check_tracked, abs},
      else: {:block, "#{abs} is outside this session's write access"}
  end

  defp path_of(input), do: input["file_path"] || input["path"] || input["file"]
end
