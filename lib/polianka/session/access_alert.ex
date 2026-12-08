defmodule Polianka.Session.AccessAlert do
  @moduledoc """
  A write inside recorded access that the sandbox still refused. The access record says the session may write
  `path`, the tool output says the kernel answered EROFS or EACCES: the grant was never bound, or the bind was lost.
  That is a defect to see at once, not a model problem to retry, so it becomes an `access.erofs` audit row (once per
  path and session) that the access timeline shows and the manager is told about. `erofs_alert: false` turns it off.
  """
  alias Polianka.Access.Audit

  @refused ~r/Read-only file system|Permission denied|Operation not permitted|EROFS|EACCES/i
  @path ~r{(?:^|[\s'"`:=(])(/[^\s'"`:;,)]+)}

  @doc "Called for each finished tool call of the session `d`; raises the alert for the first refused recorded write."
  def check(d, ev) do
    with true <- Polianka.Config.get(:erofs_alert) != false,
         %{} = inp <- d.sandbox,
         [path | _] <- refused_paths(ev, inp[:access], inp[:cwd] || d.cwd),
         false <- Process.get({:erofs_alerted, path}, false) do
      Process.put({:erofs_alerted, path}, true)
      Audit.emit("access.erofs", d.id, summary(path, ev), %{"path" => path, "tool" => ev["name"]})
    else
      _ -> :ok
    end
  end

  @doc """
  The paths of `ev` that the sandbox refused although `access` records them writable. `cwd` resolves relative
  paths of the write tools; a shell's output is read for absolute paths on a refusal line.
  """
  def refused_paths(ev, access, cwd) do
    text = text(ev)

    if is_map(access) and Regex.match?(@refused, text) do
      roots = writable(access)

      (input_paths(ev, cwd) ++ output_paths(text))
      |> Enum.uniq()
      |> Enum.filter(fn p -> Enum.any?(roots, &inside?(p, &1)) end)
    else
      []
    end
  end

  # A write tool's output echoes the file content and its diff, so only its error and first line say how it went.
  defp text(%{"name" => n} = ev) when n in ~w(write edit multiedit),
    do: [first_line(ev["output"]), ev["error"]] |> Enum.filter(&is_binary/1) |> Enum.join("\n")

  defp text(ev), do: [ev["output"], ev["error"]] |> Enum.filter(&is_binary/1) |> Enum.join("\n")

  defp first_line(s) when is_binary(s), do: s |> String.split("\n", parts: 2) |> hd()
  defp first_line(_), do: nil

  defp input_paths(%{"name" => n, "input" => i}, cwd) when n in ~w(write edit multiedit) and is_map(i) do
    case i["file_path"] || i["path"] do
      p when is_binary(p) and p != "" -> [Path.expand(p, cwd || "/")]
      _ -> []
    end
  end

  defp input_paths(_, _), do: []

  defp output_paths(text) do
    text
    |> String.split("\n")
    |> Enum.filter(&Regex.match?(@refused, &1))
    |> Enum.flat_map(fn line -> Regex.scan(@path, line, capture: :all_but_first) |> List.flatten() end)
  end

  defp writable(access) do
    access = Map.new(access, fn {k, v} -> {to_string(k), v} end)

    for key <- ["write", "data_write"],
        e <- List.wrap(access[key]),
        is_binary(e),
        e = String.replace(e, ~r{/\*\*?$}, ""),
        String.starts_with?(e, "/"),
        e != "",
        do: e
  end

  defp inside?(path, root), do: path == root or String.starts_with?(path, String.trim_trailing(root, "/") <> "/")

  defp summary(path, ev) do
    "write to #{path} was refused (#{ev["name"]}) although the session's recorded access allows it: the grant is not bound in its sandbox"
  end
end
