defmodule Polianka.Root.EdgeCmds do
  @moduledoc """
  Edge-side host commands the TS root handled (root.ts cmdEditDoc/cmdDocGet, revert_commit, watch_ctl,
  intent_resolve, transcript_pull, subagent_pull; R42 R44 R45 R49).

  `handle(op, cmd, ctx)` -> `{:ok, map} | {:error, String.t()}`. The runtime builds `ctx`:

    * `:session` - the target session map (or nil), `:repo` - the topic repo (dev/ lives under it)
    * `:publish` - `fn session_map, type, payload -> any end`
    * `:send` - `fn sid, text -> any end` (delivers to a live session; no-op otherwise)
    * `:history` - `fn sid -> {:ok, [entry]} | {:error, term} end`
    * `:watches` - the topic's watch hub name (or nil), `:git` - `fn repo, args -> {out, code} end` (tests)
  """

  alias Polianka.Persist.Raw

  @ops ~w(edit_doc doc_get revert_commit watch_ctl intent_resolve transcript_pull subagent_pull request_review)
  @max_doc 256 * 1024

  @doc "The ops this module handles."
  def ops, do: @ops

  def handle("doc_get", c, ctx), do: doc_get(c, ctx)

  def handle("edit_doc", c, ctx) do
    a = c["args"] || %{}
    if a["get"], do: doc_get(c, ctx), else: edit_doc(c, a, ctx)
  end

  def handle("revert_commit", c, ctx), do: revert(c, ctx)
  def handle("watch_ctl", c, ctx), do: watch_ctl(c, ctx)
  def handle("intent_resolve", c, ctx), do: intent_resolve(c, ctx)
  def handle("transcript_pull", c, ctx), do: transcript_pull(c, ctx)

  # TS subagents.pull: only rows the node's job tracker found can be pulled (never a path from the command)
  def handle("subagent_pull", c, ctx) do
    a = c["args"] || %{}
    pull = ctx[:subagent_pull] || fn _, _, _ -> {:error, :no_tracker} end

    cond do
      not is_binary(a["subagent"]) ->
        {:error, "node and subagent required"}

      ctx[:session] == nil ->
        {:error, "no_such_node"}

      true ->
        case pull.(ctx[:session]["id"], a["subagent"], since: a["since"], max_bytes: a["max_bytes"]) do
          {:ok, page} ->
            {:ok, page}

          {:error, :no_such_subagent} ->
            {:error, "no_such_node: no sub-agent #{a["subagent"]} in #{ctx[:session]["id"]}"}

          {:error, e} ->
            {:error, "subagent_pull: #{inspect(e)}"}
        end
    end
  end

  # native topics: Topic.Server turns request_review into a reviewer spawn before it reaches the edge
  def handle("request_review", _c, _ctx), do: {:error, "request_review: handled by the topic hub (Topic.Server)"}

  # ---------------------------------------------------------------- docs

  @labels %{
    "task_card" => "task card",
    "plan" => "plan",
    "understanding" => "understanding",
    "build_spec" => "build spec",
    "fix_diagnosis" => "fix diagnosis",
    "suggestion" => "suggestion"
  }

  @doc "Absolute path of a node document under `repo/dev/` (TS docPath), or `{:error, why}`."
  def doc_path(repo, s, doc, a) do
    s = s || %{}
    a = if a["ref"] && !a["id"], do: Map.put(a, "id", a["ref"]), else: a
    child? = s != %{} and s["role"] not in ["manager", "root"]

    rel =
      case doc do
        "task_card" ->
          if child? && s["scratch_dir"],
            do: {:ok, Path.join(s["scratch_dir"], "task.md")},
            else: {:error, "task_card: node must be a child session"}

        "plan" ->
          pick([s["plan_ref"], a["path"]], "plan: this node has no plan_ref; pass path")

        "build_spec" ->
          pick([get_in(s, ["gate", "spec"]), s["spec_path"], a["path"]], "build_spec: no spec for this node; pass path")

        "understanding" ->
          {:ok, "dev/explore/understanding.md"}

        "suggestion" ->
          pick([a["path"], a["id"] && "dev/suggestions/#{a["id"]}.md"], "suggestion: pass id or path")

        "fix_diagnosis" ->
          pick([a["path"]], "fix_diagnosis: pass path")

        _ ->
          {:error, "doc: task_card|plan|understanding|build_spec|fix_diagnosis|suggestion"}
      end

    with {:ok, rel} <- rel do
      abs = Path.expand(rel, repo)

      if String.starts_with?(abs, Path.join(Path.expand(repo), "dev") <> "/"),
        do: {:ok, abs},
        else: {:error, "refused: not under dev/: #{rel}"}
    end
  end

  defp pick(cands, why) do
    case Enum.find(cands, &(is_binary(&1) and &1 != "")) do
      nil -> {:error, why}
      p -> {:ok, p}
    end
  end

  defp doc_read(c, ctx) do
    a = c["args"] || %{}
    repo = ctx[:repo]

    if not is_binary(repo) do
      {:error, "edit_doc: no repo for this topic"}
    else
      with {:ok, file} <- doc_path(repo, ctx[:session], to_string(a["doc"] || ""), a) do
        buf =
          case File.read(file) do
            {:ok, b} -> b
            _ -> nil
          end

        {:ok, %{file: file, rel: Path.relative_to(file, Path.expand(repo)), buf: buf, hash: hash(buf || "")}}
      end
    end
  end

  defp hash(b), do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, b), case: :lower)

  defp node_of(c, ctx), do: get_in(c, ["args", "node"]) || c["node"] || c["session"] || (ctx[:session] || %{})["id"]

  defp doc_get(c, ctx) do
    with {:ok, r} <- doc_read(c, ctx) do
      cond do
        r.buf == nil ->
          {:error, "no_such_doc"}

        byte_size(r.buf) > @max_doc ->
          {:error, "too_large"}

        true ->
          mtime =
            case File.stat(r.file, time: :posix) do
              {:ok, st} -> DateTime.from_unix!(st.mtime) |> DateTime.to_iso8601()
              _ -> nil
            end

          {:ok,
           %{
             "doc" => get_in(c, ["args", "doc"]),
             "node" => node_of(c, ctx),
             "path" => r.rel,
             "text" => r.buf,
             "base_hash" => r.hash,
             "bytes" => byte_size(r.buf),
             "mtime" => mtime
           }}
      end
    end
  end

  defp edit_doc(c, a, ctx) do
    with {:ok, r} <- doc_read(c, ctx) do
      text = a["text"]

      cond do
        c["actor"] not in [nil, "human"] ->
          {:error, "human_only"}

        not is_binary(text) ->
          {:error, "text required"}

        a["base_hash"] not in [nil, ""] and a["base_hash"] != r.hash ->
          {:error, "conflict: current_hash #{r.hash}"}

        a["base_hash"] in [nil, ""] and r.buf != nil ->
          {:error, "conflict: current_hash #{r.hash}"}

        true ->
          write_doc_edit(c, a, ctx, r, text)
      end
    end
  end

  defp write_doc_edit(c, a, ctx, r, text) do
    File.mkdir_p!(Path.dirname(r.file))
    Raw.write!(:workfile, r.file, text)
    new = hash(text)
    node = node_of(c, ctx)
    doc = a["doc"]
    s = ctx[:session] || %{"id" => node, "topic" => c["topic"]}
    if doc == "task_card", do: patch_task_json(r.file, text)
    rebind_spec(c, ctx, r, {doc, s, node})

    ctx.send.(node, edit_note(doc, r, text))

    ctx.publish.(s, "doc.edited", %{
      "node" => node,
      "doc" => doc,
      "path" => r.rel,
      "base_hash_before" => r.hash,
      "base_hash_after" => new,
      "bytes" => byte_size(text),
      "actor" => c["actor"] || "human",
      "via" => c["via"]
    })

    {:ok,
     %{
       "node" => node,
       "doc" => doc,
       "path" => r.rel,
       "base_hash" => new,
       "hash" => new,
       "bytes" => byte_size(text)
     }}
  end

  # R46 (TS root.ts editDoc): Lili's edit of a gated spec re-binds its approval
  defp rebind_spec(c, ctx, r, {"build_spec", s, node}) do
    if is_binary(ctx[:repo]) do
      try do
        Polianka.Tools.Files.on_spec_edited(
          %{repo: ctx[:repo], topic: s["topic"] || c["topic"], session_id: node},
          r.rel,
          "human",
          node
        )
      rescue
        _ -> :not_a_spec
      end
    end
  end

  defp rebind_spec(_c, _ctx, _r, _doc), do: nil

  defp edit_note(doc, r, text) do
    label = @labels[doc] || doc
    where = if doc == "task_card", do: "in <polianka_task>", else: "at #{r.rel}"
    {diff, plus, minus} = diff(r.buf || "", text, 60)

    shown =
      if diff,
        do: "\n\nHer change (+#{plus} −#{minus} lines):\n```diff\n#{diff}\n```",
        else: "\n\nHer change: +#{plus} −#{minus} lines (too long to show here; read the file)."

    rule =
      if plus + minus > 0,
        do: " If her edit shows a pattern you'll repeat, draft one narrow rule with hub_rule.",
        else: ""

    "[polianka.edit_note] [re: #{doc} #{r.rel}] [polianka] Lili edited your #{label}. Her version is #{where}; follow it.#{shown}#{rule}"
  end

  defp patch_task_json(task_md, text) do
    tj = Path.join(Path.dirname(task_md), "task.json")

    with {:ok, b} <- File.read(tj), {:ok, j} when is_map(j) <- JSON.decode(b) do
      Raw.write(
        :workfile,
        tj,
        JSON.encode!(Map.merge(j, %{"task" => text, "edited_at" => DateTime.utc_now() |> DateTime.to_iso8601()}))
      )
    end
  end

  @doc "A small line diff (`{text | nil, plus, minus}`): nil text when it exceeds `max` lines."
  def diff(old, new, max) do
    ops = List.myers_difference(String.split(old, "\n"), String.split(new, "\n"))

    lines =
      Enum.flat_map(ops, fn
        {:eq, _} -> []
        {:del, l} -> Enum.map(l, &("-" <> &1))
        {:ins, l} -> Enum.map(l, &("+" <> &1))
      end)

    plus = Enum.count(lines, &String.starts_with?(&1, "+"))
    minus = length(lines) - plus
    {if(lines != [] and length(lines) <= max, do: Enum.join(lines, "\n")), plus, minus}
  end

  # ---------------------------------------------------------------- revert_commit (TS build/commit.ts revertCommit)

  defp revert(c, ctx) do
    sha = String.downcase(to_string(get_in(c, ["args", "sha"]) || ""))
    repo = ctx[:repo]
    git = ctx[:git] || (&git/2)

    cond do
      c["actor"] not in [nil, "human"] ->
        {:error, "human_only"}

      not Regex.match?(~r/^[0-9a-f]{7,40}$/, sha) ->
        {:error, "revert_commit: sha required"}

      not is_binary(repo) ->
        {:error, "revert_commit: no repo for this topic"}

      elem(git.(repo, ["cat-file", "-e", "#{sha}^{commit}"]), 1) != 0 ->
        {:error, "Can't revert #{sha}: no such commit in #{repo}."}

      elem(git.(repo, ["merge-base", "--is-ancestor", sha, "HEAD"]), 1) != 0 ->
        {:error, "Can't revert #{sha}: it is not on the current branch."}

      true ->
        revert_commit(c, ctx, repo, git, sha)
    end
  end

  defp revert_commit(c, ctx, repo, git, sha) do
    {full, _} = git.(repo, ["rev-parse", sha])
    full = String.trim(full)
    {subj, _} = git.(repo, ["log", "-1", "--format=%s", full])
    {out, code} = git.(repo, ["revert", "--no-commit", full])

    {out, code} =
      if code == 0, do: git.(repo, ["commit", "-q", "-m", "Revert \"#{String.trim(subj)}\""]), else: {out, code}

    if code != 0 do
      git.(repo, ["revert", "--abort"])
      {:error, "Can't revert #{String.slice(full, 0, 8)}: #{revert_failure(out)}."}
    else
      {rs, _} = git.(repo, ["rev-parse", "HEAD"])
      rs = String.trim(rs)
      node = c["node"] || get_in(c, ["args", "node"])
      s = ctx[:session] || %{"id" => node || c["topic"], "topic" => c["topic"]}

      ctx.publish.(s, "commit.reverted", %{
        "sha" => full,
        "revert_sha" => rs,
        "node" => node,
        "cmd" => c["id"] || c["cmd_id"],
        "actor" => c["actor"] || "human",
        "via" => c["via"]
      })

      {:ok, %{"sha" => full, "revert_sha" => rs}}
    end
  end

  defp revert_failure(out) do
    cond do
      out =~ ~r/conflict/i ->
        "it conflicts with later changes"

      out =~ ~r/local changes|overwritten|uncommitted/i ->
        "uncommitted changes in the checkout would be overwritten"

      true ->
        String.slice(String.trim(out), 0, 300)
    end
  end

  defp git(repo, args) do
    System.cmd("git", ["-C", repo | args], stderr_to_stdout: true, env: [])
  rescue
    e -> {Exception.message(e), 1}
  end

  # ---------------------------------------------------------------- watch_ctl / intent_resolve

  defp watch_ctl(c, ctx) do
    a = c["args"] || %{}
    hub = ctx[:watches]
    by = %{"kind" => c["actor"] || "human", "via" => c["via"]}
    up? = hub != nil and (is_pid(hub) or GenServer.whereis(hub) != nil)

    cond do
      a["op"] in ["reset_guard", "edit"] and c["actor"] not in [nil, "human"] -> {:error, "human_only"}
      a["op"] not in ["reset_guard", "remove", "check_now", "edit"] -> {:error, "op: reset_guard|remove|check_now|edit"}
      not up? -> {:error, "watch_ctl: no watch hub for this topic"}
      true -> watch_op(a["op"], a, hub, by, c)
    end
  catch
    :exit, e -> {:error, "watch_ctl: #{inspect(e)}"}
  end

  defp watch_op("reset_guard", a, hub, by, _c) do
    g = to_string(a["guard"] || "default")

    case Polianka.Watches.ctl(hub, %{"op" => "reset_guard", "guard" => g}, by) do
      {:ok, state} -> {:ok, %{"guard" => g, "state" => state}}
      {:error, e} -> {:error, to_string(e)}
    end
  end

  defp watch_op("remove", a, hub, _by, c) do
    case Polianka.Watches.unregister(
           hub,
           to_string(a["watch"]),
           a["reason"] || "removed by Lili",
           "#{c["actor"] || "human"}/#{c["via"]}"
         ) do
      {:error, e} -> {:error, to_string(e)}
      _ -> {:ok, %{"watch" => a["watch"]}}
    end
  end

  defp watch_op("check_now", a, hub, _by, _c) do
    case Polianka.Watches.check_now(hub, to_string(a["watch"])) do
      {:ok, w} -> {:ok, check_now_reply(w)}
      {:error, e} -> {:error, to_string(e)}
    end
  end

  defp watch_op("edit", a, hub, by, _c) do
    case Polianka.Watches.edit(hub, to_string(a["watch"]), a["patch"] || %{}, by) do
      {:error, e} -> {:error, to_string(e)}
      _ -> {:ok, %{"watch" => a["watch"]}}
    end
  end

  defp check_now_reply(w) do
    %{
      "watch" => w["id"],
      "state" => w["state"],
      "last_exit" => get_in(w, ["checks", "last_exit"]),
      "pct" => get_in(w, ["progress", "pct"])
    }
  end

  # the hub records intent.completed (Topic.Server); the edge tells the owner what Lili decided
  defp intent_resolve(c, ctx) do
    a = c["args"] || %{}
    v = a["verdict"]

    cond do
      v not in ~w(happened did_not_happen unknown) ->
        {:error, "verdict: happened|did_not_happen|unknown"}

      not is_binary(a["intent"]) ->
        {:error, "intent required"}

      true ->
        note = if a["note"] not in [nil, ""], do: " (#{a["note"]})", else: ""

        if s = ctx[:session],
          do:
            ctx.send.(
              s["id"],
              "[polianka] Lili resolved intent #{a["intent"]}: #{String.replace(v, "_", " ")}#{note}. Act on it; don't re-run it unless she asks."
            )

        {:ok, %{"intent" => a["intent"], "verdict" => v}}
    end
  end

  # ---------------------------------------------------------------- transcript_pull (TS transcript.ts transcriptPull)

  defp transcript_pull(c, ctx) do
    a = c["args"] || %{}
    s = ctx[:session]

    cond do
      s == nil ->
        {:error, "no_such_node"}

      true ->
        case (ctx[:history] || fn _ -> {:error, :unsupported} end).(s["id"]) do
          {:ok, entries} -> {:ok, page(entries, a["since"], a["max_bytes"])}
          {:error, e} -> {:error, "transcript_pull: #{inspect(e)}"}
        end
    end
  end

  @doc "Entries after `since` (an entry id or index), newest-first trimmed to `max_bytes`: `%{entries, more, leaf_id}`."
  def page(entries, since, max_bytes) do
    max_bytes = if is_integer(max_bytes) and max_bytes > 0, do: min(max_bytes, @max_doc), else: @max_doc

    entries =
      Enum.with_index(List.wrap(entries), fn e, i ->
        if is_map(e), do: Map.put_new(e, "id", "e#{i}"), else: %{"id" => "e#{i}", "text" => inspect(e)}
      end)

    after_since =
      case since && Enum.find_index(entries, &(to_string(&1["id"]) == to_string(since))) do
        nil -> entries
        i -> Enum.drop(entries, i + 1)
      end

    {kept, _} =
      after_since
      |> Enum.reverse()
      |> Enum.reduce_while({[], 0}, fn e, {acc, n} ->
        b = byte_size(JSON.encode!(e))
        if n + b > max_bytes and acc != [], do: {:halt, {acc, n}}, else: {:cont, {[e | acc], n + b}}
      end)

    %{"entries" => kept, "more" => length(kept) < length(after_since), "leaf_id" => (List.last(entries) || %{})["id"]}
  end
end
