defmodule Polianka.Broker.Preview do
  @moduledoc """
  What an approver sees before deciding, gathered at request time (outside the broker process) and
  kept in the request record under `"preview"` (JSON-safe):

    * every class: the hard floor entries the request was checked against and did not hit
    * `data_delete`: per path the size, file count, last change, uncommitted changes and unpushed
      commits of the git repo around it, and the other topic whose folder it lies in
    * `upload`: what would go (a listing of the local sources with sizes; the destination is not
      contacted, a dry run through the network would run outside the sandbox)
    * `publish`: the branches, the remote and the commit range a push would send

  `ctx`: `:git` (a `Polianka.Broker.GitState` runner), `:topic_folders` (`%{topic => folder}`),
  `:floor` (entries, for tests).
  """
  alias Polianka.Broker.{Check, Creds, DeleteAudit, Floor, GitState, PushArgs, Remote}

  @listed 12

  @doc "The preview map for a validated request."
  def build(r, ctx) do
    Map.merge(%{"floor" => Floor.names(floor: ctx[:floor])}, part(r["class"], r, ctx))
  end

  defp part("data_delete", r, ctx) do
    git = ctx[:git] || (&GitState.run/2)

    items =
      for m <- DeleteAudit.measure(r["paths"]) do
        %{
          "path" => m.path,
          "size" => m.size,
          "files" => m.files,
          "mtime" => m.mtime,
          "git" => GitState.of(m.path, git),
          "other_topic" => other_topic(m.path, r["topic"], ctx[:topic_folders] || %{})
        }
      end

    %{"items" => items}
  end

  defp part("upload", r, _ctx) do
    sources = sources(r)
    ms = DeleteAudit.measure(sources)

    %{
      "upload" => %{
        "dest" => Remote.upload_dest(r["argv"]),
        "size" => Enum.sum(Enum.map(ms, & &1.size)),
        "files" => Enum.sum(Enum.map(ms, & &1.files)),
        "listing" => sources |> Enum.flat_map(&list(&1, @listed)) |> Enum.take(@listed)
      }
    }
  end

  defp part("publish", r, ctx), do: %{"publish" => publish(r, ctx[:git] || (&GitState.run/2))}
  defp part(_, _, _), do: %{}

  # the topic whose folder holds `path`, when it is not the asker's own
  defp other_topic(path, topic, folders) do
    folders
    |> Enum.filter(fn {_t, dir} -> Check.inside?(path, dir) end)
    |> Enum.max_by(fn {_t, dir} -> String.length(dir) end, fn -> nil end)
    |> case do
      {t, _} when t != topic -> t
      _ -> nil
    end
  end

  # the bound paths plus every argv word that names an existing local file
  defp sources(r) do
    words =
      for w <- tl(r["argv"]), not String.starts_with?(w, "-"), p = Path.expand(w, r["cwd"]), File.exists?(p), do: p

    all = Enum.uniq(r["paths"] ++ words)
    Enum.reject(all, fn p -> Enum.any?(all, &(&1 != p and Check.inside?(p, &1))) end)
  end

  defp list(path, limit) do
    case File.lstat(path) do
      {:ok, %{type: :directory}} ->
        case File.ls(path) do
          {:ok, names} -> names |> Enum.sort() |> Enum.take(limit) |> Enum.flat_map(&list(Path.join(path, &1), limit))
          _ -> []
        end

      {:ok, _} ->
        [path]

      _ ->
        []
    end
    |> Enum.take(limit)
  end

  defp publish(r, git) do
    a = PushArgs.parse(r["argv"]) || %{remote: "origin", branches: [:current], force?: false, delete?: false}
    dir = r["cwd"]
    remote = a.remote || "origin"
    branches = Enum.map(a.branches, &branch_name(&1, dir, git))

    %{
      "remote" => Creds.strip(remote),
      "url" => Creds.strip(Remote.remote_url(r["argv"], dir)),
      "force" => a.force?,
      "delete" => a.delete?,
      "ranges" => if(a.delete?, do: [], else: Enum.map(branches, &range(remote, &1, dir, git)))
    }
    |> Map.put("branches", branches)
  end

  defp branch_name(:current, dir, git) do
    case git.(dir, ["rev-parse", "--abbrev-ref", "HEAD"]) do
      {:ok, out} -> String.trim(out)
      _ -> "HEAD"
    end
  end

  defp branch_name(b, _dir, _git), do: b

  # what the push sends: the commits of the local branch the remote's last known tip lacks
  defp range(remote, branch, dir, git) do
    base = "#{remote}/#{branch}"

    case git.(dir, ["rev-parse", "--verify", "-q", "refs/remotes/" <> base]) do
      {:ok, _} -> range_log(branch, base <> ".." <> branch, dir, git)
      _ -> range_log(branch, branch, dir, git, "new on the remote: ")
    end
  end

  defp range_log(branch, spec, dir, git, note \\ "") do
    log =
      case git.(dir, ["log", "--oneline", "-n", "10", spec]) do
        {:ok, out} -> String.split(out, "\n", trim: true)
        _ -> []
      end

    count =
      case git.(dir, ["rev-list", "--count", spec]) do
        {:ok, out} -> out |> String.trim() |> String.to_integer()
        _ -> length(log)
      end

    %{"branch" => branch, "range" => note <> spec, "count" => count, "log" => log}
  end

  @doc "The card body lines for a record's preview (`[]` when it has none)."
  def lines(%{"preview" => %{} = p, "class" => class}), do: ["", floor_line(p) | body(class, p)]
  def lines(_), do: []

  defp floor_line(p),
    do: "Not on the hard floor (checked: #{Enum.join(p["floor"] || [], ", ")}), so this is the manager's call."

  defp body("data_delete", %{"items" => items}) do
    ["Deletes for good (no trash, no undo):" | Enum.flat_map(items, &item_lines/1)]
  end

  defp body("upload", %{"upload" => u}) do
    head =
      "Uploads to #{Creds.strip(u["dest"])}: #{u["files"]} files, #{DeleteAudit.human(u["size"])} (listing of the local sources, the destination is not contacted):"

    [head | Enum.map(u["listing"], &"  - #{&1}")]
  end

  defp body("publish", %{"publish" => p}) do
    mode =
      cond do
        p["delete"] -> "DELETES branch"
        p["force"] -> "FORCE-pushes branch"
        true -> "Pushes branch"
      end

    backup =
      if p["force"] or p["delete"],
        do: ["The branch tip is saved under refs/polianka-backup/<time>/<branch> first."],
        else: []

    [
      "#{mode} #{Enum.join(p["branches"], ", ")} to #{Creds.strip(p["remote"])} (#{Creds.strip(p["url"])})"
      | Enum.flat_map(p["ranges"], &range_lines/1)
    ] ++ backup
  end

  defp body(_, _), do: []

  defp range_lines(%{"range" => range, "count" => n, "log" => log}),
    do: ["  commits #{range}: #{n}" | Enum.map(log, &"    #{&1}")]

  defp item_lines(i) do
    changed = if i["mtime"] in [nil, 0], do: "missing", else: "last changed #{stamp(i["mtime"])}"

    [
      "  - #{i["path"]}: #{DeleteAudit.human(i["size"])}, #{i["files"]} files, #{changed}"
      | git_lines(i["git"]) ++ topic_lines(i["other_topic"])
    ]
  end

  defp git_lines(nil), do: ["      no git repo around it"]

  defp git_lines(%{"repo" => repo, "dirty" => d, "unpushed" => u}) do
    state =
      if d == 0 and u == 0,
        do: "clean and pushed",
        else: "#{d} uncommitted change(s), #{u} unpushed commit(s)"

    ["      git (#{repo}): #{state}"]
  end

  defp topic_lines(nil), do: []
  defp topic_lines(t), do: ["      lies in the folder of another topic (#{t})"]

  defp stamp(unix), do: unix |> DateTime.from_unix!() |> Calendar.strftime("%Y-%m-%d %H:%M UTC")
end
