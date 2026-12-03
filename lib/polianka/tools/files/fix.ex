defmodule Polianka.Tools.Files.Fix do
  @moduledoc """
  `hub_fix`: small-fix records, their patch checks, the card, and applying an approved fix.
  """

  alias Polianka.Persist.Raw
  alias Polianka.Tools.Files.Store

  @fix_max %{"lines" => 150, "files" => 5}

  # ============================================================== hub_fix

  defp fix_dir(ctx), do: Path.join(Store.topic_dir(ctx), "fix")

  def fixes(ctx) do
    case File.ls(fix_dir(ctx)) do
      {:ok, names} ->
        names
        |> Enum.filter(&Regex.match?(~r/^F\d+\.json$/, &1))
        |> Enum.map(&Store.read_json(Path.join(fix_dir(ctx), &1), nil))
        |> Enum.filter(&(is_map(&1) and Store.fix_n(&1["id"]) > 0))
        |> Enum.sort_by(&Store.fix_n(&1["id"]))

      _ ->
        []
    end
  end

  defp fix_get(ctx, id), do: Store.read_json(Path.join(fix_dir(ctx), "#{id}.json"), nil)
  defp fix_save(ctx, r), do: Store.write_json(Path.join(fix_dir(ctx), "#{r["id"]}.json"), r)

  defp fix_gate(ctx, op, r, extra \\ %{}, takeaway \\ nil) do
    Store.emit(
      ctx,
      "build.gate",
      r["session"],
      Map.merge(
        %{"op" => op, "node" => r["session"], "fix" => r["id"], "diff_sha" => r["diff_sha"], "state" => r["state"]},
        extra
      ),
      takeaway || "fix #{r["id"]} #{String.replace(op, "fix_", "")}"
    )
  end

  @doc false
  def fix(ctx, args) do
    s = ctx.session_id

    if to_string(args["op"] || "submit") == "withdraw" do
      case fixes(ctx) |> Enum.filter(&(&1["session"] == s and &1["state"] == "submitted")) |> List.last() do
        nil ->
          {:ok, %{"text" => "No open fix submission.", "details" => %{}}}

        r ->
          r = %{r | "state" => "withdrawn"}
          fix_save(ctx, r)
          fix_gate(ctx, "fix_withdrawn", r)
          if r["ask"], do: Store.cancel_ask(ctx, r["ask"], "withdrawn")
          {:ok, %{"text" => "Fix #{r["id"]} withdrawn.", "details" => %{"id" => r["id"], "cancel_ask" => r["ask"]}}}
      end
    else
      {rec, ask, cancel} = Store.locked(fix_dir(ctx), fn -> fix_submit(ctx, args) end)
      if cancel, do: Store.cancel_ask(ctx, cancel, "superseded")
      ask_id = Store.create_ask(ctx, ask)
      fix_save(ctx, %{rec | "ask" => ask_id})
      p = Store.present?(ctx)

      {:ok,
       %{
         "text" =>
           "Fix #{rec["id"]} submitted (ask #{ask_id}). The root commits exactly this diff after the manager approves. #{if p, do: "End your turn now.", else: "Do only unblocked work until the decision arrives."}",
         "details" => %{"fix" => rec["id"], "ask" => ask_id, "terminate" => p}
       }}
    end
  end

  @doc "TS patchStats: files and changed lines of a unified diff."
  def patch_stats(patch) do
    {files, add, del, _, _, _} =
      patch
      |> String.split("\n")
      |> Enum.reduce({[], 0, 0, 0, 0, nil}, &patch_line/2)

    %{files: files, lines: add + del, added: add, deleted: del}
  end

  defp strip_prefix(p), do: p |> String.replace(~r/^"|"$/, "") |> String.replace(~r/^[ab]\//, "")

  defp patch_path(line), do: line |> String.slice(4..-1//1) |> String.split("\t") |> hd()

  defp patch_line(line, {fs, a, d, ol, nl, op} = acc) do
    cond do
      ol > 0 or nl > 0 -> hunk_body_line(line, acc)
      String.starts_with?(line, "diff --git ") -> diff_header(line, acc)
      String.starts_with?(line, "--- ") -> {fs, a, d, ol, nl, old_path(patch_path(line))}
      String.starts_with?(line, "+++ ") -> {new_path_files(fs, patch_path(line), op), a, d, ol, nl, op}
      true -> hunk_header(line, acc)
    end
  end

  defp hunk_body_line(line, {fs, a, d, ol, nl, op}) do
    cond do
      String.starts_with?(line, "+") -> {fs, a + 1, d, ol, nl - 1, op}
      String.starts_with?(line, "-") -> {fs, a, d + 1, ol - 1, nl, op}
      String.starts_with?(line, "\\") -> {fs, a, d, ol, nl, op}
      true -> {fs, a, d, ol - 1, nl - 1, op}
    end
  end

  defp diff_header(line, {fs, a, d, ol, nl, _op}) do
    case Regex.run(~r/^diff --git (\S+) (\S+)$/, line) do
      [_, _, b] -> {add_u(fs, strip_prefix(b)), a, d, ol, nl, nil}
      _ -> {fs, a, d, ol, nl, nil}
    end
  end

  defp old_path("/dev/null"), do: nil
  defp old_path(p), do: strip_prefix(p)

  defp new_path_files(fs, p, op) do
    cond do
      p != "/dev/null" -> add_u(fs, strip_prefix(p))
      op -> add_u(fs, op)
      true -> fs
    end
  end

  defp hunk_header(line, {fs, a, d, ol, nl, op}) do
    case Regex.run(~r/^@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))? @@/, line) do
      [_ | caps] ->
        [o, n] =
          Enum.map(caps ++ List.duplicate("", 2 - length(caps)), fn
            "" -> 1
            x -> String.to_integer(x)
          end)

        {fs, a, d, o, n, op}

      _ ->
        {fs, a, d, ol, nl, op}
    end
  end

  defp add_u(fs, f), do: if(f in fs, do: fs, else: fs ++ [f])

  def bad_paths(files) do
    Enum.filter(files, fn f ->
      f == "" or String.starts_with?(f, "/") or ".." in String.split(f, "/") or f == "dev" or
        String.starts_with?(f, "dev/") or f == ".git" or String.starts_with?(f, ".git/") or
        String.contains?(f, "/.git/")
    end)
  end

  defp sha_tagged(s), do: "sha256:" <> (:crypto.hash(:sha256, s) |> Base.encode16(case: :lower))

  defp fix_submit(ctx, a) do
    rc = String.trim(to_string(a["root_cause"] || ""))

    errs =
      if(rc == "", do: ["root_cause: one paragraph; its first line becomes the commit subject"], else: []) ++
        if !a["diff_path"] && !a["worktree"],
          do: ["diff_path: the proposed diff (or worktree: your fix worktree)"],
          else: []

    if errs != [], do: Store.fail("invalid", Enum.join(errs, "; "))
    ids = Enum.map(fixes(ctx), &Store.fix_n(&1["id"]))
    id = "F#{if ids == [], do: 1, else: Enum.max(ids) + 1}"
    {patch, diff_rel} = fix_diff(ctx, a, id)
    st = check_patch(ctx, patch)
    cancel = supersede_open(ctx, id)
    rec = fix_record(ctx, a, %{id: id, rc: rc, patch: patch, diff_rel: diff_rel, st: st})
    fix_save(ctx, rec)

    fix_gate(
      ctx,
      "fix_submitted",
      rec,
      %{"stats" => rec["stats"], "files" => rec["files"]},
      "fix #{id} submitted: #{rc |> String.split("\n") |> hd() |> String.slice(0, 100)}"
    )

    {rec, fix_ask(rec, patch), cancel}
  end

  defp fix_diff(ctx, a, id) do
    if a["worktree"] do
      f = ctx[:worktree] || Store.fail("not_found", "no worktree manager")

      text =
        case f.(%{"op" => "diff", "name" => a["worktree"]}) do
          {:ok, %{"text" => t}} -> t
          {:ok, t} when is_binary(t) -> t
          other -> Store.fail("not_found", "worktree diff failed: #{inspect(other)}")
        end
        |> full_wt_diff(ctx)

      rel = "dev/sessions/#{Store.session_dir_name(ctx, ctx.session_id)}/fix/#{id}.patch"
      File.mkdir_p!(Path.dirname(Store.abs(ctx, rel)))
      Raw.write!(:workfile, Store.abs(ctx, rel), text)
      {text, rel}
    else
      p = Store.contained!(ctx, a["diff_path"], "diff_path")
      unless File.regular?(p), do: Store.fail("not_found", "no diff at #{a["diff_path"]}")
      {File.read!(p), Store.rel(ctx, p)}
    end
  end

  defp check_patch(ctx, patch) do
    if String.trim(patch) == "", do: Store.fail("empty", "the diff is empty")
    st = patch_stats(patch)
    m = Map.merge(@fix_max, ctx[:fix_max] || %{})
    nf = length(st.files)

    if st.lines > m["lines"] or nf > m["files"],
      do:
        Store.fail(
          "too_big",
          "too big for a fix — draft a build spec (hub_spec): #{st.lines} changed lines in #{nf} files (limit #{m["lines"]} lines / #{m["files"]} files)"
        )

    bad = bad_paths(patch_paths(patch))

    if bad != [],
      do:
        Store.fail(
          "bad_paths",
          "a fix may only change files of the main checkout (not dev/, .git or outside the repo): #{Enum.join(bad, ", ")}"
        )

    chk = Store.git(Store.repo(ctx), ["apply", "--check", "--whitespace=nowarn", "-"], patch)

    if chk.code != 0,
      do:
        Store.fail(
          "not_applies",
          "the diff doesn't apply to the current checkout; rebase it on HEAD and resubmit: #{chk.stdout |> String.trim() |> String.slice(0, 500)}"
        )

    st
  end

  defp supersede_open(ctx, id) do
    Enum.reduce(fixes(ctx), nil, fn old, acc ->
      if old["session"] == ctx.session_id and old["state"] == "submitted" do
        old = Map.merge(old, %{"state" => "stale", "superseded_by" => id})
        fix_save(ctx, old)
        fix_gate(ctx, "fix_superseded", old, %{"superseded_by" => id})
        old["ask"]
      else
        acc
      end
    end)
  end

  defp fix_record(ctx, a, %{id: id, rc: rc, patch: patch, diff_rel: diff_rel, st: st}) do
    evidence =
      Enum.map(a["evidence"] || [], fn
        e when is_binary(e) -> %{"ref" => e}
        e -> e
      end)

    %{
      "schema" => "polianka.fix/1",
      "id" => id,
      "session" => ctx.session_id,
      "state" => "submitted",
      "root_cause" => rc,
      "evidence" => evidence,
      "diff_path" => diff_rel,
      "diff_sha" => sha_tagged(patch),
      "base_commit" => Store.head(ctx, nil),
      "stats" => %{"lines" => st.lines, "files" => length(st.files)},
      "files" => st.files,
      "tests" => a["tests"] || [],
      "risk" => a["risk"],
      "ask" => nil,
      "commit" => nil,
      "why" => nil,
      "submitted_at" => Store.now(ctx),
      "worktree" => a["worktree"]
    }
  end

  # hub_worktree diff text: a "N files, M lines" header, then the diff; a big diff is truncated
  # with the full text saved under dev/sessions. Never submit the truncated text as the fix.
  defp full_wt_diff(text, ctx) do
    [head | rest] = String.split(text, "\n", parts: 2)
    body = Enum.join(rest, "")

    cond do
      m = Regex.run(~r/\(truncated; full diff at (.+)\)$/, head) ->
        p = Polianka.GitLock.realpath(List.last(m))
        d = Polianka.GitLock.realpath(Store.dev_dir(ctx))
        unless String.starts_with?(p, d <> "/"), do: Store.fail("not_found", "the full worktree diff is not under dev/")

        case File.read(p) do
          {:ok, t} -> t
          _ -> Store.fail("not_found", "the worktree diff was truncated and the full diff #{p} is unreadable")
        end

      Regex.match?(~r/^\d+ files, \d+ lines/, head) ->
        body

      true ->
        text
    end
  end

  @doc "Every path a patch touches, including rename/copy sources and deleted files."
  def patch_paths(patch) do
    strip = fn p ->
      p |> String.split("\t") |> hd() |> String.replace(~r/^"|"$/, "") |> String.replace(~r/^[ab]\//, "")
    end

    extra =
      for line <- String.split(patch, "\n"),
          [_, p] <- [Regex.run(~r/^(?:--- |rename from |copy from )(.+)$/, line)],
          q = strip.(p),
          q != "/dev/null",
          do: q

    Enum.uniq(patch_stats(patch).files ++ extra)
  end

  defp fix_ask(r, patch) do
    first = r["root_cause"] |> String.split("\n") |> hd() |> String.slice(0, 90)
    tests = fix_ask_tests(r["tests"])
    ev = fix_ask_evidence(r["evidence"])
    shown = if String.length(patch) > 9000, do: String.slice(patch, 0, 9000) <> "\n… (truncated)\n", else: patch

    passing =
      r["tests"] != [] and Enum.all?(r["tests"], &Regex.match?(~r/pass|ok|green/i, to_string(&1["after"] || "")))

    %{
      "kind" => "review",
      "takeaway" => String.slice("Approve fix #{r["id"]}: #{first}", 0, 120),
      "body" =>
        "**Root cause:** #{r["root_cause"]}\n\n**Evidence:**\n#{ev}\n\n**Tests:**\n#{tests}\n\n**Risk:** #{r["risk"] || "(not stated)"}\n\n**Diff** (#{r["stats"]["lines"]} lines, #{r["stats"]["files"]} files, #{String.slice(r["diff_sha"], 0, 19)}):\n```diff\n#{shown}```",
      "options" => fix_ask_options(),
      "recommended" => if(passing, do: "approve", else: nil),
      "allow_free_text" => true,
      "blocking" => true,
      "auto_assume" => false,
      "irreversible_class" => "fix_diff",
      "gate" => %{
        "module" => "fix",
        "fix" => r["id"],
        "diff" => if(String.length(patch) > 60000, do: nil, else: patch),
        "diff_sha" => r["diff_sha"],
        "diff_path" => r["diff_path"],
        "stats" => r["stats"]
      },
      "meanwhile" => "the fix session waits; the checkout is unchanged"
    }
  end

  defp fix_ask_tests([]), do: "- (no tests given)"

  defp fix_ask_tests(tests) do
    Enum.map_join(tests, "\n", fn t ->
      "- `#{t["cmd"]}`: #{t["before"] || "?"} → #{t["after"] || "?"}#{if t["where"], do: " (#{t["where"]})", else: ""}"
    end)
  end

  defp fix_ask_evidence([]), do: "- (none)"

  defp fix_ask_evidence(evidence) do
    Enum.map_join(evidence, "\n", fn e ->
      "- #{e["ref"]}#{if e["excerpt"], do: "\n  > " <> (e["excerpt"] |> String.replace("\n", "\n  > ") |> String.slice(0, 600)), else: ""}"
    end)
  end

  defp fix_ask_options do
    [
      %{
        "id" => "approve",
        "label" => "Approve and commit",
        "consequence" => "the root applies exactly this diff and commits it"
      },
      %{
        "id" => "edit",
        "label" => "Edit diagnosis",
        "consequence" => "your text goes to the fix session; it resubmits"
      },
      %{"id" => "reject", "label" => "Reject", "consequence" => "nothing changes"},
      %{"id" => "spec", "label" => "Make it a build spec", "consequence" => "the session drafts a spec instead"}
    ]
  end

  @doc "fix_diff answer (TS fix.ts onAskAnswered): approve commits exactly the diff."
  def on_fix_answered(ctx, ask, ans) do
    id = to_string(get_in(ask, ["gate", "fix"]) || "")
    r = fix_get(ctx, id)
    opt = to_string(ans["option"] || "")
    text = ans["text"]

    cond do
      is_nil(r) ->
        %{"outcome" => "failed", "deliver" => "Fix #{id} has no record."}

      ans["actor"] != "human" ->
        %{"outcome" => "ignored", "deliver" => "A fix diff is approved only by Lili; the ask stays open."}

      r["state"] != "submitted" and not (r["state"] == "approved" and opt == "approve") ->
        %{"outcome" => "ignored", "deliver" => "Fix #{id} is #{r["state"]}; nothing to do."}

      true ->
        why = %{
          "summary" =>
            if(Store.blank?(text), do: "Lili chose #{if opt == "", do: "free text", else: opt}", else: "Lili: #{text}"),
          "by" => "human",
          "evidence" => [%{"ref" => ask["id"]}]
        }

        fix_decide(ctx, r, id, opt, why, text)
    end
  end

  defp fix_decide(ctx, r, id, "approve", why, text), do: fix_commit(ctx, r, id, why, text)

  defp fix_decide(ctx, r, id, "spec", why, text) do
    r = Map.merge(r, %{"state" => "rejected", "why" => why, "note" => "converted to a build spec"})
    fix_save(ctx, r)
    fix_gate(ctx, "fix_to_spec", r, %{"by" => "human", "why" => why})

    %{
      "outcome" => "spec",
      "convert" => "spec",
      "deliver" =>
        "Lili wants fix #{id} as a build spec instead. Draft it with hub_spec{op:\"draft\"} (link the diff #{r["diff_path"]}).#{if Store.blank?(text), do: "", else: " Her note: \"#{text}\""}"
    }
  end

  defp fix_decide(ctx, r, id, opt, why, text) do
    if opt == "edit" or (opt == "" and not Store.blank?(text)) do
      fix_edit(ctx, r, id, why, text)
    else
      fix_reject(ctx, r, id, why, text)
    end
  end

  defp fix_edit(ctx, r, id, why, text) do
    r = Map.merge(r, %{"state" => "drafting", "why" => why})
    fix_save(ctx, r)
    fix_gate(ctx, "fix_edit", r, %{"by" => "human", "why" => why})

    %{
      "outcome" => "edit",
      "deliver" =>
        "Lili edited the diagnosis of fix #{id}: \"#{text || ""}\". Update the diff and resubmit (hub_fix submit); this is a new F-number."
    }
  end

  defp fix_reject(ctx, r, id, why, text) do
    r = Map.merge(r, %{"state" => "rejected", "why" => why})
    fix_save(ctx, r)
    fix_gate(ctx, "fix_rejected", r, %{"by" => "human", "why" => why})
    %{"outcome" => "rejected", "deliver" => "Lili rejected fix #{id}#{Store.q(text)}."}
  end

  @doc """
  recovery_apply{kind: "fix", ref} (TS fix.ts applyApproved): re-run the commit of an approved fix whose
  commit was interrupted (record approved or still submitted). `{:ok, commit}` or `{:error, detail}`.
  """
  def apply_approved(ctx, id) do
    id = to_string(id || "")
    r = Regex.match?(~r/^F\d+$/, id) && fix_get(ctx, id)

    if is_map(r) and r["state"] in ["approved", "submitted"] do
      res =
        on_fix_answered(ctx, %{"id" => r["ask"] || "recovery", "gate" => %{"fix" => id}}, %{
          "option" => "approve",
          "actor" => "human",
          "via" => "recovery"
        })

      if res["outcome"] == "committed", do: {:ok, res["commit"]}, else: {:error, res["deliver"] || "not applicable"}
    else
      {:error, "fix #{id} is not awaiting a commit"}
    end
  end

  defp fix_commit(ctx, r, id, why, text) do
    patch =
      case File.read(Store.abs(ctx, r["diff_path"])) do
        {:ok, p} -> p
        _ -> ""
      end

    if patch == "" or sha_tagged(patch) != r["diff_sha"] do
      fix_diff_stale(ctx, r, id)
    else
      fix_save(ctx, %{r | "state" => "approved"})

      subject =
        r["root_cause"]
        |> String.split("\n")
        |> hd()
        |> String.replace(~r/\s+/, " ")
        |> String.trim()
        |> String.slice(0, 72)

      case commit_patch(Store.repo(ctx), patch, subject) do
        {:ok, sha, files} -> fix_committed(ctx, r, id, why, text, {sha, files, subject})
        {:error, code, detail} -> fix_no_longer_applies(ctx, r, id, code, detail)
      end
    end
  end

  defp fix_diff_stale(ctx, r, id) do
    r = Map.merge(r, %{"state" => "stale", "note" => "the diff file changed after submission"})
    fix_save(ctx, r)
    fix_gate(ctx, "fix_stale", r, %{"why" => %{"summary" => r["note"], "by" => "rule", "rule" => "diff_sha"}})

    %{
      "outcome" => "stale",
      "deliver" =>
        "Fix #{id}: the diff file changed after you submitted it, so the approval doesn't bind. Resubmit (hub_fix submit)."
    }
  end

  defp fix_committed(ctx, r, id, why, text, {sha, files, subject}) do
    r = Map.merge(r, %{"state" => "committed", "commit" => sha, "why" => why})
    fix_save(ctx, r)

    fix_gate(
      ctx,
      "fix_committed",
      r,
      %{"commit" => sha, "by" => "human", "files" => files, "why" => why},
      "fix #{id} committed as #{String.slice(sha, 0, 8)}: #{subject}"
    )

    %{
      "outcome" => "committed",
      "commit" => sha,
      "remove_worktree" => r["worktree"],
      "deliver" =>
        "Lili approved fix #{id}; the root committed it as #{String.slice(sha, 0, 12)} (\"#{subject}\").#{if Store.blank?(text), do: "", else: " Her note: \"#{text}\""}"
    }
  end

  defp fix_no_longer_applies(ctx, r, id, code, detail) do
    r = Map.merge(r, %{"state" => "stale", "note" => "#{code}: #{detail}"})
    fix_save(ctx, r)

    fix_gate(
      ctx,
      "fix_stale",
      r,
      %{"why" => %{"summary" => r["note"], "by" => "rule", "rule" => code}},
      "fix #{id} no longer applies"
    )

    %{
      "outcome" => "stale",
      "deliver" =>
        "Fix #{id} was approved but no longer applies to the checkout (#{code}: #{detail}). Rebase the diff on HEAD and resubmit (hub_fix submit)."
    }
  end

  # apply + commit hold the repo's write lock (Polianka.GitLock), so they never race other
  # git writes from this node or leave a stale index.lock behind
  defp commit_patch(repo, patch, msg) do
    case Polianka.GitLock.with_lock(repo, fn -> commit_patch_locked(repo, patch, msg) end) do
      {:error, :lock_timeout} -> {:error, "busy", "another git write in #{repo} held the lock for 60 s"}
      r -> r
    end
  end

  defp commit_patch_locked(repo, patch, msg) do
    files = patch_paths(patch)

    dirty =
      Store.git(repo, ["status", "--porcelain", "--" | files]).stdout
      |> String.split("\n")
      |> Enum.reject(&(String.trim(&1) == ""))
      |> Enum.map(&String.slice(&1, 3..-1//1))

    cond do
      files == [] ->
        {:error, "empty", "the diff is empty"}

      dirty != [] ->
        {:error, "conflict", "uncommitted changes in #{Enum.join(dirty, ", ")}"}

      (c = Store.git(repo, ["apply", "--check", "--index", "--whitespace=nowarn", "-"], patch)).code != 0 ->
        {:error, "not_applies", String.trim(c.stdout) |> String.slice(0, 1000)}

      (c = Store.git(repo, ["apply", "--index", "--whitespace=nowarn", "-"], patch)).code != 0 ->
        {:error, "not_applies", String.trim(c.stdout) |> String.slice(0, 1000)}

      (c = Store.git(repo, ["commit", "-q", "-m", msg, "--" | files])).code != 0 ->
        Store.git(repo, ["apply", "-R", "--index", "--whitespace=nowarn", "-"], patch)
        {:error, "commit_failed", String.trim(c.stdout) |> String.slice(0, 1000)}

      true ->
        {:ok, String.trim(Store.git(repo, ["rev-parse", "HEAD"]).stdout), files}
    end
  end
end
