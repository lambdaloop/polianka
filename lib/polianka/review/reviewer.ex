defmodule Polianka.Review.Reviewer do
  @moduledoc """
  Reviewer sessions (TS resultsrt.ts requestReview/onChildSettled, 07 §3.5). Pure planning: the host
  spawns the session from `request/2`'s spawn spec, keeps `%{reviewer_sid => info}`, and on the
  reviewer settling calls `settled/3` with the parsed report.json and applies the returned actions.
  """

  @verdicts ~w(pass pass_with_notes fail)

  @doc "A reviewer model from a different provider than the producer when possible."
  def pick_model(producer, wanted, cands) do
    prov = &(&1 |> to_string() |> String.split("/") |> hd())

    cond do
      is_binary(wanted) and wanted != "" -> %{model: wanted, same_vendor: prov.(wanted) == prov.(producer)}
      (o = Enum.find(cands, &(prov.(&1) != prov.(producer)))) != nil -> %{model: o, same_vendor: false}
      true -> %{model: Enum.find(cands, &(&1 != producer)) || producer, same_vendor: true}
    end
  end

  @doc "The reviewer session name for a result."
  def name(r) do
    base =
      r["series"] ||
        to_string(r["claim"])
        |> String.downcase()
        |> String.replace(~r/[^a-z0-9 ]/, "")
        |> String.split()
        |> Enum.take(3)
        |> Enum.join("-")

    base = if base in [nil, ""], do: "result", else: base

    ("review-" <> base)
    |> String.slice(0, 34)
    |> String.trim_trailing("-")
    |> Kernel.<>("-" <> String.downcase(String.slice(r["id"], -4, 4)))
  end

  @doc """
  Plan a review request. `ctx`: producer_model, producer_name, producer_mode, thinking, model (wanted),
  cands, focus, pinned, series. Returns `{:ok, %{spawn, request, model, same_vendor}}` or `{:error, reason}`.
  """
  def request(r, ctx) do
    if Enum.any?(r["review_requests"] || [], &(&1["state"] == "running")) do
      {:error, "review_running"}
    else
      pick = pick_model(ctx[:producer_model], ctx[:model], ctx[:cands] || [])
      n = name(r)

      spawn = %{
        "name" => n,
        "task" => task(r, n, ctx),
        "mode" => "research",
        "role" => "reviewer",
        "model" => pick.model,
        "thinking" => "high",
        "context" => "fresh",
        "title" => "review #{r["id"]}"
      }

      {:ok,
       %{
         spawn: spawn,
         model: pick.model,
         same_vendor: pick.same_vendor,
         request: %{"model" => pick.model, "thinking" => "high", "state" => "running"}
       }}
    end
  end

  def task(r, n, ctx) do
    prov = r["provenance"] || %{}
    auto = prov["auto"] || %{}
    last = (r["reviews"] || []) |> Enum.reverse() |> Enum.find_value(&(&1["by"] == "human" && &1["note"])) || "none"

    Enum.join(
      [
        "You are an independent REVIEWER for one result card. You did not produce it; its author cannot see your work.",
        ~s<Result #{r["id"]}: "#{r["claim"]}"  (key=#{r["key"]}, by session #{ctx[:producer_name]}, #{ctx[:producer_mode] || "manager"})>,
        "Producer model: #{ctx[:producer_model]} #{ctx[:thinking]}",
        "Evidence: #{case r["attachments"] do
          [_ | _] = a -> Enum.join(a, ", ")
          _ -> "none"
        end}",
        "Provenance: cmd `#{prov["cmd"] || "unknown"}` · cwd #{prov["cwd"] || "?"} · commit #{prov["commit"] || "?"}#{if auto["dirty"], do: " (dirty, patch: #{auto["patch"] || "?"})", else: ""}"
      ] ++
        if(w = auto["worktree"], do: ["Worktree: #{w["branch"]}@#{w["head"]} (base #{w["base_commit"]})"], else: []) ++
        [
          "Params: #{JSON.encode!(prov["params"] || %{})}",
          "Ledger context: #{ctx[:pinned] || "none"}; related results in series #{r["series"] || "-"}: #{ctx[:series] || "none"}",
          "Focus from Lili: #{ctx[:focus] || "none"}",
          "Notes from Lili: #{last}",
          "",
          "Task: decide whether the claim follows from the evidence.",
          "1. Check each part of the claim against the artifacts. Open the files yourself; do not trust captions.",
          "2. Where cheap (< ~10 min compute), recompute key numbers or re-run the command in dev/sessions/#{n}/. You run read-only except dev/sessions/#{n}/ and /tmp. Redirect any re-run output there; if a command can't be redirected, don't run it (reproduced: not_attempted). Never request write paths. Never submit large jobs.",
          "3. Look for the usual failures: wrong split/data, cherry-picked examples, stretched/cropped renders, metric computed on the wrong subset, numbers that don't match the table, comparisons across different conditions.",
          ~s<4. Write dev/sessions/#{n}/report.json: {"schema":"polianka.review_report/1","result":"#{r["id"]}","verdict":"pass|pass_with_notes|fail","reproduced":"yes|partial|no|not_attempted","items":[{"claim_part","finding","severity":"info|minor|major|blocking","evidence":[paths or ids]}],"summary":"one line"}. Every item cites evidence.>,
          "5. Then end your turn. Do not post result cards or ask Lili questions; write open doubts into the report instead. Your verdict is advisory; Lili decides."
        ],
      "\n"
    )
  end

  def valid?(rep, result),
    do:
      is_map(rep) and rep["result"] == result and rep["verdict"] in @verdicts and is_list(rep["items"]) and
        Enum.all?(rep["items"], &is_map/1) and is_binary(rep["summary"])

  @doc """
  The reviewer session settled. `info` = %{"result", "req", "attempts"}; `rec` = reviewer session
  (id, name, model, thinking); `rep` = decoded report.json or nil. Returns `{info | nil, actions}` where actions
  are `{:nudge, text}`, `{:finish, state}`, `{:review, review}`, `{:post, takeaway, md}`, `{:root, text}`, `{:kill, why}`;
  `:ignore` when not a reviewer or not done.
  """
  def settled(nil, _rec, _outcome, _rep, _now), do: :ignore
  def settled(_info, _rec, outcome, _rep, _now) when outcome != "done", do: :ignore

  def settled(info, rec, "done", rep0, now) do
    res = info["result"]
    rep = Polianka.ContextRef.strip_deep(rep0)
    if valid?(rep, res), do: accepted_report(rec, rep, res, now), else: rejected_report(info, rec, res)
  end

  # no valid report.json: one nudge, then the review fails
  defp rejected_report(info, rec, res) do
    info = Map.update(info, "attempts", 1, &(&1 + 1))

    if info["attempts"] <= 1 do
      {info,
       [
         {:nudge,
          "[polianka] Write dev/sessions/#{rec["name"]}/report.json per the schema in your task card (schema polianka.review_report/1, result #{res}, verdict, reproduced, items, summary), then end your turn."}
       ]}
    else
      {nil,
       [
         {:finish, "failed"},
         {:post, "Reviewer #{rec["name"]} failed to write a valid report for #{res}", nil},
         {:kill, "review failed"}
       ]}
    end
  end

  defp accepted_report(rec, rep, res, now) do
    review = %{
      "by" => rec["id"],
      "verdict" => rep["verdict"],
      "note" => rep["summary"],
      "at" => now,
      "reproduced" => rep["reproduced"],
      "model" => rec["model"],
      "thinking" => rec["thinking"]
    }

    {nil,
     [
       {:review, review},
       {:finish, "done"},
       {:post, "Review #{res}: #{rep["verdict"]} — #{String.slice(rep["summary"], 0, 90)}",
        report_markdown(rec, rep, res)},
       {:root,
        "[polianka] Reviewer #{rec["name"]} (#{rec["model"]} #{rec["thinking"]}) verdict on #{res}: #{rep["verdict"]} — #{rep["summary"]}. Lili decides the status."},
       {:kill, "review_done"}
     ]}
  end

  defp report_markdown(rec, rep, res) do
    Enum.join(
      [
        "**Review of #{res}: #{rep["verdict"]}** (#{rec["model"]} #{rec["thinking"]}; reproduced: #{text(rep["reproduced"]) || "?"})",
        "",
        rep["summary"],
        ""
      ] ++
        Enum.map(rep["items"], fn it ->
          ev =
            case it["evidence"] do
              [_ | _] = e -> " (#{Enum.map_join(e, ", ", &text/1)})"
              _ -> ""
            end

          "- [#{text(it["severity"])}] #{text(it["claim_part"])}: #{text(it["finding"])}#{ev}"
        end),
      "\n"
    )
  end

  # report.json is written by an agent: any field may hold any JSON shape
  defp text(v) when is_binary(v) or is_nil(v), do: v
  defp text(v) when is_number(v) or is_boolean(v) or is_atom(v), do: to_string(v)
  defp text(v), do: inspect(v)

  @doc "Apply a review to a result map (reviews appended; `review` kept when Lili already reviewed)."
  def apply_review(r, review) do
    review = Map.put(review, "status_after", r["status"])
    r = Map.update(r, "reviews", [review], &(&1 ++ [review]))
    if match?(%{"by" => "human"}, r["review"]), do: r, else: Map.put(r, "review", review)
  end

  def finish(r, req, state),
    do:
      Map.update(
        r,
        "review_requests",
        [],
        &Enum.map(&1, fn q -> if q["id"] == req, do: Map.put(q, "state", state), else: q end)
      )
end
