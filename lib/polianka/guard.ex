defmodule Polianka.Guard do
  @moduledoc """
  Pure tool-gate decisions. Runs inside each session's own process, so one
  session's guard work never waits on another's. Hot-loadable: a new version of
  this module applies to the next call without reconnecting.

  Write boundary (review N4): the target is expanded (`~`, relative to the
  call's cwd, `..`) and then symlink-resolved (longest existing prefix), and
  only the real path is checked, by path segments, never by string prefix. A
  link inside a writable dir that points outside it is therefore blocked, and
  `/data2` is never inside `/data`.

  Writable: the session's private tmp, its scratch globs and `write` globs
  (repo-relative), and `data_write` globs (absolute). Protected state
  (`.git`, `.pi`, `.agents`, `node_modules`, the policy's `protect` globs) is
  never writable, not even inside a writable glob. A manager (`root?`) is not
  access-checked. Writes inside the repo go through the tracked-file check
  (`{:check_tracked, path}`), so a git timeout fails closed.
  """
  alias Polianka.Guard.{Paths, Policy}

  @version 2
  def version, do: @version

  @write_tools ~w(write edit multiedit apply_patch patch)
  # a linked worktree's `.git` file is protected too (`(^|/)\.git`)
  @protected [~r/(^|\/)\.git(\/|$)/, ~r/^\.pi(\/|$)/, ~r/^\.agents(\/|$)/, ~r/(^|\/)node_modules(\/|$)/]

  @doc """
  Decide one gated call. Returns `:allow`, `{:block, reason}`, or
  `{:check_tracked, path}` when the decision needs a git lookup, which the
  session runs off its loop with a timeout (`decide_tracked/3` finishes it).
  `fs` is injectable for tests (`Paths.os_fs/0` by default).
  """
  def decide(policy, tool, input, cwd, fs \\ Paths.os_fs()) do
    p = Policy.coerce(policy)
    cond do
      tool == "bash" -> bash(p, input["command"] || "")
      tool in ~w(apply_patch patch) and path_of(input) == nil -> patch(p, input, cwd, fs)
      tool in @write_tools -> write(p, path_of(input), cwd, fs)
      true -> :allow
    end
  end

  def decide_tracked(_policy, _path, tracked?) do
    if tracked? == :timeout, do: {:block, "tracked-file check timed out; the call was not run"}, else: :allow
  end

  defp bash(_p, cmd) do
    cond do
      Regex.match?(~r/\bgit\s+push\b/, cmd) -> {:block, "git push needs Lili"}
      Regex.match?(~r/\brm\s+-rf\s+\/(\s|$)/, cmd) -> {:block, "refusing rm -rf /"}
      d = Enum.find(Polianka.Sandbox.Blocklist.deny(), &String.contains?(cmd, &1)) -> {:block, "#{d} is live hub state; sessions may not touch it"}
      true -> :allow
    end
  end

  defp write(_p, nil, _cwd, _fs), do: {:block, "write without a path"}

  defp write(%Policy{root?: true} = p, path, cwd, fs) do
    # the live-state blocklist holds even for a manager running without bwrap (sandbox none)
    real = Paths.real(Paths.expand(path, cwd, p.home), fs)
    if Enum.any?(live_state(), &Paths.inside?(real, &1)),
      do: {:block, "#{real} is live hub state (data dir, core.db, backups, logins); never writable from a session"},
      else: :allow
  end

  defp write(p, path, cwd, fs) do
    abs = Paths.expand(path, cwd, p.home)
    real = Paths.real(abs, fs)
    repo = Paths.real(p.repo, fs)
    rel = Paths.relative(real, repo)
    tmp = Paths.real(p.tmp, fs)
    cond do
      rel && protected?(rel, p) -> {:block, "#{real} is protected (git internals, skills, runtime state or dependencies); never writable"}
      Paths.inside?(real, tmp) -> :allow
      rel && Enum.any?(p.scratch, &rel_match?(&1, rel)) -> :allow
      rel && Enum.any?(p.write, &rel_match?(&1, rel)) -> {:check_tracked, real}
      Enum.any?(p.data_write, &Policy.glob_match?(&1, real)) -> :allow
      rel && dev?(rel) -> {:block, "#{real}: dev/ is the topic's state (ledger, specs, sessions); only polianka's tools write it"}
      true -> {:block, outside(p, abs, real, rel)}
    end
  end

  defp outside(p, abs, real, rel) do
    {key, glob} =
      cond do
        rel == nil -> {"data_write", Path.dirname(real) <> "/**"}
        String.contains?(rel, "/") -> {"write", hd(String.split(rel, "/")) <> "/**"}
        true -> {"write", rel}
      end
    what = if real != abs, do: "#{abs} resolves to #{real}, which is", else: "#{real} is"
    "#{what} outside your access (#{Policy.describe(p)}). If the task needs it, ask: " <>
      "hub_access_request{add:{#{key}:[#{inspect(glob)}]}}"
  end

  defp dev?(rel), do: rel == "dev" or String.starts_with?(rel, "dev/")

  defp protected?(rel, p),
    do: Enum.any?(@protected, &Regex.match?(&1, rel)) or Enum.any?(p.protect, &rel_match?(&1, rel))

  # "**" = whole checkout; a glob matches by pattern, a plain entry means
  # that file or everything under that dir
  defp rel_match?(g, rel) do
    g = String.trim_trailing(g, "/")
    cond do
      # dev/ is topic state: only an explicit dev/... entry (a worktree) reaches it
      dev?(rel) and not dev?(g) -> false
      g in ["**", "."] -> true
      String.contains?(g, ["*", "?"]) -> Policy.glob_match?(g, rel)
      true -> Paths.inside?(rel, g)
    end
  end

  # J38 (TS patchTargets): an apply_patch is decided once per file it touches; the first block refuses the call
  defp patch(p, input, cwd, fs) do
    case patch_targets(to_string(input["patch_text"] || input["patch"] || "")) do
      [] ->
        {:block, "[polianka] Not run: no file paths found in this patch, so it could not be checked. Use *** Update File: / *** Add File: headers or a unified diff with ---/+++ lines."}

      paths ->
        rs = Enum.map(paths, &write(p, &1, cwd, fs))
        Enum.find(rs, &match?({:block, _}, &1)) || Enum.find(rs, &match?({:check_tracked, _}, &1)) || :allow
    end
  end

  @doc "Files an apply_patch touches (Codex envelope or unified diff), in order, deduped."
  def patch_targets(text) do
    lines = String.split(text, ~r/\r?\n/)
    file = fn l -> l |> String.replace(~r/^(---|\+\+\+) ?/, "") |> String.split("\t") |> hd() |> String.trim() end
    strip = fn s, pre -> if String.starts_with?(s, pre), do: binary_part(s, byte_size(pre), byte_size(s) - byte_size(pre)), else: s end

    lines
    |> Enum.zip(tl(lines) ++ [nil])
    |> Enum.flat_map(fn {l, nxt} ->
      case Regex.run(~r/^\*\*\* (?:Add File|Delete File|Update File|Move to): (.+)$/, l) do
        [_, f] -> [String.trim(f)]
        nil ->
          if String.starts_with?(l, "---") and is_binary(nxt) and String.starts_with?(nxt, "+++ ") do
            {o, n} = {file.(l), file.(nxt)}
            {o, n} = {strip.(o, "a/"), strip.(n, "b/")}
            cond do
              n == "/dev/null" -> [o]
              o == "/dev/null" -> [n]
              o != n -> [n, o]
              true -> [n]
            end
          else
            []
          end
      end
    end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp path_of(input), do: input["file_path"] || input["path"] || input["file"]

  defp live_state do
    (Polianka.Sandbox.Blocklist.deny() ++ Polianka.Sandbox.Blocklist.read_only())
    |> Enum.map(&Path.expand/1)
  end
end
