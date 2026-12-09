defmodule Polianka.Tools.Files.SpecAnswer do
  @moduledoc """
  Lili's answer to a spec card (TS `onAskAnswered`): approve, reject or edit.
  """

  alias Polianka.Persist.Raw
  alias Polianka.Tools.Files.SpecText
  alias Polianka.Tools.Files.Store

  # ---------------------------------------------------------- answer (spec.ts onAskAnswered)

  @doc """
  Answer of a build_spec ask (TS spec.ts onAskAnswered). Returns `%{"outcome", "deliver", ...}`;
  the caller delivers `deliver`, appends `agreement` to the ledger, restarts `restart.sessions`.
  """
  def on_spec_answered(ctx, ask, ans) do
    # read-modify-write of build.json: hold the same lock Store.put takes (re-entrant for this process)
    Store.locked(Store.build_file(ctx), fn -> answered_locked(ctx, ask, ans) end)
  end

  defp answered_locked(ctx, ask, ans) do
    rel = to_string(get_in(ask, ["gate", "spec_path"]) || "")
    g = Store.must_gate(ctx, rel)
    opt = to_string(ans["option"] || "")
    text = ans["text"]
    sessions = Enum.uniq(Enum.reject([g["owner"] | g["sessions"] || []], &is_nil/1))
    ctx = Map.put(ctx, :by, answerer(ans, ask))

    with nil <- early_outcome(ctx, g, ask) do
      decide(ctx, g, rel, ask, {opt, text}, sessions)
    end
  end

  defp early_outcome(ctx, g, ask) do
    cond do
      is_nil(ctx.by) ->
        %{
          "outcome" => "ignored",
          "deliver" => "A build spec is approved only by Lili or the topic manager; the ask stays open."
        }

      g["spec"] && g["spec"]["ask"] == ask["id"] && not get_in(ask, ["gate", "fast"]) ->
        %{"outcome" => "ignored", "deliver" => "Already answered: the notice was sent to the session again."}

      true ->
        nil
    end
  end

  defp decide(ctx, g, rel, ask, {opt, text}, sessions) do
    cond do
      get_in(ask, ["gate", "fast"]) ->
        answer_fast(ctx, g, rel, {opt, text}, sessions)

      # an answer to an older submission's ask never decides a newer one
      stale_answer?(g, ask) ->
        %{
          "outcome" => "ignored",
          "deliver" =>
            "That answer was for an older version of #{rel}; the current submission still needs its own approval."
        }

      opt == "reject" or (opt == "" and Store.blank?(text)) ->
        answer_reject(ctx, g, rel, text)

      not File.exists?(Store.abs(ctx, rel)) ->
        %{"outcome" => "stale", "deliver" => "The spec #{rel} is gone; draft and submit it again."}

      true ->
        approve(ctx, g, rel, ask, opt, text, sessions)
    end
  end

  defp answer_fast(ctx, g, rel, {opt, text}, sessions) do
    if opt == "reject" or (opt == "" and not Store.blank?(text)) do
      g = Map.merge(g, %{"state" => "drafting", "spec" => nil, "fast" => nil, "submitted" => nil})
      Store.put(ctx, g)

      Store.emit_gate(
        ctx,
        "spec_rejected",
        g,
        g["owner"],
        %{"by" => ctx.by, "why" => %{"summary" => text || "#{subject(ctx.by)} wants a full spec", "by" => ctx.by}},
        "small fix rejected: #{g["title"] || rel}"
      )

      %{
        "outcome" => "rejected",
        "restart" => %{"sessions" => sessions},
        "deliver" =>
          "#{subject(ctx.by)} says this is not a small fix#{Store.q(text)}. Stop editing, write the full spec in #{rel} (Changes, Files and interfaces, Acceptance tests, Out of scope) and submit it with hub_spec submit (without label fix)."
      }
    else
      %{"outcome" => "ignored", "deliver" => ""}
    end
  end

  # Lili answers a build spec card; the topic manager does too when the spec-to-manager setting is on
  # (the native answer sets actor and via, and specs_to_manager). A reopened card is Lili's, except that
  # the manager may reject it (decline only).
  defp answerer(%{"actor" => "human"}, _ask), do: "human"

  defp answerer(%{"actor" => "manager", "via" => "delegation", "specs_to_manager" => true} = ans, ask) do
    if ask["reopened"] == true and ans["option"] != "reject", do: nil, else: "manager"
  end

  defp answerer(_ans, _ask), do: nil

  defp subject("manager"), do: "The topic manager"
  defp subject(_), do: "Lili"

  defp answer_reject(ctx, g, rel, text) do
    sub = g["submitted"]

    g =
      Map.merge(g, %{
        "state" => if(g["spec"] && sub && sub["revise"], do: g["state"], else: "drafting"),
        "submitted" => nil
      })

    Store.put(ctx, g)

    Store.emit_gate(
      ctx,
      "spec_rejected",
      g,
      g["owner"],
      %{"by" => ctx.by, "why" => %{"summary" => text || "#{subject(ctx.by)} rejected the spec", "by" => ctx.by}},
      "build spec rejected: #{g["title"] || rel}"
    )

    %{
      "outcome" => "rejected",
      "deliver" =>
        "#{subject(ctx.by)} rejected the spec #{rel}#{Store.q(text)}. Revise it and submit again (hub_spec submit)."
    }
  end

  defp stale_answer?(g, ask) do
    asked = get_in(ask, ["gate", "spec_sha"])
    sub = g["submitted"]
    is_binary(asked) and is_map(sub) and sub["sha"] != asked and sub["ask"] != ask["id"]
  end

  defp approve(ctx, g, rel, ask, opt, text, sessions) do
    abs = Store.abs(ctx, rel)
    before = SpecText.spec_sha(File.read!(abs))
    sub = g["submitted"]
    late = late_reason(abs, sub, before)

    if sub && sub["sha"] != before && !late do
      approve_changed(ctx, g, rel, ask, sub)
    else
      approve_now(ctx, g, rel, ask, {opt, text}, %{late: late, sessions: sessions})
    end
  end

  defp late_reason(abs, sub, before) do
    if sub && sub["sha"] != before do
      snap = Store.read_snap(sub["snap"])
      cur = SpecText.parse_spec(File.read!(abs))

      if snap && cur.errors == [] && SpecText.widened_files(SpecText.parse_spec(snap).gate_files, cur.gate_files) == [],
        do: "the file changed after you submitted it, but it lists no new files, so the approval covers the new text"
    end
  end

  defp approve_changed(ctx, g, rel, ask, sub) do
    g =
      Map.merge(g, %{
        "last_approved" => %{
          "sha" => sub["sha"],
          "snap" => sub["snap"],
          "base_commit" => (g["spec"] && g["spec"]["base_commit"]) || Store.head(ctx, g),
          "ask" => ask["id"],
          "agreement" => nil
        },
        "state" => if(g["spec"] && sub["revise"], do: g["state"], else: "drafting"),
        "submitted" => nil
      })

    Store.put(ctx, g)

    Store.emit_gate(
      ctx,
      "state",
      g,
      g["owner"],
      %{
        "by" => "root",
        "why" => %{
          "summary" => "the spec changed after it was submitted; resubmit",
          "by" => "rule",
          "rule" => "spec_sha"
        }
      },
      "build spec changed after submission: #{g["title"] || rel}"
    )

    %{
      "outcome" => "stale",
      "deliver" =>
        "The spec #{rel} changed after you submitted it and now lists new files, so Lili's approval doesn't cover it. Submit it again (hub_spec submit): ONE card will show her only what changed since the version she approved."
    }
  end

  defp approve_now(ctx, g, rel, ask, {opt, text}, %{late: late, sessions: sessions}) do
    abs = Store.abs(ctx, rel)

    if opt == "edit" and not Store.blank?(text) do
      t = File.read!(abs) |> String.trim_trailing()
      t = t <> if(String.contains?(t, "\n## Approval notes\n"), do: "\n", else: "\n\n## Approval notes\n")

      Raw.write!(
        :workfile,
        abs,
        t <>
          "- #{text |> String.trim() |> String.replace("\n", "\n  ")} (Lili, #{String.slice(Store.now(ctx), 0, 10)})\n"
      )
    end

    body = File.read!(abs)
    p = SpecText.parse_spec(body)

    if p.errors != [] do
      %{
        "outcome" => "stale",
        "deliver" =>
          "The spec #{rel} no longer has the four required sections (#{Enum.join(p.errors, "; ")}); fix and resubmit."
      }
    else
      approved(ctx, g, rel, ask, %{body: body, p: p, notes: approval_notes(opt, text), late: late, sessions: sessions})
    end
  end

  defp approval_notes(opt, text) do
    if opt == "edit" and not Store.blank?(text),
      do: " with notes (appended under ## Approval notes): \"#{String.trim(text)}\"",
      else: ""
  end

  defp approved(ctx, g, rel, ask, %{body: body, p: p, notes: notes, late: late, sessions: sessions}) do
    sha = SpecText.spec_sha(body)
    at = Store.now(ctx)
    prev_agreement = (g["spec"] && g["spec"]["agreement"]) || g["last_agreement"]
    prior_base = prior_base(ctx, g)

    spec = %{
      "sha" => sha,
      "base_commit" => prior_base,
      "approved_at" => at,
      "ask" => ask["id"],
      "agreement" => prev_agreement,
      "rebound" => [],
      "snap" => Store.snapshot(ctx, rel, body, sha)
    }

    g =
      Map.merge(g, %{
        "state" => "approved",
        "last_approved" => nil,
        "gate_files" => p.gate_files,
        "submitted" => nil,
        "spec" => spec,
        "amendments" => (g["amendments"] || []) ++ late_amendments(late, at, sha)
      })

    g = Map.put(g, "branch", g["branch"] || Store.branch_name(ctx, g))
    Store.put(ctx, g)

    emit_approved(ctx, g, rel, ask["id"], sha, prior_base)

    approved_result(g, rel, ask, %{
      sha: sha,
      notes: notes,
      late: late,
      sessions: sessions,
      agreement: prev_agreement,
      by: ctx.by
    })
  end

  defp prior_base(ctx, g) do
    sub = g["submitted"]

    if g["spec"] && sub && sub["revise"],
      do: g["spec"]["base_commit"],
      else: (g["last_approved"] && g["last_approved"]["base_commit"]) || Store.head(ctx, g)
  end

  defp emit_approved(ctx, g, rel, ask_id, sha, prior_base) do
    Store.emit_gate(
      ctx,
      "spec_approved",
      g,
      g["owner"],
      %{
        "by" => ctx.by,
        "spec_sha" => sha,
        "gate_files" => g["gate_files"],
        "ask" => ask_id,
        "base_commit" => prior_base
      },
      "build spec approved: #{g["title"] || rel}"
    )
  end

  defp late_amendments(nil, _at, _sha), do: []
  defp late_amendments(false, _at, _sha), do: []

  defp late_amendments(_late, at, sha) do
    [
      %{
        "at" => at,
        "sha" => sha,
        "note" => "edited after submission, no new files",
        "kind" => "auto",
        "added_files" => [],
        "removed_files" => []
      }
    ]
  end

  defp approved_result(g, rel, ask, %{
         sha: sha,
         notes: notes,
         late: late,
         sessions: sessions,
         agreement: prev_agreement,
         by: by
       }) do
    %{
      "outcome" => "approved",
      "deliver" =>
        "#{subject(by)} approved your spec #{rel} (sha #{String.slice(sha, 0, 12)})#{notes}#{if late, do: "; #{late}", else: ""}. You may now change only these files: #{Enum.join(g["gate_files"], ", ")}. Anything else is a deviation (hub_spec revise).",
      "agreement" => %{
        "type" => "agreement",
        "text" => "Build spec #{g["title"] || rel} approved",
        "tags" => ["build-spec-approved"],
        "links" => [rel],
        "meta" => %{"sha" => sha, "spec_path" => rel},
        "supersedes" => prev_agreement,
        "pinned" => true,
        "by" => %{"kind" => "system", "via" => "spec_approval"},
        "source" => %{"by" => "auto"},
        "why" => %{
          "summary" => "#{subject(by)} approved the spec (#{ask["id"]})",
          "by" => by,
          "evidence" => [%{"ref" => ask["id"]}]
        }
      },
      "restart" => %{"sessions" => sessions},
      "gate_files" => g["gate_files"]
    }
  end
end
