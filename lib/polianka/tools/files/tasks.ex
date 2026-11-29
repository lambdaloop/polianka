defmodule Polianka.Tools.Files.Tasks do
  @moduledoc """
  Task registration and spec-edit reactions for an approved spec, and the build summary.
  """

  alias Polianka.Boundary.TaskFile
  alias Polianka.Persist.Raw

  require Logger
  alias Polianka.Tools.Files.SpecText
  alias Polianka.Tools.Files.Store
  alias Polianka.Tools.Files.BuildError

  @lock_files ~r/(^|\/)(?:[^\/]*\.lock|pixi\.lock|package-lock\.json|uv\.lock)$/

  @doc false
  def amend(ctx, g, a) do
    la = g["last_approved"]
    prev = g["spec"] || la
    prev_text = Store.read_snap((g["spec"] && g["spec"]["snap"]) || (la && la["snap"]))

    old =
      cond do
        g["spec"] -> g["gate_files"]
        prev_text -> SpecText.parse_spec(prev_text).gate_files
        true -> g["gate_files"]
      end

    files = if a.p.errors != [], do: old, else: a.p.gate_files
    added = SpecText.widened_files(old, files)
    removed = Enum.reject(old, &(&1 in files))
    at = Store.now(ctx)
    note = String.slice(a.note, 0, 300)

    g = amended_gate(ctx, g, a, prev, %{at: at, files: files, note: note, added: added, removed: removed})
    Store.put(ctx, g)
    emit_amended(ctx, g, a, note, %{files: files, added: added, removed: removed})

    %{
      ask: nil,
      sha: a.sha,
      gate_files: files,
      title: g["title"],
      amended: true,
      amendment: %{"note" => a.note, "added_files" => added, "removed_files" => removed}
    }
  end

  defp amended_gate(ctx, g, a, prev, %{at: at, files: files, note: note, added: added, removed: removed}) do
    Map.merge(g, %{
      "spec" => amended_spec(ctx, g, a, prev, at),
      "state" => if(g["state"] == "integrating", do: "integrating", else: "approved"),
      "gate_files" => files,
      "submitted" => nil,
      "last_approved" => nil,
      "amendments" =>
        (g["amendments"] || []) ++
          [
            %{
              "at" => at,
              "sha" => a.sha,
              "note" => note,
              "kind" => a.kind,
              "added_files" => added,
              "removed_files" => removed
            }
          ]
    })
  end

  defp amended_spec(ctx, g, a, prev, at) do
    keep = g["spec"]
    snap = Store.snapshot(ctx, g["spec_path"], a.text, a.sha)

    %{
      "sha" => a.sha,
      "base_commit" => prev["base_commit"],
      "approved_at" => (keep && keep["approved_at"]) || at,
      "ask" => prev["ask"],
      "agreement" => (keep && keep["agreement"]) || g["last_agreement"],
      "rebound" => (keep && keep["rebound"]) || [],
      "snap" => snap
    }
    |> then(&if(keep && keep["auto"], do: Map.put(&1, "auto", true), else: &1))
  end

  defp emit_amended(ctx, g, a, note, %{files: files, added: added, removed: removed}) do
    Store.emit_gate(
      ctx,
      "spec_amended",
      g,
      a.owner,
      %{
        "by" => a.owner,
        "kind" => a.kind,
        "note" => note,
        "spec_sha" => a.sha,
        "gate_files" => files,
        "added_files" => added,
        "removed_files" => removed,
        "why" => %{
          "summary" => if(a.kind == "requested", do: "folded in without a new approval: #{a.note}", else: a.note),
          "by" => "agent",
          "rule" => "amend"
        }
      },
      "build spec amended#{if a.kind == "requested", do: " (as Lili asked)", else: ""}: #{g["title"] || g["spec_path"]}"
    )
  end

  # ---------------------------------------------------------- tasks / summary

  defp load_tasks_all(ctx) do
    case TaskFile.parse_tasks(Store.read_json(Store.tasks_file(ctx), nil)) do
      {:ok, specs} -> specs
      {:error, _refused} -> []
    end
  end

  defp save_tasks_all(ctx, [one]),
    do: Store.write_json(Store.tasks_file(ctx), Map.put(one, "schema", "polianka.tasks/2"))

  defp save_tasks_all(ctx, all),
    do: Store.write_json(Store.tasks_file(ctx), %{"schema" => "polianka.tasks/2", "specs" => all})

  def tasks_of(ctx, p),
    do: (Enum.find(load_tasks_all(ctx), &(&1["spec_path"] == Store.rel(ctx, p))) || %{})["tasks"] || []

  def validate_tasks(g, tasks) do
    {errors, _} =
      tasks
      |> Enum.with_index(1)
      |> Enum.reduce({[], MapSet.new()}, fn {t, i}, {errs, ids} ->
        id = t["id"] || "##{i}"
        e = []
        e = if t["id"] && !Regex.match?(~r/^B\d+$/, t["id"]), do: e ++ ["#{id}: task ids are B<n>"], else: e
        e = if t["id"] && MapSet.member?(ids, t["id"]), do: e ++ ["#{id}: duplicate id"], else: e
        e = if Store.blank?(t["title"]), do: e ++ ["#{id}: title missing"], else: e
        owns = if is_list(t["owns"]), do: t["owns"], else: []
        e = if owns == [], do: e ++ ["#{id}: owns must list the files it changes"], else: e

        e =
          e ++
            for o <- owns,
                not Enum.any?(g["gate_files"], &SpecText.glob_covers(&1, o)),
                do: "owns_outside_spec: #{id} owns #{o}, which is not in the spec's Files and interfaces"

        e = e ++ for d <- t["deps"] || [], not Enum.any?(tasks, &(&1["id"] == d)), do: "#{id}: unknown dep #{d}"
        {errs ++ e, if(t["id"], do: MapSet.put(ids, t["id"]), else: ids)}
      end)

    idx = Enum.with_index(tasks, 1)

    warnings =
      for {a, i} <- idx,
          {b, j} <- idx,
          i < j,
          ov = Enum.filter(a["owns"] || [], fn x -> Enum.any?(b["owns"] || [], &SpecText.globs_overlap(x, &1)) end),
          ov != [],
          do:
            "#{a["id"] || i} and #{b["id"] || j} overlap on #{Enum.join(ov, ", ")}: they can't be live at the same time"

    %{errors: errors, warnings: warnings}
  end

  def register_tasks(ctx, a) do
    g = Store.must_gate(ctx, a.spec_path)

    unless g["state"] in ["approved", "integrating"],
      do:
        Store.fail(
          "spec_not_approved",
          "the spec #{g["spec_path"]} is #{g["state"]}; tasks are registered after approval"
        )

    input =
      cond do
        is_list(a[:tasks]) ->
          a[:tasks]

        a[:path] ->
          case Store.read_json(Store.contained!(ctx, a.path, "tasks path"), nil) do
            nil -> Store.fail("not_found", "can't read #{a.path}")
            l when is_list(l) -> l
            m -> m["tasks"]
          end

        true ->
          nil
      end

    unless is_list(input),
      do:
        Store.fail("invalid", "give tasks:[{title, owns, deps?, accept?, budget?}] or a path to a JSON file with them")

    Store.locked(Store.tasks_file(ctx), fn -> register_tasks_locked(ctx, a, g, input) end)
  end

  # a tasks file that exists but cannot be read is never replaced: that would drop every other spec's tasks
  defp tasks_unreadable?(ctx) do
    f = Store.tasks_file(ctx)

    File.exists?(f) and
      match?({:error, _}, TaskFile.parse_tasks(Store.read_json(f, :unreadable)))
  end

  defp register_tasks_locked(ctx, a, g, input) do
    if tasks_unreadable?(ctx) do
      msg =
        "the topic's build/tasks.json cannot be read: fix or remove it, registering now would drop the other specs' tasks"

      %{"ok" => false, "errors" => [msg], "warnings" => [], "tasks" => []}
    else
      register_tasks_readable(ctx, a, g, input)
    end
  end

  defp register_tasks_readable(ctx, a, g, input) do
    all = load_tasks_all(ctx)

    cur =
      Enum.find(all, &(&1["spec_path"] == g["spec_path"])) ||
        %{"spec_path" => g["spec_path"], "spec_sha" => g["spec"] && g["spec"]["sha"], "tasks" => []}

    draft = number_drafts(all, input)
    v = validate_tasks(g, draft)

    if v.errors != [] do
      %{"ok" => false, "errors" => v.errors, "warnings" => v.warnings, "tasks" => cur["tasks"]}
    else
      {tasks, created} = Enum.reduce(draft, {cur["tasks"], []}, &merge_task/2)

      cur = %{cur | "tasks" => tasks} |> Map.put("spec_sha", g["spec"] && g["spec"]["sha"])
      save_tasks_all(ctx, Enum.reject(all, &(&1["spec_path"] == g["spec_path"])) ++ [cur])
      emit_created(ctx, a, g, created)
      %{"ok" => true, "errors" => [], "warnings" => v.warnings, "tasks" => tasks}
    end
  end

  defp number_drafts(all, input) do
    used = for s <- all, t <- s["tasks"], n = Store.fix_n(t["id"]), n > 0, do: n
    start = if used == [], do: 1, else: Enum.max(used) + 1

    {draft, _} =
      Enum.map_reduce(input, start, fn t, n -> if t["id"], do: {t, n}, else: {Map.put(t, "id", "B#{n}"), n + 1} end)

    draft
  end

  defp emit_created(ctx, a, g, created) do
    for t <- created,
        do:
          Store.emit(
            ctx,
            "build.task",
            a.node,
            %{"op" => "created", "task" => Map.put(t, "spec", g["spec_path"])},
            "build task #{t["id"]}: #{t["title"]}"
          )
  end

  defp merge_task(t, {ts, cr}) do
    old = Enum.find(ts, &(&1["id"] == t["id"]))

    nt = %{
      "id" => t["id"],
      "title" => to_string(t["title"]),
      "owns" => t["owns"] || [],
      "deps" => t["deps"] || [],
      "accept" => t["accept"] || [],
      "budget" => t["budget"],
      "status" => (old && old["status"]) || "todo",
      "session" => old && old["session"],
      "commit" => old && old["commit"],
      "review" => old && old["review"]
    }

    if old, do: {Enum.map(ts, &if(&1["id"] == t["id"], do: nt, else: &1)), cr}, else: {ts ++ [nt], cr ++ [nt]}
  end

  # ---------------------------------------------------------- spec edited (R46, TS spec.ts onSpecEdited)

  @doc """
  The spec file changed (edit_doc, tool write/edit). Lili's edit of an approved spec re-binds (D36);
  an agent edit adds no files -> folded in as an amendment, adds files -> back to drafting (restart);
  an agent edit of a submitted spec withdraws the pending approval. No-op when the sha is unchanged.
  Returns `%{"op" => none|spec_rebound|spec_superseded|spec_stale|spec_amended, ...}`.
  """
  def on_spec_edited(ctx, spec_path, by, node \\ nil) when by in ["human", "agent"] do
    g = Store.get(ctx, spec_path)

    g =
      if g && g["submitted"] && by == "human" do
        case current_spec_sha(ctx, g) do
          nil -> g
          sha -> Store.put(ctx, %{g | "submitted" => Map.put(g["submitted"], "sha", sha)})
        end
      else
        g
      end

    cond do
      g == nil ->
        %{"op" => "none"}

      g["submitted"] && by == "human" && !g["spec"] ->
        %{"op" => "none"}

      g["submitted"] && by == "agent" && !(g["spec"] && g["submitted"]["revise"]) ->
        if current_spec_sha(ctx, g) == g["submitted"]["sha"], do: %{"op" => "none"}, else: spec_stale(ctx, g, node)

      !g["spec"] or g["state"] not in ["approved", "integrating"] ->
        %{"op" => "none"}

      true ->
        spec_edited_approved(ctx, g, by, node)
    end
  end

  defp current_spec_sha(ctx, g) do
    case File.read(Store.abs(ctx, g["spec_path"])) do
      {:ok, t} -> SpecText.spec_sha(t)
      _ -> nil
    end
  end

  defp spec_stale(ctx, g, node) do
    ask = g["submitted"]["ask"]
    g = Store.put(ctx, Map.merge(g, %{"state" => "drafting", "submitted" => nil}))

    Store.emit_gate(
      ctx,
      "state",
      g,
      node || g["owner"],
      %{
        "by" => node || "agent",
        "stale" => true,
        "ask" => ask,
        "why" => %{
          "summary" => "the spec changed after it was submitted; the pending approval was withdrawn — resubmit",
          "by" => "rule",
          "rule" => "spec_sha"
        }
      },
      "build spec changed after submission: #{g["title"] || g["spec_path"]} (approval request withdrawn)"
    )

    %{
      "op" => "spec_stale",
      "ask" => ask,
      "deliver" =>
        "You changed #{g["spec_path"]} after submitting it, so Lili's pending approval was withdrawn (it would approve a text that no longer exists). Finish editing, then submit again (hub_spec submit)."
    }
  end

  defp spec_edited_approved(ctx, g, by, node) do
    case File.read(Store.abs(ctx, g["spec_path"])) do
      {:error, _} ->
        %{"op" => "none"}

      {:ok, text} ->
        sha = SpecText.spec_sha(text)
        p = SpecText.parse_spec(text)

        cond do
          sha == g["spec"]["sha"] ->
            %{"op" => "none"}

          by == "human" ->
            spec_rebound(ctx, g, p, text, sha)

          p.errors == [] and SpecText.widened_files(g["gate_files"], p.gate_files) == [] ->
            spec_amended(ctx, g, p, text, sha, node)

          true ->
            spec_superseded(ctx, g, sha, node)
        end
    end
  end

  defp spec_rebound(ctx, g, p, text, sha) do
    removed = Enum.reject(g["gate_files"], &(&1 in p.gate_files))
    added = Enum.reject(p.gate_files, &(&1 in g["gate_files"]))

    spec =
      Map.merge(g["spec"], %{
        "rebound" => (g["spec"]["rebound"] || []) ++ [%{"sha" => sha, "at" => Store.now(ctx), "by" => "human"}],
        "sha" => sha,
        "snap" => Store.snapshot(ctx, g["spec_path"], text, sha)
      })

    g = Store.put(ctx, Map.merge(g, %{"spec" => spec, "gate_files" => p.gate_files}))

    Store.emit_gate(
      ctx,
      "spec_rebound",
      g,
      g["owner"],
      %{"by" => "human", "spec_sha" => sha, "removed_files" => removed, "added_files" => added},
      "Lili edited the approved spec #{g["title"] || g["spec_path"]}; approval kept"
    )

    changed = changed_since_base(ctx, g)
    out = Enum.filter(removed, fn f -> Enum.any?(changed, &(SpecText.glob_match(&1, f) or &1 == f)) end)

    %{
      "op" => "spec_rebound",
      "removed_files" => removed,
      "added_files" => added,
      "deliver" =>
        "Lili edited your spec #{g["spec_path"]}; the approval re-binds to the new version (sha #{String.slice(sha, 0, 12)}). Re-read it." <>
          if(added != [], do: " Added files: #{Enum.join(added, ", ")}.", else: "") <>
          if(removed != [], do: " Removed files: #{Enum.join(removed, ", ")}.", else: "") <>
          if(out != [],
            do: " You already changed #{Enum.join(out, ", ")}, which left the list: revert those changes.",
            else: ""
          )
    }
  end

  defp spec_amended(ctx, g, p, text, sha, node) do
    am =
      amend(ctx, g, %{
        text: text,
        p: p,
        sha: sha,
        note: "edited the approved spec; no new files, so the approval carries over",
        kind: "auto",
        owner: node || g["owner"] || ""
      })

    %{
      "op" => "spec_amended",
      "added_files" => am.amendment["added_files"],
      "removed_files" => am.amendment["removed_files"],
      "deliver" =>
        "Your edit of #{g["spec_path"]} adds no files to the approved list, so Lili's approval carries over; it is recorded as an amendment. (If Lili asked for the change, say so next time with hub_spec submit {amend: \"<what she asked>\"}; a change that adds files needs hub_spec submit.)"
    }
  end

  defp put_superseded(ctx, g) do
    s = g["spec"]

    Store.put(
      ctx,
      Map.merge(g, %{
        "last_approved" => %{
          "sha" => s["sha"],
          "snap" => s["snap"],
          "base_commit" => s["base_commit"],
          "ask" => s["ask"],
          "agreement" => s["agreement"]
        },
        "state" => "drafting",
        "spec" => nil,
        "submitted" => nil
      })
    )
  end

  defp spec_superseded(ctx, g, sha, node) do
    sessions = Enum.uniq(Enum.filter([g["owner"] | g["sessions"] || []], &is_binary/1))
    g = put_superseded(ctx, g)

    Store.emit_gate(
      ctx,
      "spec_superseded",
      g,
      node || g["owner"],
      %{
        "by" => node || "agent",
        "spec_sha" => sha,
        "why" => %{
          "summary" => "an agent edited the approved spec; it needs re-approval",
          "by" => "rule",
          "rule" => "D36"
        }
      },
      "approved spec #{g["title"] || g["spec_path"]} edited by an agent: needs re-approval"
    )

    %{
      "op" => "spec_superseded",
      "restart" => %{"sessions" => sessions},
      "deliver" =>
        "You added files to the approved spec #{g["spec_path"]}, so the approval is paused (D36). If Lili asked for this change, run hub_spec submit {amend: \"<what she asked and who relayed it>\"}: it is recorded and no new approval is needed. Otherwise hub_spec submit asks her ONCE, showing only what changed since she approved."
    }
  end

  @doc """
  An agent write/edit of `path` (TS root.ts onAgentFileWrite): for a `dev/specs/*.md` file runs
  `on_spec_edited/4`, cancels a withdrawn ask, restarts gated sessions via `ctx[:restart]` and sends
  the `polianka.build_gate` note to the writer via `ctx[:send]`. Returns the on_spec_edited result.
  """
  def on_agent_file_write(ctx, path, cwd \\ nil) do
    rel = Store.rel(ctx, Path.expand(to_string(path), cwd || Store.repo(ctx)))

    if path && Regex.match?(~r/^dev\/specs\/[^\/]+\.md$/, rel) do
      r = on_spec_edited(ctx, rel, "agent", ctx.session_id)
      if r["op"] == "spec_stale" and r["ask"], do: Store.cancel_ask(ctx, r["ask"], "spec_changed")
      with %{"sessions" => [_ | _] = ss} <- r["restart"], f when is_function(f, 1) <- ctx[:restart], do: f.(ss)

      if r["deliver"] && is_function(ctx[:send], 2),
        do: ctx.send.(ctx.session_id, "[polianka.build_gate] " <> r["deliver"])

      r
    else
      %{"op" => "none"}
    end
  rescue
    e in BuildError ->
      Logger.warning("spec edit check: #{e.message}")
      %{"op" => "none"}
  end

  @doc false
  def names(%{code: 0, stdout: out}), do: String.split(out, "\n")
  def names(_), do: []

  defp changed_since_base(ctx, g) do
    case g["spec"] && g["spec"]["base_commit"] do
      b when is_binary(b) and b != "" ->
        r = Store.git(Store.repo_of(ctx, g), ["diff", "--name-only", b])
        u = Store.git(Store.repo_of(ctx, g), ["ls-files", "--others", "--exclude-standard"])

        # git's error text (stderr is merged into stdout) is not a list of file names
        (names(r) ++ names(u))
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "dev/") or Polianka.GitIgnore.ignored?(&1)))
        |> Enum.uniq()

      _ ->
        []
    end
  end

  def summary(ctx, a) do
    g = Store.must_gate(ctx, a.path)

    unless g["state"] in ["approved", "integrating"],
      do: Store.fail("bad_state", "the spec #{g["spec_path"]} is #{g["state"]}; a summary comes after approved work")

    if String.length(String.trim(a.text)) < 20,
      do: Store.fail("invalid", "text: what changed and why, vs the spec (a few lines)")

    g = Store.put(ctx, %{g | "state" => "integrating"})
    Store.emit_gate(ctx, "state", g, a.node, %{"by" => a.node}, "build integrating: #{g["title"] || g["spec_path"]}")
    r = summary_check(ctx, g)

    g =
      Map.merge(g, %{
        "summary" => %{
          "text" => String.trim(a.text),
          "at" => Store.now(ctx),
          "ok" => r.ok,
          "why" => r.why,
          "commit" => r.commit
        },
        "state" => "done"
      })

    Store.put(ctx, g)
    sum_file = write_summary_file(ctx, g, a.text, r.ok, r.why)
    emit_summary_checked(ctx, g, a.node, r, sum_file)

    %{
      "ok" => r.ok,
      "why" => r.why,
      "outside" => r.outside,
      "untouched" => r.untouched,
      "commit" => r.commit,
      "restart" => %{"sessions" => Enum.uniq(Enum.reject([g["owner"] | g["sessions"] || []], &is_nil/1))}
    }
  end

  # what the root checks of a finished build against its approved spec
  defp summary_check(ctx, g) do
    changed = changed_since_base(ctx, g)
    gf = g["gate_files"]

    outside = outside_spec(changed, gf)
    untouched = untouched_files(changed, gf)
    open = Enum.filter(tasks_of(ctx, g["spec_path"]), &(&1["status"] != "done"))

    commit =
      case Store.head(ctx, g) do
        "" -> nil
        h -> h
      end

    %{
      ok: outside == [] and open == [],
      why: summary_why(outside, open, untouched),
      commit: commit,
      outside: outside,
      untouched: untouched
    }
  end

  defp outside_spec(changed, gf) do
    Enum.filter(changed, fn c ->
      not Enum.any?(gf, &(SpecText.glob_match(c, &1) or &1 == c)) and not Regex.match?(@lock_files, c)
    end)
  end

  defp untouched_files(changed, gf) do
    Enum.filter(gf, fn f ->
      not SpecText.wild?(f) and not Enum.any?(changed, &(&1 == f or SpecText.glob_match(&1, f)))
    end)
  end

  defp summary_why(outside, open, untouched) do
    [
      outside != [] && "changed outside the spec: #{Enum.join(outside, ", ")}",
      open != [] && "tasks not done: #{Enum.map_join(open, ", ", & &1["id"])}",
      untouched != [] && "listed but unchanged: #{Enum.join(untouched, ", ")}"
    ]
    |> Enum.filter(& &1)
    |> Enum.join("; ")
    |> then(&if(&1 == "", do: "every changed file is in the spec and all tasks are done", else: &1))
  end

  defp write_summary_file(ctx, g, text, ok, why) do
    sum_file = Store.abs(ctx, String.replace(g["spec_path"], ~r/\.md$/, ".summary.md"))

    Raw.write!(
      :workfile,
      sum_file,
      "# What changed: #{g["title"] || g["spec_path"]}\n\n#{String.trim(text)}\n\n---\nRoot check: #{if ok, do: "ok", else: "MISMATCH"} — #{why}\n"
    )

    sum_file
  end

  defp emit_summary_checked(ctx, g, node, r, sum_file) do
    Store.emit_gate(
      ctx,
      "summary_checked",
      g,
      node,
      %{
        "by" => "root",
        "ok" => r.ok,
        "mismatch" => !r.ok,
        "why" => %{"summary" => r.why, "by" => "rule", "rule" => "summary_vs_spec"},
        "commit" => r.commit,
        "outside" => r.outside,
        "untouched" => r.untouched,
        "summary_path" => Store.rel(ctx, sum_file)
      },
      if(r.ok,
        do: "build done: #{g["title"] || g["spec_path"]}",
        else: "build summary mismatch: #{g["title"] || g["spec_path"]}"
      )
    )
  end
end
