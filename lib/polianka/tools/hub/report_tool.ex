defmodule Polianka.Tools.Hub.ReportTool do
  @moduledoc """
  `report_update`: report revisions, commit notes and live job rows.
  """

  alias Polianka.Boundary.ToolCall
  alias Polianka.Projection.Db
  alias Polianka.Tools.Hub.{Lookup, Report}
  import Polianka.Tools.Hub.Common
  import Polianka.Tools.Hub.EdgeIo

  @live_job ~w(running idle queued spawned starting working waiting)

  # C35 (reports.ts noteCommit): a git commit the session made joins its report's commits block,
  # a minor update (no new revision); already listed, or no report / block room: nothing
  @doc false
  def report_update(%ToolCall.ReportUpdate{commit: %{"sha" => sha} = c}, ctx) when is_binary(sha) do
    cur = Db.get(ctx.proj, "reports", ctx.session)
    short = String.slice(sha, 0, 7)
    doc = stored_doc(cur)
    blocks = (doc && doc["blocks"]) || []
    blk = Enum.find(blocks, &(&1["kind"] == "commits"))

    cond do
      not Regex.match?(~r/^[0-9a-f]{7,40}$/, sha) ->
        {:error, "report_update: bad commit sha"}

      doc == nil or commit_listed?(blk, short) or (blk == nil and length(blocks) >= 24) ->
        ok([], "Commit #{short} already noted.", %{"noted" => false})

      true ->
        note_commit(ctx, cur, doc, blk, short, trunc(to_string(c["msg"] || ""), 200))
    end
  end

  # report_update (reports.ts update): validated ops → a new report revision with its diff line and outline
  def report_update(%ToolCall.ReportUpdate{} = args, ctx) do
    a = ToolCall.ReportUpdate.args(args)
    cur = Db.get(ctx.proj, "reports", ctx.session)
    mine = fn t -> Db.where(ctx.proj, t, &(&1["node"] == ctx.session)) |> MapSet.new(& &1["id"]) end
    own = %{posts: mine.("posts"), results: mine.("results")}

    case Report.update(stored_doc(cur), ctx.session, a, own, ctx.ts, upload: &upload_attachment(ctx, &1)) do
      {:error, msg} ->
        {:error, msg}

      {:ok, %{changed?: false} = r} ->
        unchanged(r)

      {:ok, r} ->
        report_revised(ctx, r, a["note"])
    end
  end

  defp unchanged(r) do
    ok([], Enum.join(["report v#{r.rev} · no change" | r.notes] ++ [Report.outline(r.doc)], "\n"), %{
      "rev" => r.rev,
      "diff_line" => "no change",
      "changed_blocks" => [],
      "dropped" => r.notes
    })
  end

  defp commit_listed?(blk, short),
    do:
      Enum.any?(
        List.wrap(blk && blk["items"]),
        &String.contains?(if(is_binary(&1), do: &1, else: "#{&1["sha"]} #{&1["msg"]}"), short)
      )

  defp note_commit(ctx, cur, doc, blk, short, msg) do
    rev = cur["rev"] || doc["rev"] || 0
    blk = blk || %{"id" => "commits", "kind" => "commits", "rev" => rev, "items" => []}
    blk = Map.put(blk, "items", List.wrap(blk["items"]) ++ [%{"sha" => short, "msg" => msg}])
    doc = doc |> put_block(blk, blk["rev"] || rev) |> Map.put("updated_at", ctx.ts)

    p = %{
      "session" => ctx.session,
      "rev" => rev,
      "minor" => true,
      "ops" => [%{"op" => "set", "id" => blk["id"], "kind" => "commits"}],
      "diff_line" => "commits changed",
      "changed_blocks" => [blk["id"]],
      "figure_ids" => [],
      "report" => doc
    }

    ok([ev(ctx, 0, "report.updated", p, "commits changed")], "Commit #{short} noted.", %{"noted" => true})
  end

  defp report_revised(ctx, r, note) do
    note = if is_binary(note) and note != "", do: String.slice(note, 0, 600)

    p = %{
      "session" => ctx.session,
      "rev" => r.rev,
      "minor" => false,
      "ops" => r.ops,
      "diff_line" => r.diff_line,
      "changed_blocks" => r.changed_blocks,
      "figure_ids" => figure_ids(r.doc, r.rev),
      "note" => note,
      "report" => r.doc
    }

    d = %{"rev" => r.rev, "diff_line" => r.diff_line, "changed_blocks" => r.changed_blocks}
    d = if r.notes != [], do: Map.put(d, "dropped", r.notes), else: d
    text = Enum.join(["report v#{r.rev} · #{r.diff_line}" | r.notes] ++ [Report.outline(r.doc)], "\n")
    ok([ev(ctx, 0, "report.updated", p, String.slice("report v#{r.rev} · #{r.diff_line}", 0, 200))], text, d)
  end

  # session id -> live job rows (swarm workers, bg tasks, sub-agents) from the projection's subagents table,
  # the same rows the hub's jobs view shows
  @doc false
  def live_jobs(ctx) do
    Db.where(
      ctx.proj,
      "subagents",
      &(&1["topic"] in [nil, ctx.topic] and &1["deleted"] in [0, nil, false] and to_string(&1["status"]) in @live_job)
    )
    |> Enum.group_by(&(&1["node"] || &1["session"]))
    # a finished session's leftover rows (its host stopped before retiring them) are not live work
    |> Enum.reject(fn {node, _} ->
      to_string(Lookup.get(ctx, "sessions", node)["status"]) in ~w(complete completed stopped killed archived)
    end)
    |> Map.new(fn {node, rs} ->
      {node, rs |> Enum.sort_by(&to_string(&1["id"])) |> Enum.map(&job_row/1)}
    end)
  end

  defp job_row(r) do
    id = to_string(r["id"])
    name = r["name"] || r["label"] || swarm_name(id) || id
    task = r["task_label"] || r["task"]

    %{
      "id" => id,
      "kind" => r["kind"],
      "status" => to_string(r["status"]),
      "name" =>
        if(is_binary(task) and task != "" and task != name, do: "#{name} · #{String.slice(task, 0, 60)}", else: name)
    }
  end

  defp swarm_name("swarm:session_" <> rest) do
    case Regex.run(~r/^([a-z][a-z0-9-]*)_\d+_[0-9a-f]+$/, rest) do
      [_, n] -> n
      _ -> nil
    end
  end

  defp swarm_name(_), do: nil

  defp put_block(doc, b, rev) do
    b = Map.put(b, "rev", rev)
    blocks = doc["blocks"] || []

    blocks =
      if Enum.any?(blocks, &(&1["id"] == b["id"])),
        do: Enum.map(blocks, &if(&1["id"] == b["id"], do: Map.merge(&1, b), else: &1)),
        else: blocks ++ [b]

    Map.put(doc, "blocks", blocks)
  end

  @doc false
  # an errored session says why ("errored: <short reason>"), a busy one what holds its messages
  def status_text(%{"status" => "errored"} = x), do: "errored" <> detail_suffix(x["status_detail"])
  def status_text(%{"status" => st, "status_detail" => "queued" <> _ = d}), do: "#{st} (#{d})"
  def status_text(x), do: to_string(x["status"])

  defp detail_suffix(d) when is_binary(d) and d != "", do: ": " <> d
  defp detail_suffix(_), do: ""

  defp figure_ids(doc, rev),
    do: for(b <- doc["blocks"], b["kind"] == "figure", b["rev"] == rev, b["blob"], do: to_string(b["blob"]))
end
