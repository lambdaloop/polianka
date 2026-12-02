defmodule Polianka.Broker.PushArgs do
  @moduledoc """
  Reads a `git push` / `git branch` argv for what it does to branches: the remote, the branches it
  names, and whether it forces or deletes. Used for the publish preview and the backup ref taken
  before a destructive push (`Polianka.Broker.Safeguard`). Anything else parses to nil.
  """

  @doc """
  `%{kind: :push | :branch, remote, branches, force?, delete?}` for a git push or branch argv, else nil.
  `branches` holds branch names, or `:current` for the checked-out one; `remote` is nil for `branch`.
  """
  def parse([git | rest]) when is_binary(git) do
    if Path.basename(git) == "git", do: rest |> skip_globals() |> sub()
  end

  def parse(_), do: nil

  defp skip_globals(["-C", _ | r]), do: skip_globals(r)
  defp skip_globals(["-c", _ | r]), do: skip_globals(r)
  defp skip_globals(r), do: r

  defp sub(["push" | args]) do
    {flags, pos} = Enum.split_with(args, &String.starts_with?(&1, "-"))
    {remote, specs} = remote_and_specs(pos)
    delete? = Enum.any?(flags, &(&1 in ["--delete", "-d"])) or Enum.any?(specs, &String.starts_with?(&1, ":"))
    force? = Enum.any?(flags, &force_flag?/1) or Enum.any?(specs, &String.starts_with?(&1, "+"))

    %{
      kind: :push,
      remote: remote,
      branches: Enum.map(specs, &branch/1) |> default_current(),
      force?: force?,
      delete?: delete?
    }
  end

  defp sub(["branch" | args]) do
    {flags, pos} = Enum.split_with(args, &String.starts_with?(&1, "-"))
    delete? = Enum.any?(flags, &(&1 in ["-d", "-D", "--delete"]))
    force? = "-D" in flags or (delete? and Enum.any?(flags, &(&1 in ["-f", "--force"])))
    %{kind: :branch, remote: nil, branches: pos, force?: force?, delete?: delete?}
  end

  defp sub(_), do: nil

  defp remote_and_specs([]), do: {"origin", []}
  defp remote_and_specs([remote | specs]), do: {remote, specs}

  defp force_flag?(f),
    do: f in ["--force", "--force-with-lease"] or String.starts_with?(f, "--force-with-lease=") or short_force?(f)

  defp short_force?("--" <> _), do: false
  defp short_force?("-" <> letters), do: String.contains?(letters, "f")

  # `+src:dst`, `:dst` (delete), `HEAD`, `refs/heads/x`: the branch on the remote side
  defp branch(spec) do
    spec = String.trim_leading(spec, "+")

    case String.split(spec, ":", parts: 2) do
      [_src, dst] when dst != "" -> head_name(dst)
      [one] -> head_name(one)
      [_, ""] -> :current
    end
  end

  defp head_name("HEAD"), do: :current
  defp head_name("refs/heads/" <> n), do: n
  defp head_name(n), do: n

  defp default_current([]), do: [:current]
  defp default_current(b), do: b
end
