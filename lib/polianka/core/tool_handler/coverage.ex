defmodule Polianka.Core.ToolHandler.Coverage do
  @moduledoc """
  Pre-spawn coverage check (access review option E, problem #7): what a hub_spawn task mentions
  that its planned access does not cover, so it is asked once at spawn instead of as follow-up
  access cards. Pure and heuristic: absolute or `~` paths outside the topic folder that the
  access cannot write (the sandbox reads them but writes there fail EROFS), network use with
  network not "on", and commits without commit access.
  """
  alias Polianka.Core.ToolHandler.Starts

  @path ~r{(?:^|[\s`'"(\[=:,])((?:~|/)[A-Za-z0-9._@+\-/]*[A-Za-z0-9_\-/])}
  @net ~r/\b(internet|download|web ?search|network|fetch|pip install|npm install|cargo install|https?:\/\/|curl|wget|git (?:push|pull|fetch|clone))\b/i
  @commit ~r/\b(commit|git push)\b/i
  # always writable or never meant to be written by a session
  @skip ~r{^/(tmp|var/tmp|dev|proc|sys|usr|bin|etc)(/|$)}

  @doc "Uncovered items as card lines (`[]` = covered). `root`: the topic folder; `home` expands `~`."
  def uncovered(task, access, root, home \\ System.get_env("HOME")) when is_map(access) or is_nil(access) do
    task = to_string(task || "")
    acc = access || %{}
    writes = Enum.map(acc["write"] || [], &abs_in(&1, root))

    paths =
      @path
      |> Regex.scan(task, capture: :all_but_first)
      |> List.flatten()
      |> Enum.map(&expand(&1, home))
      |> Enum.map(&String.trim_trailing(&1, "/"))
      |> Enum.reject(&(&1 in ["", "/"] or Regex.match?(@skip, &1) or under?(&1, root) or Starts.glob_covered?(&1, writes)))
      |> Enum.uniq()

    Enum.map(paths, &"writes #{&1}") ++
      if(Regex.match?(@net, task) and acc["network"] != "on", do: ["network: on (planned: #{acc["network"] || "off"})"], else: []) ++
      if(Regex.match?(@commit, task) and acc["commit"] != true, do: ["commits"], else: [])
  end

  @doc "The warning line for a tool result or a Start card, or nil."
  def warning([]), do: nil
  def warning(lines),
    do: "Not covered by the planned access: #{Enum.join(lines, "; ")}. If the task needs it, add it to access now (one ask at spawn) instead of asking later."

  defp expand("~" <> rest, home) when is_binary(home), do: home <> rest
  defp expand(p, _), do: p

  defp abs_in("/" <> _ = p, _root), do: p
  defp abs_in(p, root) when is_binary(root), do: Path.join(root, p)
  defp abs_in(p, _), do: p

  defp under?(_p, root) when not is_binary(root) or root in ["", "/"], do: false
  defp under?(p, root), do: p == root or String.starts_with?(p, String.trim_trailing(root, "/") <> "/")
end
