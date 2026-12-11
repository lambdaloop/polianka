defmodule Polianka.Tools.Files.SpecOps do
  @moduledoc """
  `hub_spec` operations: draft, submit, amend and the fast approve of a spec gate.
  """

  alias Polianka.Persist.Raw
  alias Polianka.Tools.Files.SpecText
  alias Polianka.Tools.Files.Store
  alias Polianka.Tools.Files.Tasks

  @ask_body_max 1500
  @default_budget %{"lines" => 1500, "files" => 30}
  @small_fix_budget %{"lines" => 150, "files" => 6}
  @small_fix_lines 150

  # ============================================================== hub_spec

  @doc false
  def spec(ctx, args) do
    case to_string(args["op"] || "status") do
      "draft" -> op_draft(ctx, args)
      "submit" -> op_submit(ctx, args)
      "tasks" -> op_tasks(ctx, args)
      "summary" -> op_summary(ctx, args)
      _ -> op_status(ctx, args)
    end
  catch
    {:invalid, msg} -> {:error, "invalid_args: #{msg}"}
  end

  defp op_draft(ctx, args) do
    r = draft(ctx, %{path: args["path"], title: args["title"], owner: ctx.session_id, suggestion: args["suggestion"]})
    added = Store.auto_add(ctx, r.spec_path)

    {:ok,
     %{
       "text" =>
         "Spec #{if r.created, do: "created", else: "found"} at #{r.spec_path} (#{Path.join(Store.repo(ctx), r.spec_path)}; state #{r.gate["state"]}).#{if added, do: " #{added}", else: ""} Fill its sections (Goal, Changes, Files and interfaces, Acceptance tests), then hub_spec{op:\"submit\"}.",
       "details" => %{"spec_path" => r.spec_path, "created" => r.created, "gate" => r.gate}
     }}
  end

  defp op_submit(ctx, args) do
    s = ctx.session_id
    spec_path = submit_path(ctx, args, s)

    r =
      submit(ctx, %{
        path: spec_path,
        owner: s,
        revise: args["revise"] == true,
        label: args["label"],
        est_lines: args["est_lines"],
        title: args["title"],
        amend: args["amend"]
      })

    if r[:supersede_ask], do: Store.cancel_ask(ctx, r.supersede_ask, "superseded")
    submit_reply(ctx, r, spec_path, args)
  end

  defp submit_path(ctx, args, s) do
    case args["path"] do
      p when is_binary(p) and p != "" ->
        p

      _ ->
        if Store.blank?(args["title"]),
          do: throw_invalid("submit needs path (dev/specs/<task>.md) or, for a small fix, a title")

        d = draft(ctx, %{title: to_string(args["title"]), owner: s})
        Store.auto_add(ctx, d.spec_path)
        d.spec_path
    end
  end

  defp op_tasks(ctx, args) do
    r =
      Tasks.register_tasks(ctx, %{
        spec_path: to_string(args["path"]),
        path: args["tasks_path"],
        tasks: args["tasks"],
        node: ctx.session_id
      })

    ids = Enum.map_join(r["tasks"], ", ", & &1["id"])

    text =
      if r["ok"],
        do:
          "Registered #{length(r["tasks"])} task(s): #{ids}#{if r["warnings"] != [], do: "\nWarnings: #{Enum.join(r["warnings"], "; ")}", else: ""}",
        else: "Not registered: #{Enum.join(r["errors"], "; ")}"

    {:ok, %{"text" => text, "details" => r}}
  end

  defp op_summary(ctx, args) do
    r = Tasks.summary(ctx, %{path: to_string(args["path"]), text: to_string(args["text"] || ""), node: ctx.session_id})

    text =
      if r["ok"],
        do: "Summary checked: matches the spec (commit #{r["commit"] || "-"}).",
        else:
          "Summary mismatch: #{r["why"]}#{if r["outside"] != [], do: "; outside the spec: #{Enum.join(r["outside"], ", ")}", else: ""}"

    {:ok, %{"text" => text, "details" => r}}
  end

  defp op_status(ctx, args) do
    st = if args["path"], do: Store.must_gate(ctx, args["path"]), else: Store.load(ctx)
    {:ok, %{"text" => String.slice(JSON.encode!(st), 0, 4000), "details" => %{"status" => st}}}
  end

  defp throw_invalid(msg), do: throw({:invalid, msg})

  defp submit_reply(ctx, r, spec_path, args) do
    cond do
      r[:amended] -> reply_amended(r)
      r[:noop] == "approved" -> reply_approved(r, spec_path)
      r[:noop] == "pending" -> reply_pending(ctx, r)
      true -> reply_submitted(ctx, r, spec_path, args)
    end
  end

  defp reply_amended(r) do
    am = r.amendment

    {:ok,
     %{
       "text" =>
         "Folded into the approved spec without a new approval (#{am["note"]}); recorded as an amendment. #{if am["added_files"] != [], do: "New files: #{Enum.join(am["added_files"], ", ")}. ", else: ""}Carry on; the open ask for the earlier text, if any, was withdrawn.",
       "details" => %{"amended" => true, "sha" => r.sha, "gate_files" => r.gate_files, "amendment" => am}
     }}
  end

  defp reply_approved(r, spec_path) do
    {:ok,
     %{
       "text" =>
         "Already approved: #{spec_path} has not changed since Lili approved it (#{length(r.gate_files)} files). Carry on; no new approval is needed.",
       "details" => %{"noop" => "approved", "sha" => r.sha, "gate_files" => r.gate_files}
     }}
  end

  defp reply_pending(ctx, r) do
    p = Store.present?(ctx)

    {:ok,
     %{
       "text" =>
         "Ask #{r.existing_ask} for this exact spec text is still open; no second ask was created. #{if p, do: "End your turn now; the manager's decision arrives as a message.", else: "Do only unblocked work until the decision arrives."}",
       "details" => %{"ask" => r.existing_ask, "sha" => r.sha, "noop" => "pending", "terminate" => p}
     }}
  end

  defp reply_submitted(ctx, r, spec_path, args) do
    ask_id = Store.create_ask(ctx, r.ask)
    set_ask(ctx, spec_path, ask_id)
    if r[:fast], do: reply_fast(r, spec_path, ask_id, args), else: reply_review(ctx, r, ask_id)
  end

  defp reply_fast(r, spec_path, ask_id, args) do
    decl = if args["label"] == "fix", do: "label fix", else: "about #{args["est_lines"]} lines"

    {:ok,
     %{
       "text" =>
         "Small-fix path: #{spec_path} is approved without waiting (advisory: declared #{decl}, budget #{@small_fix_lines} changed lines). Lili was told (ask #{ask_id}, non-blocking) and can still reject it; if she does you'll get a message to write a full spec. Edit, test, commit, then finish with hub_spec summary.",
       "details" => %{"ask" => ask_id, "sha" => r.sha, "gate_files" => r.gate_files, "fast" => true}
     }}
  end

  defp reply_review(ctx, r, ask_id) do
    p = Store.present?(ctx)

    {:ok,
     %{
       "text" =>
         "Spec submitted for the manager's approval (ask #{ask_id}; #{length(r.gate_files)} files). #{if p, do: "End your turn now; the decision arrives as a message.", else: "Do only unblocked work until the decision arrives."} Tracked code stays read-only until it's approved.",
       "details" => %{"ask" => ask_id, "sha" => r.sha, "gate_files" => r.gate_files, "terminate" => p}
     }}
  end

  # ---------------------------------------------------------- spec ops

  def draft(ctx, a) do
    title = String.trim(to_string(a[:title] || ""))
    title = if title == "" and a[:path], do: Path.basename(a[:path], ".md"), else: title
    if title == "", do: Store.fail("invalid", "give a title or a path (dev/specs/<task>.md)")
    rel = Store.rel(ctx, a[:path] || "dev/specs/#{SpecText.slugify(title)}.md")

    unless Regex.match?(~r/^dev\/specs\/[^\/]+\.md$/, rel),
      do: Store.fail("bad_path", "specs live in dev/specs/<task>.md (got #{rel})")

    existing = Store.get(ctx, rel)

    if existing && existing["owner"] && existing["owner"] != a.owner && existing["state"] != "done",
      do: Store.fail("not_owner", "#{rel} is the gate of another session (#{existing["owner"]})")

    created = ensure_spec_file(Store.abs(ctx, rel), title, a[:suggestion])
    g = draft_gate(ctx, a, rel, title, existing)

    Store.put(ctx, g)
    unless existing, do: Store.emit_gate(ctx, "state", g, a.owner, %{"by" => a.owner}, "build spec drafting: #{title}")
    %{spec_path: rel, created: created, gate: g}
  end

  defp ensure_spec_file(abs, title, suggestion) do
    if File.exists?(abs) do
      false
    else
      File.mkdir_p!(Path.dirname(abs))
      Raw.write!(:workfile, abs, SpecText.spec_skeleton(title, suggestion))
      true
    end
  end

  defp draft_gate(ctx, a, rel, title, existing) do
    # a folder that is not a git repo is its own repo: build.json is written under Store.repo(ctx)
    grepo = Store.toplevel(ctx[:cwd]) || Store.repo(ctx)

    if existing && existing["state"] != "done" do
      %{existing | "owner" => existing["owner"] || a.owner} |> Map.put("repo", existing["repo"] || grepo)
    else
      %{
        "spec_path" => rel,
        "owner" => a.owner,
        "state" => "drafting",
        "title" => title,
        "spec" => nil,
        "gate_files" => [],
        "repo" => grepo,
        "branch" => Store.branch_name(ctx, %{"repo" => grepo}),
        "commit_policy" => ctx[:commit_policy] || "current_branch",
        "diff_budget" => @default_budget,
        "last_diff" => nil,
        "submitted" => nil,
        "summary" => nil,
        "sessions" => [a.owner],
        "suggestion" => a[:suggestion]
      }
    end
  end

  def submit(ctx, a) do
    rel = Store.rel(ctx, a.path)
    g = Store.get(ctx, rel) || draft(ctx, %{path: rel, owner: a.owner, title: a[:title]}).gate
    if g["owner"] && g["owner"] != a.owner, do: Store.fail("not_owner", "#{rel} belongs to #{g["owner"]}")
    if g["state"] == "done", do: Store.fail("bad_state", "#{rel} is done; draft a new spec for new work")
    abs = Store.abs(ctx, rel)
    unless File.exists?(abs), do: Store.fail("not_found", "#{rel} does not exist")
    text = File.read!(abs)
    p = SpecText.parse_spec(text)
    est = if is_number(a[:est_lines]), do: a[:est_lines], else: nil
    fast = String.downcase(to_string(a[:label] || "")) == "fix" or (est != nil and est < @small_fix_lines)

    if p.errors != [] and not fast,
      do: Store.fail("invalid_spec", "fix the spec, then submit again: #{Enum.join(p.errors, "; ")}")

    sha = SpecText.spec_sha(text)
    title = p.title || g["title"] || Path.basename(rel, ".md")
    spec = g["spec"]
    sub = g["submitted"]

    cond do
      spec && spec["sha"] == sha && g["state"] in ["approved", "integrating"] && !sub ->
        %{ask: nil, sha: sha, gate_files: g["gate_files"], title: title, noop: "approved"}

      sub && sub["ask"] && open_ask?(ctx, sub["ask"]) && sub["sha"] == sha ->
        %{ask: nil, sha: sha, gate_files: g["gate_files"], title: title, noop: "pending", existing_ask: sub["ask"]}

      true ->
        pending_open = !!(sub && sub["ask"] && open_ask?(ctx, sub["ask"]))
        supersede = if pending_open and sub["sha"] != sha, do: sub["ask"], else: nil

        submit_new(ctx, g, %{rel: rel, text: text, p: p, sha: sha, title: title, fast: fast, est: est, a: a})
        |> Map.put(:supersede_ask, supersede)
    end
  end

  defp open_ask?(ctx, id), do: if(ctx[:ask_open], do: ctx.ask_open.(id), else: true)

  defp submit_new(ctx, g, %{text: text, p: p, sha: sha, a: a} = s) do
    la = g["last_approved"]
    base = g["spec"] || la
    prev_text = Store.read_snap((g["spec"] && g["spec"]["snap"]) || (la && la["snap"]))

    prev_files =
      cond do
        g["spec"] -> g["gate_files"]
        prev_text -> SpecText.parse_spec(prev_text).gate_files
        true -> g["gate_files"]
      end

    widened = if base && p.errors == [], do: SpecText.widened_files(prev_files, p.gate_files), else: []
    note = String.trim(to_string(a[:amend] || ""))

    cond do
      s.fast and is_nil(g["spec"]) ->
        fast_approve(ctx, g, s)

      # An amend (agent note, fast spec or text-only edit) never widens gate files: widening needs a new approval.
      base && base["sha"] != sha && widened == [] && (g["spec"] != nil or prev_text != nil) ->
        Tasks.amend(ctx, g, %{
          text: text,
          p: p,
          sha: sha,
          note: if(note != "", do: note, else: "text-only revision, no new files"),
          kind: if(note != "", do: "requested", else: "auto"),
          owner: a.owner
        })

      true ->
        submit_review(ctx, g, s, %{base: base, prev_text: prev_text, prev_files: prev_files, widened: widened})
    end
  end

  defp submit_review(ctx, g, %{rel: rel, text: text, p: p, sha: sha, title: title, a: a}, %{
         base: base,
         prev_text: prev_text,
         prev_files: prev_files,
         widened: widened
       }) do
    delta =
      if base && prev_text do
        {added, removed} = SpecText.line_delta(prev_text, text)

        %{
          "added" => added,
          "removed" => removed,
          "added_files" => widened,
          "removed_files" => Enum.reject(prev_files, &(&1 in p.gate_files))
        }
      end

    if p.errors != [], do: Store.fail("invalid_spec", "fix the spec, then submit again: #{Enum.join(p.errors, "; ")}")
    revise = a[:revise] == true or g["state"] in ["approved", "integrating"] or base != nil
    snap = Store.snapshot(ctx, rel, text, sha)
    g = submitted_gate(ctx, g, %{p: p, sha: sha, title: title, revise: revise, snap: snap})
    Store.put(ctx, g)

    Store.emit_gate(
      ctx,
      "spec_submitted",
      g,
      a.owner,
      %{"by" => a.owner, "spec_sha" => sha, "revise" => revise, "gate_files" => p.gate_files},
      "build spec submitted: #{title}"
    )

    ask = review_ask(%{rel: rel, sha: sha, title: title, p: p, revise: revise, owner: a.owner, delta: delta, g: g})
    %{ask: ask, sha: sha, gate_files: p.gate_files, title: title}
  end

  defp submitted_gate(ctx, g, %{p: p, sha: sha, title: title, revise: revise, snap: snap}) do
    budget = if is_map(p.front["diff_budget"]), do: p.front["diff_budget"], else: %{}

    policy =
      if to_string(p.front["commit_policy"]) in ~w(current_branch branch_per_task none),
        do: p.front["commit_policy"],
        else: g["commit_policy"]

    keep = revise and g["spec"] != nil
    db = g["diff_budget"] || %{}

    Map.merge(g, %{
      "title" => title,
      "state" => if(keep, do: g["state"], else: "submitted"),
      "gate_files" => if(keep, do: g["gate_files"], else: p.gate_files),
      "diff_budget" => %{
        "lines" => num(budget["lines"]) || db["lines"] || 1500,
        "files" => num(budget["files"]) || db["files"] || 30
      },
      "commit_policy" => policy,
      "submitted" => %{"sha" => sha, "ask" => nil, "at" => Store.now(ctx), "revise" => revise, "snap" => snap},
      "suggestion" => p.front["suggestion"] || g["suggestion"]
    })
  end

  defp review_ask(%{rel: rel, sha: sha, title: title, p: p, revise: revise, owner: owner, delta: delta, g: g}) do
    %{
      "kind" => "review",
      "takeaway" =>
        String.slice("#{if delta, do: "Approve spec change", else: "Approve build spec"}: #{title}", 0, 120),
      "body" =>
        ask_body(%{
          rel: rel,
          sha: sha,
          files: p.gate_files,
          changes: SpecText.section(p, "changes") || "",
          revise: revise,
          owner: owner,
          delta: delta,
          fast: nil
        }),
      "options" => [
        %{
          "id" => "approve",
          "label" => "Approve",
          "consequence" => "the builder gets write access to the checkout; only the listed files may change"
        },
        %{
          "id" => "edit",
          "label" => "Approve with edits",
          "consequence" => "your text is appended under ## Approval notes, then approved"
        },
        %{"id" => "reject", "label" => "Reject", "consequence" => "back to drafting; your reason goes to the builder"}
      ],
      "recommended" => "approve",
      "allow_free_text" => true,
      "blocking" => true,
      "auto_assume" => false,
      "irreversible_class" => "build_spec",
      "gate" => %{"module" => "spec", "spec_path" => rel, "spec_sha" => sha, "revise" => revise, "repo" => g["repo"]},
      "meanwhile" => "the builder waits; nothing in the checkout changes"
    }
  end

  defp num(n) when is_number(n) and n > 0, do: n
  defp num(_), do: nil

  @doc "TS askBody: summary + link, never over #{@ask_body_max} chars."
  def ask_body(a) do
    link = "/n/#{a.owner || "root"}/doc/build_spec?path=#{URI.encode_www_form(a.rel) |> String.replace("+", "%20")}"
    head = ask_head(a)
    files = ask_files(a.files)
    dl = delta_text(a.delta)

    tail = "**[Open the full spec](#{link})** · `#{a.rel}` (sha #{String.slice(a.sha, 0, 12)})"
    room = @ask_body_max - String.length(head) - String.length(dl) - String.length(files) - String.length(tail) - 40
    changes = ask_changes(a.changes, room)

    body = head <> dl <> files <> changes <> tail

    if String.length(body) <= @ask_body_max,
      do: body,
      else:
        (String.slice(head <> dl, 0, max(0, @ask_body_max - String.length(tail) - 2)) |> String.trim_trailing()) <>
          "\n\n" <> tail
  end

  defp ask_head(a) do
    cond do
      a.fast ->
        "**Small fix (#{if a.fast.label == "fix", do: "labelled fix", else: "about #{a.fast.est} lines"}), started without waiting for approval.** Reject it if this needs a full spec.\n\n"

      a.revise ->
        "**Revised spec** (the current approval stays until you approve this one).\n\n"

      true ->
        ""
    end
  end

  defp ask_files(files) do
    n = length(files)

    if n > 0,
      do:
        "Files it may change (#{n}):\n#{files |> Enum.take(10) |> Enum.map_join("\n", &"- `#{&1}`")}#{if n > 10, do: "\n- … #{n - 10} more", else: ""}\n\n",
      else: ""
  end

  defp ask_changes(changes, room) do
    ch =
      if Regex.match?(~r/^[-*]\s*…\s*$/u, String.trim(changes)),
        do: "",
        else: changes |> String.trim() |> String.replace(~r/\n{2,}/, "\n")

    if room > 120 and ch != "" do
      if String.length(ch) > room,
        do: (String.slice(ch, 0, room) |> String.replace(~r/\s+\S*$/, "")) <> " …\n\n",
        else: ch <> "\n\n"
    else
      ""
    end
  end

  defp delta_text(nil), do: ""

  defp delta_text(d) do
    clip = fn l -> if String.length(l) > 110, do: String.slice(l, 0, 107) <> "…", else: l end

    nf =
      if d["added_files"] != [],
        do: "; new files: #{d["added_files"] |> Enum.take(6) |> Enum.map_join(", ", &"`#{&1}`")}",
        else: ""

    lines =
      Enum.map(Enum.take(d["removed"], 6), &"− #{clip.(&1)}") ++ Enum.map(Enum.take(d["added"], 8), &"+ #{clip.(&1)}")

    "**Changed since you approved it** (+#{length(d["added"])} −#{length(d["removed"])} lines#{nf}):\n#{Enum.join(lines, "\n")}#{if length(d["added"]) > 8 or length(d["removed"]) > 6, do: "\n…", else: ""}\n\n"
  end

  defp fast_approve(ctx, g, s) do
    at = Store.now(ctx)
    label = if String.downcase(to_string(s.a[:label] || "")) == "fix", do: "fix", else: "small"
    files = if s.p.errors == [] and s.p.gate_files != [], do: s.p.gate_files, else: ["**"]

    g =
      Map.merge(g, %{
        "title" => s.title,
        "state" => "approved",
        "gate_files" => files,
        "submitted" => nil,
        "diff_budget" => @small_fix_budget,
        "fast" => %{"label" => label, "est_lines" => s.est, "at" => at},
        "spec" => %{
          "sha" => s.sha,
          "base_commit" => Store.head(ctx, g),
          "approved_at" => at,
          "ask" => nil,
          "agreement" => nil,
          "rebound" => [],
          "auto" => true
        }
      })

    g = Map.put(g, "branch", g["branch"] || Store.branch_name(ctx, g))
    Store.put(ctx, g)
    emit_fast_approved(ctx, g, s, label, files)

    %{ask: fast_ask(g, s, label), sha: s.sha, gate_files: files, title: s.title, fast: true}
  end

  defp emit_fast_approved(ctx, g, s, label, files) do
    decl = if label == "fix", do: "labelled fix", else: "about #{s.est} lines"

    Store.emit_gate(
      ctx,
      "spec_approved",
      g,
      s.a.owner,
      %{
        "by" => "builder",
        "fast" => true,
        "label" => label,
        "est_lines" => s.est,
        "spec_sha" => s.sha,
        "gate_files" => files,
        "base_commit" => g["spec"]["base_commit"],
        "why" => %{
          "summary" => "small fix declared by the builder (#{decl}); no approval asked, Lili can reject it",
          "by" => "agent",
          "rule" => "small_fix"
        }
      },
      "small fix started without approval: #{s.title}"
    )
  end

  defp fast_ask(g, s, label) do
    changes = SpecText.section(s.p, "changes") || String.replace(s.text, ~r/^---[\s\S]*?---\n/, "")

    %{
      "kind" => "review",
      "takeaway" => String.slice("Small fix started: #{s.title}", 0, 120),
      "body" =>
        ask_body(%{
          rel: g["spec_path"],
          sha: s.sha,
          files: if(s.p.errors != [], do: [], else: s.p.gate_files),
          changes: changes,
          revise: false,
          owner: s.a.owner,
          delta: nil,
          fast: %{label: label, est: s.est}
        }),
      "options" => [
        %{"id" => "approve", "label" => "Fine as a small fix", "consequence" => "nothing changes"},
        %{
          "id" => "reject",
          "label" => "Needs a full spec",
          "consequence" => "the approval is withdrawn; the builder writes and submits a full spec"
        }
      ],
      "recommended" => "approve",
      "allow_free_text" => true,
      "blocking" => false,
      "auto_assume" => false,
      "irreversible_class" => nil,
      "gate" => %{
        "module" => "spec",
        "spec_path" => g["spec_path"],
        "spec_sha" => s.sha,
        "fast" => true,
        "repo" => g["repo"]
      },
      "meanwhile" => "the builder continues; it is already approved"
    }
  end

  def set_ask(ctx, p, ask_id), do: Store.locked(Store.build_file(ctx), fn -> set_ask_locked(ctx, p, ask_id) end)

  defp set_ask_locked(ctx, p, ask_id) do
    g = Store.must_gate(ctx, p)

    cond do
      g["submitted"] -> Store.put(ctx, put_in(g, ["submitted", "ask"], ask_id))
      g["spec"] && g["spec"]["auto"] && !g["spec"]["ask"] -> Store.put(ctx, put_in(g, ["spec", "ask"], ask_id))
      true -> g
    end
  end
end
