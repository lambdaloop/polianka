defmodule Polianka.Tools.Hub.Ledger do
  @moduledoc """
  Ledger and board tools: `hub_post`, `hub_status`, results, suggestions and ledger entries.
  """

  alias Polianka.Projection.Db
  alias Polianka.Tools.Hub.{Lookup, Report}
  import Polianka.Tools.Hub.Common
  import Polianka.Tools.Hub.EdgeIo

  @ledger_types ~w(fact decision policy agreement question idea todo risk result note assumption thread dead_end glossary)

  @version_kinds ~w(revised superseded narrowed retracted contested)

  # hub_post (root.ts toolHubPost): post.created; attachments are passed through as given
  @doc false
  def hub_post(a, ctx) do
    pid = oid(ctx, "p")

    with :ok <- if(blank?(a["takeaway"]), do: {:error, "hub_post: takeaway is required"}, else: :ok),
         {:ok, inl, preview} <- inline(a, ctx, pid, "hub_post") do
      post = post(ctx, a, pid) |> Map.update!("attachments", &(inl ++ &1))
      atts = post["attachments"]
      n = length(atts)

      ok(
        [ev(ctx, 0, "post.created", post, post["takeaway"]), status_note(ctx, 1, post["takeaway"])],
        "Posted #{post["id"]}: #{post["takeaway"]}#{if n > 0, do: " (#{n} attachment#{if n > 1, do: "s"})"}.#{preview}",
        %{"post" => post["id"], "attachments" => Enum.map(atts, &Map.take(&1, ["blob", "local_path", "kind"]))}
      )
    end
  end

  # hub_result (root.ts toolHubResult): ledger result entry + result.created
  @doc false
  def hub_result(a, ctx) do
    a = canonical_result_refs(a)
    claim = a["claim"]

    cond do
      blank?(claim) ->
        {:error, "hub_result: claim is required"}

      a["supersedes"] && not Db.exists?(ctx.proj, "results", a["supersedes"]) ->
        {:error, "hub_result: unknown result #{a["supersedes"]} in supersedes"}

      err = claim_arg_error(a, ctx) ->
        {:error, "hub_result: " <> err}

      true ->
        rid = oid(ctx, "r")
        a = claim_chain(a, ctx)

        case inline(a, ctx, rid, "hub_result") do
          {:ok, inl, preview} -> build_result(a, ctx, String.trim(claim), rid, inl, preview)
          err -> err
        end
    end
  end

  # hub_status: session.status with the agent's own board fields
  @doc false
  def hub_status(a, ctx) do
    p =
      %{"status" => "working"}
      |> put_if("status_detail", a.status_detail && trunc(a.status_detail, 200))
      |> put_if("next_step", a.next_step && trunc(a.next_step, 200))
      |> then(fn p -> if is_boolean(a.done), do: Map.put(p, "declared_done", a.done), else: p end)
      |> then(fn p -> if a.waiting_on != :unset, do: Map.put(p, "waiting_on", List.wrap(a.waiting_on)), else: p end)

    cur = Db.get(ctx.proj, "reports", ctx.session)
    events = [ev(ctx, 0, "session.status", p)] ++ now_event(ctx, cur, p) ++ surprise_event(ctx, a)

    ok(events, if(a.quiet, do: "ok", else: "Status set: #{p["status_detail"] || p["next_step"] || "working"}."), %{
      "status" => p
    })
  end

  defp now_event(ctx, cur, p) do
    case Report.set_now(stored_doc(cur), p["status_detail"], p["next_step"]) do
      nil ->
        []

      doc ->
        doc = Map.put(doc, "updated_at", ctx.ts)

        [
          ev(
            ctx,
            2,
            "report.updated",
            %{
              "session" => ctx.session,
              "rev" => doc["rev"] || cur["rev"],
              "minor" => true,
              "ops" => [%{"op" => "set", "id" => "now", "kind" => "now"}],
              "diff_line" => "now changed",
              "changed_blocks" => ["now"],
              "figure_ids" => [],
              "report" => doc
            },
            "now changed"
          )
        ]
    end
  end

  defp surprise_event(ctx, a) do
    if blank?(a.surprise),
      do: [],
      else: [
        ev(
          ctx,
          1,
          "post.created",
          post(ctx, %{"takeaway" => a.surprise, "level" => "surprise"}, oid(ctx, "p")),
          a.surprise
        )
      ]
  end

  # hub_suggest (root.ts:4995, build/suggest.ts fileSuggestion): proposal.created + the
  # dev/suggestions/<id>.md (+ .patch) files written by the caller's edge
  @doc false
  def hub_suggest(a, ctx) do
    me = Lookup.get(ctx, "sessions", ctx.session)
    mode = Polianka.Settings.family_of_row(me)
    title = String.trim(to_string(a["title"] || ""))

    errs = suggest_errors(a, title)

    cond do
      not root?(ctx) and mode not in ["research", "studio"] ->
        {:error,
         "hub_suggest: wrong_kind: hub_suggest is for research and studio sessions (you are #{mode}); build sessions change code through their spec"}

      errs != [] ->
        {:error, "hub_suggest: invalid: #{Enum.join(errs, "; ")}"}

      not blank?(a["worktree"]) ->
        {:error, "hub_suggest: worktree patches are not available on this host yet; pass the diff as patch"}

      true ->
        file_suggestion(a, ctx, title, mode)
    end
  end

  defp suggest_errors(a, title) do
    [
      if(title == "" or String.length(title) > 120 or String.contains?(title, "\n"),
        do: "title: one line, at most 120 chars"
      ),
      if(blank?(a["what"]), do: "what: describe the code change"),
      if(blank?(a["why"]), do: "why: say why it should be built"),
      if(not blank?(a["worktree"]) and not blank?(a["patch"]), do: "give either worktree or patch, not both")
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp file_suggestion(a, ctx, title, mode) do
    id = oid(ctx, "pr")

    patch =
      if blank?(a["patch"]),
        do: nil,
        else: if(String.ends_with?(a["patch"], "\n"), do: a["patch"], else: a["patch"] <> "\n")

    md = "dev/suggestions/#{id}.md"
    pp = patch && "dev/suggestions/#{id}.patch"
    body = suggestion_body(a, ctx, {id, title, mode}, {patch, md, pp})

    files =
      [%{"path" => md, "text" => render_suggestion(id, body, ctx.ts)}] ++
        if(patch, do: [%{"path" => pp, "text" => patch}], else: [])

    root = Db.get(ctx.proj, "topics", ctx.topic)["folder"] || ctx.cwd
    cmd = %{"op" => "write_files", "session" => ctx.session, "topic" => ctx.topic, "root" => root, "files" => files}

    case edge_cmd(ctx, ctx.session, "sug:" <> ctx.key, cmd) do
      {:ok, _} ->
        ok(
          [
            ev(
              ctx,
              0,
              "proposal.created",
              %{"proposal" => id, "kind" => "build_suggestion", "body" => body},
              "build suggestion: #{title}"
            )
          ],
          "Build suggestion #{id} filed (#{md}#{if pp, do: ", patch #{pp}", else: ""}). Lili decides whether to build it.",
          %{"proposal" => id, "path" => md, "patch_path" => pp}
        )

      {:error, e} ->
        {:error, "hub_suggest: #{e}"}
    end
  end

  defp suggestion_body(a, ctx, {_id, title, mode}, {patch, md, pp}) do
    stats = patch && patch_stats(patch)

    evidence =
      Enum.map(List.wrap(a["evidence"]), fn
        e when is_binary(e) -> %{"ref" => e}
        e -> %{"ref" => to_string(e["ref"]), "note" => e["note"]}
      end)

    %{
      "title" => title,
      "what" => String.trim(a["what"]),
      "why" => String.trim(a["why"]),
      "evidence" => evidence,
      "path" => md,
      "patch_path" => pp,
      "patch_stats" => stats,
      "patch" => (patch && byte_size(patch) <= 256 * 1024 && patch) || nil,
      "patch_truncated" => !!(patch && byte_size(patch) > 256 * 1024),
      "worktree" => nil,
      "base_commit" => nil,
      "from_node" => ctx.session,
      "mode" => mode,
      "graduated_from" => a["graduated_from"]
    }
  end

  # ledger (ledger.ts append/supersede)
  @doc false
  def ledger_append(a, ctx) do
    cond do
      a["type"] not in @ledger_types ->
        {:error, "ledger_append: type must be one of #{Enum.join(@ledger_types, ", ")}"}

      blank?(a["text"]) ->
        {:error, "ledger_append: text is required"}

      true ->
        active = Lookup.active_ledger(ctx)

        case Polianka.Root.Ledger.duplicate_of(active, a["type"], a["text"]) do
          {:duplicate, id} ->
            ok([], "Ledger: duplicate of #{id}; not recorded.", %{"id" => id, "duplicate" => true})

          near ->
            appended(a, ctx, near)
        end
    end
  end

  defp appended(a, ctx, near) do
    e =
      ledger_entry(
        ctx,
        oid(ctx, "L"),
        Map.take(a, ~w(type text body level tags links thread pinned scope source_msg fields))
      )

    warn = with {:near, id, _} <- near, do: " (similar to #{id}; consider ledger_supersede)", else: (_ -> "")

    ok(
      [ev(ctx, 0, "ledger.appended", %{"kind" => "entry", "entry" => e}, "#{e["type"]} #{e["id"]}: #{e["text"]}")],
      "Ledger #{e["type"]} #{e["id"]} recorded.#{warn}",
      %{"id" => e["id"]}
    )
  end

  @doc false
  def ledger_supersede(a, ctx) do
    old = Lookup.get(ctx, "ledger_entries", a["id"])

    cond do
      old == nil ->
        {:error, "ledger_supersede: unknown entry #{a["id"]}"}

      Db.get(ctx.proj, "ledger_entries", a["id"]) == nil ->
        {:error, "ledger_supersede: #{a["id"]} belongs to another topic: supersede it from there"}

      old["status"] != "active" ->
        {:error, "ledger_supersede: #{a["id"]} is #{old["status"]}"}

      true ->
        new = Map.merge(%{"type" => old["type"], "tags" => old["tags"], "thread" => old["thread"]}, a["entry"] || %{})

        e =
          ledger_entry(
            ctx,
            oid(ctx, "L"),
            Map.merge(new, %{"supersedes" => a["id"], "supersede_reason" => a["reason"]})
          )

        ok(
          [ev(ctx, 0, "ledger.appended", %{"kind" => "entry", "entry" => e}, "#{e["type"]} #{e["id"]}: #{e["text"]}")],
          "Ledger #{e["id"]} supersedes #{a["id"]}.",
          %{"id" => e["id"], "supersedes" => a["id"]}
        )
    end
  end

  @doc false
  def hub_rule(a, ctx) do
    if blank?(a["text"]) do
      {:error, "hub_rule: text is required"}
    else
      e =
        ledger_entry(ctx, oid(ctx, "L"), %{
          "type" => "policy",
          "text" => a["text"],
          "level" => a["level"],
          "why" => a["why"],
          "scope" => policy_scope(a),
          "fields" => %{"role" => "rule", "source_ref" => a["source_ref"]}
        })

      ok(
        [ev(ctx, 0, "ledger.appended", %{"kind" => "entry", "entry" => e}, "policy #{e["id"]}: #{e["text"]}")],
        "Rule #{e["id"]} recorded.",
        %{"id" => e["id"]}
      )
    end
  end

  @doc false
  def ledger_query(a, ctx) do
    rows =
      Db.where(ctx.proj, "ledger_entries", fn e -> e["topic"] == ctx.topic end)
      |> filter_in("type", a["types"])
      |> filter_in("status", (a["status"] && List.wrap(a["status"])) || ["active"])
      |> Enum.filter(fn e -> a["tags"] == nil or Enum.any?(List.wrap(a["tags"]), &(&1 in (e["tags"] || []))) end)
      |> Enum.filter(fn e ->
        a["text"] == nil or String.contains?(String.downcase(e["text"] || ""), String.downcase(a["text"]))
      end)
      |> Enum.filter(fn e -> a["ids"] == nil or e["id"] in a["ids"] end)
      |> Enum.filter(fn e -> a["thread"] == nil or e["thread"] == a["thread"] end)
      |> Enum.filter(fn e -> a["pinned"] == nil or e["pinned"] == 1 == a["pinned"] end)
      |> Enum.sort_by(& &1["event_rowid"])
      |> Enum.take(-(a["limit"] || 50))
      |> Enum.map(&Map.take(&1, ~w(id type text status thread tags pinned ts)))

    ok(
      [],
      rows |> Enum.map(&"#{&1["id"]} [#{&1["type"]}] #{&1["text"]}") |> Enum.join("\n") |> default("(no entries)"),
      %{"entries" => rows}
    )
  end

  @doc false
  def hub_result_update(a, ctx) do
    case Lookup.get(ctx, "results", a["result"]) do
      nil ->
        {:error, "hub_result_update: unknown result #{a["result"]}"}

      r ->
        if Db.get(ctx.proj, "results", a["result"]) == nil,
          do: {:error, "hub_result_update: #{a["result"]} belongs to another topic: update it from there"},
          else: result_patch(a, ctx, r)
    end
  end

  defp result_patch(a, ctx, r) do
    patch = Map.take(a, ~w(key series thread)) |> Enum.reject(fn {_, v} -> v == nil end) |> Map.new()

    if patch == %{},
      do: {:error, "hub_result_update: nothing to change"},
      else:
        ok(
          [ev(ctx, 0, "result.updated", %{"result" => r["id"], "patch" => patch, "reason" => a["reason"]})],
          "Result #{r["id"]} updated.",
          %{"result" => r["id"], "patch" => patch}
        )
  end

  @doc false
  def hub_results(a, ctx) do
    rs =
      Db.where(ctx.proj, "results", &(&1["topic"] == ctx.topic))
      |> filter_in("status", a["status"] && List.wrap(a["status"]))
      |> Enum.filter(&(a["status"] != nil or &1["status"] != "superseded"))
      |> Enum.filter(&(a["key"] == nil or &1["key"] == 1 == a["key"]))
      |> Enum.filter(&(a["series"] == nil or &1["series"] == a["series"]))
      |> Enum.sort_by(& &1["created_at"])
      |> Enum.take(-(a["limit"] || 20))
      |> Enum.map(&Map.take(&1, ~w(id claim key status series thread)))

    ok(
      [],
      rs |> Enum.map(&"#{&1["id"]} [#{&1["status"]}] #{&1["claim"]}") |> Enum.join("\n") |> default("No results."),
      %{"results" => rs}
    )
  end

  defp post(ctx, a, id) do
    links = a["link_to"] || %{}

    %{
      "id" => id,
      "node" => ctx.session,
      "takeaway" => trunc(String.trim(a["takeaway"]), 300),
      "text" => a["text"],
      "level" => a["level"] || "fyi",
      "links" => links,
      "created_at" => ctx.ts,
      "attachments" => Enum.map(List.wrap(a["attachments"]), &attachment/1)
    }
    |> then(fn p -> if a["to_topic"] == true, do: Map.put(p, "to_topic", true), else: p end)
  end

  defp patch_stats(patch) do
    lines = String.split(patch, "\n")
    files = lines |> Enum.filter(&String.starts_with?(&1, "+++ ")) |> length()

    changed =
      Enum.count(
        lines,
        &((String.starts_with?(&1, "+") and not String.starts_with?(&1, "+++")) or
            (String.starts_with?(&1, "-") and not String.starts_with?(&1, "---")))
      )

    %{"files" => files, "lines" => changed}
  end

  # entry scope from the optional modes (legacy preset names), pace and access filters
  defp policy_scope(a) do
    scope = for k <- ~w(modes pace access), a[k] not in [nil, "", []], into: %{}, do: {k, a[k]}
    if scope == %{}, do: nil, else: scope
  end

  defp render_suggestion(id, b, at) do
    fm =
      [
        "proposal: #{id}",
        "kind: build_suggestion",
        "title: #{JSON.encode!(b["title"])}",
        "from_node: #{b["from_node"]}",
        "mode: #{b["mode"]}",
        b["graduated_from"] && "graduated_from: #{b["graduated_from"]}",
        "created_at: #{at}"
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\n")

    ev =
      if b["evidence"] == [],
        do: "- (none given)",
        else: Enum.map_join(b["evidence"], "\n", &"- #{&1["ref"]}#{if &1["note"], do: " — #{&1["note"]}", else: ""}")

    patch =
      if b["patch_path"],
        do:
          "[`#{Path.basename(b["patch_path"])}`](#{Path.basename(b["patch_path"])}) — #{b["patch_stats"]["files"]} file(s), #{b["patch_stats"]["lines"]} changed line(s)",
        else: "(no patch)"

    "---\n#{fm}\n---\n# #{b["title"]}\n\n## What\n#{b["what"]}\n\n## Why\n#{b["why"]}\n\n## Evidence\n#{ev}\n\n## Patch\n#{patch}\n"
  end

  defp build_result(a, ctx, claim, rid, inl, preview) do
    key = a["key"] == true or (a["supersedes"] != nil and Lookup.get(ctx, "results", a["supersedes"])["key"] == 1)
    post = result_post(a, ctx, claim, rid, key, inl)
    result = result_record(a, ctx, claim, rid, key, post)
    entry = result_entry(a, ctx, claim, rid, key)

    ok(
      [
        ev(
          ctx,
          0,
          "ledger.appended",
          %{"kind" => "entry", "entry" => entry},
          "result #{entry["id"]}: #{entry["text"]}"
        ),
        ev(ctx, 1, "result.created", %{"result" => result, "post" => post}, claim),
        status_note(ctx, 2, claim)
      ],
      "Result #{rid}#{if key, do: " (key)"}: #{claim}#{preview}",
      %{"result" => rid, "post" => post["id"], "key" => key}
    )
  end

  defp result_post(a, ctx, claim, rid, key, inl) do
    post(
      ctx,
      %{
        "takeaway" => claim,
        "text" => a["text"],
        "level" => if(key, do: "milestone", else: "fyi"),
        "link_to" => %{"result" => rid},
        "attachments" => a["attachments"]
      },
      oid(ctx, "p")
    )
    |> Map.update!("attachments", &(inl ++ &1))
  end

  defp result_record(a, ctx, claim, rid, key, post) do
    claim_fields =
      Map.take(
        a,
        ~w(label confidence evidence claim_id version_kind reason title summary method limitations ruled_out state)
      )
      |> Enum.reject(fn {_, v} -> v in [nil, "", []] end)
      |> Map.new()
      |> Map.put_new("claim_id", rid)

    Map.merge(claim_fields, %{
      "id" => rid,
      "post" => post["id"],
      "node" => ctx.session,
      "created_at" => ctx.ts,
      "updated_at" => ctx.ts,
      "claim" => claim,
      "key" => key,
      "status" => "accepted",
      "thread" => a["thread"],
      "series" => a["series"],
      "metrics" => a["metrics"] || %{},
      "supersedes" => a["supersedes"],
      "superseded_by" => nil,
      "provenance" => %{},
      "review" => nil,
      "reviews" => []
    })
  end

  defp result_entry(a, ctx, claim, rid, key) do
    prev_entry = a["supersedes"] && Lookup.active_result_entry(ctx, a["supersedes"])

    ledger_entry(ctx, oid(ctx, "L"), %{
      "type" => "result",
      "text" => trunc(claim, 300),
      "links" => [%{"kind" => "result", "ref" => rid}],
      "thread" => a["thread"],
      "fields" => %{"result" => rid, "claim" => claim, "key" => key, "review_status" => "accepted"}
    })
    |> then(fn e ->
      if prev_entry,
        do: Map.merge(e, %{"supersedes" => prev_entry["id"], "supersede_reason" => "superseded by #{rid}"}),
        else: e
    end)
  end

  # Agents name a result by the request id from "queued as <ULID>" (upper case) or by the stored id
  # "r_" plus the same ULID in lower case. Both name one result, so either form maps to the stored id.
  @doc false
  def canonical_result_refs(a) do
    Enum.reduce(["claim_id", "supersedes"], a, fn key, acc ->
      case acc[key] do
        id when is_binary(id) -> Map.put(acc, key, canonical_result_id(id))
        _ -> acc
      end
    end)
  end

  @doc false
  def canonical_result_id(id) do
    case Regex.run(~r/\A(?:r_)?([0-9A-Za-z]{26})\z/, String.trim(id)) do
      [_, ulid] -> "r_" <> String.downcase(ulid)
      _ -> id
    end
  end

  # Claim versions (spec 1.3): claim_id names a claim (its first result id);
  # version_kind and reason go together; ruled_out needs a reason.
  defp claim_arg_error(a, ctx) do
    cid = a["claim_id"]
    kind = a["version_kind"]

    cond do
      not blank?(cid) and claim_head(ctx.proj, to_string(cid)) == nil ->
        "unknown claim #{cid} in claim_id"

      not blank?(cid) and blank?(kind) ->
        "version_kind is required with claim_id (#{Enum.join(@version_kinds, " | ")})"

      not blank?(kind) and kind not in @version_kinds ->
        "version_kind must be one of #{Enum.join(@version_kinds, " | ")}"

      not blank?(kind) and blank?(cid) and blank?(a["supersedes"]) ->
        "version_kind needs claim_id"

      not blank?(kind) and blank?(a["reason"]) ->
        "reason is required with version_kind"

      a["state"] not in [nil, "", "current", "ruled_out"] ->
        "state must be current or ruled_out"

      a["state"] == "ruled_out" and blank?(a["reason"]) ->
        "reason is required with state ruled_out"

      true ->
        nil
    end
  end

  # A new version supersedes the claim's newest result, so the old card leaves the feed as before.
  defp claim_chain(a, ctx) do
    cond do
      not blank?(a["claim_id"]) ->
        head = claim_head(ctx.proj, to_string(a["claim_id"]))
        Map.merge(a, %{"claim_id" => claim_of(ctx.proj, head), "supersedes" => a["supersedes"] || head["id"]})

      not blank?(a["supersedes"]) ->
        a
        |> Map.put("claim_id", claim_of(ctx.proj, Lookup.get(ctx, "results", a["supersedes"])))
        |> Map.put_new("version_kind", "revised")

      true ->
        a
    end
  end

  @doc false
  def claim_of(proj, r, depth \\ 0)
  def claim_of(_proj, nil, _), do: nil
  def claim_of(_proj, %{"claim_id" => cid}, _) when is_binary(cid) and cid != "", do: cid

  def claim_of(proj, r, depth) do
    case r["supersedes"] && depth < 50 && Db.get(proj, "results", r["supersedes"]) do
      prev when is_map(prev) -> claim_of(proj, prev, depth + 1)
      _ -> r["id"]
    end
  end

  # The newest result of a claim: the one nothing supersedes.
  defp claim_head(proj, cid) do
    case Db.get(proj, "results", cid) do
      nil -> Db.first(proj, "results", &(&1["claim_id"] == cid and &1["superseded_by"] in [nil, ""]))
      r -> follow(proj, r, 0)
    end
  end

  defp follow(proj, r, d) do
    case d < 50 && r["superseded_by"] not in [nil, ""] && Db.get(proj, "results", r["superseded_by"]) do
      nxt when is_map(nxt) -> follow(proj, nxt, d + 1)
      _ -> r
    end
  end
end
