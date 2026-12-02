defmodule Polianka.Root.AuditScan do
  @moduledoc """
  Opens the tracked-code audit card (TS guardrt.ts audit, ~L684-754) for Elixir-hosted topics: after a
  turn ends, `git status` the topic checkout, take the paths that changed since the last scan, drop
  those inside some session's writable access, save `git diff` to dev/guards/<ts>.patch and emit
  ask.created with `Polianka.Root.Audit.card/4` (keep "It's fine" / revert / move to a worktree).

  Pure parts: `parse_status/1`, `fresh/2`, `unauthorized/2`, `suspects/2`, `ask/5`. `scan/1` does the git
  work; it runs in a task (`Root.Server` never waits on git), serialized per repo with `:global.trans`.
  """
  alias Polianka.Persist.Raw

  require Logger
  alias Polianka.Root.{Audit, Text}
  alias Polianka.Worktrees.Git

  @throttle_ms 10_000
  @git_ms 15_000
  def throttle_ms, do: @throttle_ms

  @doc "Paths of `git status --porcelain=v1 -z` output (rename sources skipped), minus dev/ and .pi/."
  def parse_status(out) do
    out
    |> String.split(<<0>>, trim: true)
    |> parse([])
    |> Enum.reject(&(String.starts_with?(&1, "dev/") or Polianka.GitIgnore.ignored?(&1)))
    |> Enum.uniq()
  end

  defp parse([], acc), do: Enum.reverse(acc)
  defp parse([<<x, _y, " ", path::binary>> | rest], acc) when x in [?R, ?C], do: parse(Enum.drop(rest, 1), [path | acc])
  defp parse([<<_x, _y, " ", path::binary>> | rest], acc), do: parse(rest, [path | acc])
  defp parse([_ | rest], acc), do: parse(rest, acc)

  @doc "Changed now and not in the previous snapshot. A nil snapshot (first scan) yields nothing."
  def fresh(nil, _cur), do: []
  def fresh(prev, cur), do: cur -- prev

  @doc """
  `sessions`: `[%{"id", "name", "write" => [glob]}]` (globs relative to the repo, as in access write roots).
  Paths no session may write.
  """
  def unauthorized(paths, sessions) do
    globs = Enum.flat_map(sessions || [], &(&1["write"] || []))
    Enum.reject(paths, fn p -> Enum.any?(globs, &covers?(&1, p)) end)
  end

  defp covers?(g, p) do
    g = String.trim_leading(to_string(g), "./")

    g in ["", ".", "**"] or p == g or String.starts_with?(p, String.trim_trailing(g, "/") <> "/") or
      Polianka.Tools.Files.glob_match(p, g)
  end

  @doc """
  `[%{"id", "name", "write" => [repo-relative glob]}]` from `[%{"id", "name", "roots" => [abs path or glob]}]`
  (several entries per id are merged). Roots outside `repo` are dropped; a root at or above it is "**".
  """
  def writers(entries, repo) do
    rr = Path.expand(repo) <> "/"

    entries
    |> Enum.group_by(& &1["id"])
    |> Enum.map(fn {id, es} ->
      w = for e <- es, p <- List.wrap(e["roots"]), is_binary(p), g = rel_glob(Path.expand(p), rr), uniq: true, do: g
      %{"id" => id, "name" => hd(es)["name"] || id, "write" => w}
    end)
  end

  defp rel_glob(p, rr) do
    cond do
      p <> "/" == rr -> "**"
      String.starts_with?(p, rr) -> String.replace_prefix(p, rr, "")
      String.starts_with?(rr, p <> "/") -> "**"
      String.ends_with?(p, "/**") and String.starts_with?(rr, String.trim_trailing(p, "**")) -> "**"
      true -> nil
    end
  end

  @doc "Sessions whose turn just ended (the suspects), as `[%{\"id\", \"name\"}]`."
  def suspects(sessions, sids), do: Enum.filter(sessions || [], &(&1["id"] in List.wrap(sids)))

  @doc "The ask.created payload (TS: node = the single suspect, else the root)."
  def ask(paths, suspects, patch_rel, root_sid, now) do
    node =
      case suspects do
        [s] -> s["id"]
        _ -> root_sid
      end

    id = "audit-" <> Integer.to_string(now, 36) <> "-" <> Integer.to_string(:erlang.phash2(paths), 36)

    Audit.card(paths, Enum.map(suspects, &(&1["name"] || &1["id"])), patch_rel, Enum.map(suspects, & &1["id"]))
    |> Map.merge(%{"id" => id, "session" => node, "node" => node, "created_at" => Text.iso(now)})
  end

  @doc """
  One scan. o: `repo`, `swap` (fn cur -> previous snapshot | nil; called under the repo lock so
  serialized scans see each other's snapshot), `sessions`, `suspect_sids`, `root_sid`, `now`, `emit`
  ({m, f, a}: type, node, payload), `notify` ({m, f, a}: sid, kind, text, meta; one call per suspect). Returns `{:ok, cur_snapshot, ask | nil}` or `{:error, why}`.
  """
  def scan(o) do
    :global.trans({{__MODULE__, o.repo}, self()}, fn -> do_scan(o) end, [node()], 30)
  end

  defp do_scan(o) do
    with {:ok, out} <-
           Git.run(
             o.repo,
             ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--" | Polianka.GitIgnore.pathspecs()],
             timeout: @git_ms
           ) do
      cur = parse_status(out)
      paths = o.swap.(cur) |> fresh(cur) |> unauthorized(o.sessions)

      if paths == [] do
        {:ok, cur, nil}
      else
        rel = save_patch(o, paths)
        report_suspects(o, cur, paths, rel)
      end
    end
  end

  defp save_patch(o, paths) do
    rel = Path.join("dev/guards", "#{Text.iso(o.now) |> String.replace(~r/[:.]/, "-")}.patch")

    patch =
      case Git.run(o.repo, ["diff", "--" | paths], timeout: @git_ms) do
        {:ok, d} -> d
        _ -> ""
      end

    abs = Path.join(o.repo, rel)
    File.mkdir_p(Path.dirname(abs))
    Raw.write(:export, abs, patch)
    rel
  end

  defp report_suspects(o, cur, paths, rel) do
    case suspects(o.sessions, o.suspect_sids) do
      # access design case 12: nobody known wrote it (Lili or another tool edited the checkout).
      # The patch is saved; a card with "Suspects: unknown" is not worth Lili's tap
      [] ->
        Logger.info("audit: tracked files changed with no session suspect: #{Enum.join(paths, ", ")} (patch #{rel})")

        {:ok, cur, nil}

      suspects ->
        a = paths |> ask(suspects, rel, o.root_sid, o.now) |> Polianka.Tools.ManagerCards.route(%{topic: o[:topic]})
        if e = o[:emit], do: call(e, ["ask.created", a["node"], a])
        # G11 (TS guardrt.ts:752): each suspect is told to stop and redo the change in a worktree
        if n = o[:notify] do
          text = message(paths, a["id"])
          for s <- suspects, do: call(n, [s["id"], "polianka.audit", text, %{"ask" => a["id"], "paths" => paths}])
        end

        {:ok, cur, a}
    end
  end

  @doc "The polianka.audit system message sent to each suspect (TS guardrt.ts:752)."
  def message(paths, ask_id) do
    "[polianka] Tracked files changed in the checkout outside your access: #{Enum.join(paths, ", ")}. Stop editing there. " <>
      ~s|Next: hub_worktree{op:"create", name:"<task>"} and redo the change in dev/worktrees/<task>/ (writable at once), | <>
      ~s|or hub_access_request{add:{write:[<the paths>]}, why:"<what for>"} if it is yours to change, then end your turn. | <>
      "These changes will be reverted or moved to a worktree (ask #{ask_id || "pending"})."
  end

  defp call({m, f, a}, args), do: apply(m, f, a ++ args)
end
