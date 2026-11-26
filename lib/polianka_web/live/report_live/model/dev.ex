defmodule PoliankaWeb.ReportLive.Model.Dev do
  @moduledoc """
  Development section inputs of the report model: commits, checks, done-when and agent-written dev notes.
  """
  alias PoliankaWeb.ReportLive.Model.Util

  @reason %{
    "done" => "done",
    "blocked" => "blocked",
    "errored" => "errored",
    "aborted" => "stopped",
    "killed" => "killed",
    "fyi" => "fyi",
    "waiting" => "waiting"
  }

  def action(r) do
    det = if is_map(r["details"]), do: r["details"], else: %{}
    ex = if is_map(r["extracted"]), do: r["extracted"], else: %{}

    %{
      id: r["id"],
      action: r["action"],
      name: det["action"] || r["action"],
      args: if(is_map(det["args"]), do: det["args"], else: %{}),
      summary: String.slice(Util.one(r["summary"] || r["cmd"]) || "", 0, 200),
      outcome: r["outcome"] || "running",
      extracted: ex,
      began_at: r["began_at"],
      ended_at: r["ended_at"]
    }
  end

  def deploys(actions) do
    for a <- actions, a.name == "deploy", ref = a.args["ref"] do
      secs =
        with {:ok, t0, _} <- DateTime.from_iso8601(a.began_at || ""),
             {:ok, t1, _} <- DateTime.from_iso8601(a.ended_at || ""),
             d when d >= 0 <- DateTime.diff(t1, t0),
             do: d,
             else: (_ -> nil)

      %{
        id: a.id,
        ref: to_string(ref),
        target: to_string(a.args["target"] || "both"),
        outcome: a.outcome,
        at: a.began_at || "",
        secs: secs
      }
    end
  end

  def derived_commits(raw) do
    git = PoliankaWeb.ReportLive.Git.commits(Util.get(raw, :worktrees))
    have = MapSet.new(git, &String.slice(&1["sha"], 0, 7))
    git ++ Enum.reject(hub_commits(raw), &MapSet.member?(have, String.slice(&1["sha"] || "", 0, 7)))
  end

  @doc """
  Each commit gets the test runs since the commit before it (`"checks"`, newest first): the runs that
  checked the change before it was committed (spec 8.7). Commits without a time get none.
  """
  def attach_checks(commits, checks) do
    ts = fn x ->
      case DateTime.from_iso8601(to_string(x)) do
        {:ok, d, _} -> DateTime.to_unix(d, :millisecond)
        _ -> nil
      end
    end

    cks = for c <- checks, t = ts.(c["at"]), do: {t, c}

    {out, _} =
      commits
      |> Enum.with_index()
      |> Enum.sort_by(fn {c, i} -> {ts.(c["at"]) || 0, -i} end)
      |> Enum.map_reduce(nil, fn {c, i}, prev ->
        case ts.(c["at"]) do
          nil -> {{i, Map.put(c, "checks", [])}, prev}
          t -> {{i, Map.put(c, "checks", for({ct, ck} <- cks, ct <= t and (prev == nil or ct > prev), do: ck))}, t}
        end
      end)

    out |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))
  end

  @doc "Claims (result heads) whose provenance, detail or text names the commit's sha (7+ chars)."
  def led_to(c, results) do
    s7 = String.slice(to_string(c["sha"]), 0, 7)

    if String.length(s7) < 7,
      do: [],
      else:
        for(
          r <- results,
          String.contains?(inspect(Map.take(r, ~w(provenance detail claim evidence post_text))), s7),
          do: Util.one(r["claim"])
        )
  end

  defp hub_commits(raw) do
    ws =
      for w <- Util.get(raw, :worktrees) || [],
          w["last_commit_sha"],
          do: %{"sha" => w["last_commit_sha"], "msg" => "worktree #{w["name"]}", "at" => w["updated_at"]}

    gs =
      for g <- Util.get(raw, :build_gates) || [],
          g["commit"],
          do: %{"sha" => g["commit"], "msg" => g["ref"], "at" => g["updated_at"]}

    Enum.uniq_by(ws ++ gs, &String.slice(&1["sha"] || "", 0, 7))
  end

  def reported(evs) do
    for p <- evs, tk = String.trim(to_string(p["takeaway"] || "")), tk != "" do
      d = p["duration_s"]
      r = p["reason"] || "report"

      %{
        at: p["at"],
        reason: r,
        label: @reason[r] || String.replace(to_string(r), "_", " "),
        takeaway: tk,
        cost: p["cost_usd"],
        dur_min: if(is_number(d), do: round(d / 60)),
        raw: p
      }
    end
  end

  @doc """
  Done-when items (spec 1.2): the report's now block, else the spawn card's list as open items.
  `[%{"text", "state", "need", "note", "evidence"}]`.
  """
  def done_when(now_b, task) do
    l = (is_map(now_b) && now_b["done_when"]) || []
    l = if l == [] and is_map(task), do: List.wrap(task["done_when"]), else: l
    l |> List.wrap() |> Enum.map(&Polianka.Tools.Hub.Report.goal_item/1) |> Enum.reject(&(&1["text"] == ""))
  end

  @doc """
  "Access now" (spec 1.2): what the open done-when items still need. `nil` when no open item names a need.
  """
  def access_now(dw, worktrees) do
    needs = dw |> Enum.filter(&(&1["state"] == "open")) |> Enum.map(& &1["need"]) |> MapSet.new()

    repos =
      worktrees
      |> Enum.filter(&is_map/1)
      |> Enum.map(&PoliankaWeb.ReportLive.Git.repo_of/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&Path.basename/1)
      |> Enum.uniq()

    parts =
      ["read"] ++
        if(MapSet.member?(needs, "run"), do: ["jobs"], else: []) ++
        if(MapSet.member?(needs, "land"),
          do: [if(repos == [], do: "commits", else: "commits to " <> Enum.join(repos, ", "))],
          else: []
        ) ++
        if(MapSet.member?(needs, "deploy"), do: ["deploy"], else: [])

    if MapSet.size(MapSet.delete(needs, nil)) == 0, do: nil, else: Enum.join(parts, " · ")
  end

  # agent-written Development lists (spec 1.4): a text or list note titled Risks, Follow-ups, Change or Why
  @doc false
  def dev_note(b) when is_map(b) do
    t = String.downcase(String.trim(to_string(b["title"] || "")))

    cond do
      String.starts_with?(t, "risk") -> :risks
      String.starts_with?(t, "follow") -> :follow
      String.starts_with?(t, "change") -> :change
      t == "why" -> :why
      true -> nil
    end
  end

  def dev_note(_), do: nil

  def note_lines(%{"kind" => "list"} = b), do: for(x <- List.wrap(b["items"]), s = note_text(x), s != "", do: s)
  def note_lines(b), do: [note_text(b["md"] || b["text"])] |> Enum.reject(&(&1 == ""))

  defp note_text(x) when is_binary(x), do: String.trim(x)
  defp note_text(%{"text" => t}), do: note_text(t)
  defp note_text(%{"label" => t}), do: note_text(t)
  defp note_text(_), do: ""

  # "Asked <time>: <first line of the task>" for the header (spec 2.1)
  @doc false
  def task_line(%{"task" => t} = task) when is_binary(t) do
    case PoliankaWeb.SessionLive.Components.goal_line(t) do
      nil -> nil
      l -> %{text: l, at: task["at"]}
    end
  end

  def task_line(_), do: nil
end
