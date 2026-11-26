defmodule Polianka.Projection.StudioBuild do
  @moduledoc "Port of studio.py (studio.version, post.created wrapper) and build.py (build.gate, worktree.changed)."
  import Polianka.Projection.Util
  alias Polianka.Projection.{Db, Inbox, Core2}

  @studio_states ~w(posted picked discarded)
  @spec_state %{
    "spec_submitted" => "submitted",
    "spec_approved" => "approved",
    "spec_rejected" => "drafting",
    "spec_superseded" => "drafting",
    "spec_rebound" => "approved",
    "summary_checked" => "done"
  }
  @fix_state %{
    "fix_submitted" => "submitted",
    "fix_approved" => "approved",
    "fix_rejected" => "rejected",
    "fix_committed" => "committed"
  }

  def v(x) when is_boolean(x) or is_nil(x), do: nil
  def v(x) when is_integer(x), do: x
  def v(x) when is_float(x), do: trunc(x)

  def v(x) do
    case Regex.run(~r/\d+/, to_string(x)) do
      [m] -> String.to_integer(m)
      _ -> nil
    end
  end

  defp nn(a, b), do: if(a != nil, do: a, else: b)

  defp upsert_version(st, topic, node, set, ver, at, o) do
    files = o[:files]

    Db.upsert(
      st,
      "studio_versions",
      %{
        "topic" => topic,
        "node" => node,
        "set" => set,
        "v" => ver,
        "post" => o[:post],
        "path" => o[:path],
        "files" => files,
        "state" => "posted",
        "note" => o[:note],
        "posted_at" => at,
        "updated_at" => at
      },
      fn old ->
        %{
          old
          | "post" => nn(o[:post], old["post"]),
            "path" => nn(o[:path], old["path"]),
            "files" => nn(files, old["files"]),
            "note" => nn(o[:note], old["note"]),
            "posted_at" => nn(old["posted_at"], at),
            "updated_at" => at
        }
      end
    )
  end

  def studio_version(st, ev) do
    p = ev["payload"] || %{}
    node = por(p["session"], p["node"], ev["node"])
    {set, ver, op} = {p["set"], v(p["v"]), p["op"]}

    if not truthy?(node) or not truthy?(set) or ver == nil or op not in @studio_states do
      st
    else
      record_studio_version(st, ev, p, {node, set, ver}, op)
    end
  end

  defp record_studio_version(st, ev, p, {node, set, ver}, op) do
    src = if is_list(p["src"]), do: Enum.filter(p["src"], &is_binary/1), else: []
    files = if src != [], do: src, else: if(is_list(p["files"]), do: p["files"], else: nil)
    ts = ev["ts"]

    st =
      upsert_version(st, ev["topic"], node, set, ver, ts,
        post: p["post"],
        path: p["path"],
        files: files,
        note: p["note"]
      )

    studio_op(st, op, {node, set, ver}, ts)
  end

  defp studio_op(st, "picked", {node, set, ver}, ts) do
    st
    |> Db.update_where(
      "studio_versions",
      fn r -> r["node"] == node and r["set"] == set and r["state"] == "picked" and r["v"] != ver end,
      %{"state" => "posted", "updated_at" => ts}
    )
    |> Db.update_where("studio_versions", fn r -> r["node"] == node and r["set"] == set and r["v"] == ver end, %{
      "state" => "picked",
      "picked_at" => ts,
      "updated_at" => ts
    })
  end

  defp studio_op(st, "discarded", {node, set, ver}, ts) do
    Db.update_where(st, "studio_versions", fn r -> r["node"] == node and r["set"] == set and r["v"] == ver end, %{
      "state" => "discarded",
      "updated_at" => ts
    })
  end

  defp studio_op(st, _op, _key, _ts), do: st

  @doc "Tail of the chained post.created reducer."
  def after_post_created(st, ev) do
    p = ev["payload"] || %{}
    s = p["studio"]

    if is_map(s) and truthy?(s["set"]) and v(s["v"]) != nil do
      node = por(p["node"], ev["node"])

      if truthy?(node) and truthy?(p["id"]) do
        upsert_version(st, ev["topic"], node, s["set"], v(s["v"]), ev["ts"],
          post: p["id"],
          path: s["path"],
          note: s["note"]
        )
      else
        st
      end
    else
      st
    end
  end

  # ------------------------------------------------------------------ build
  defp s(v) do
    v = if is_map(v), do: por(v["id"], v["name"], v["task"]), else: v
    if v in [nil, ""], do: nil, else: to_string(v)
  end

  defp stem(path), do: path |> String.split("/") |> List.last() |> strip_ext()

  defp strip_ext(b) do
    case :binary.matches(b, ".") do
      [] ->
        b

      ms ->
        {pos, _} = List.last(ms)
        if pos == 0, do: b, else: binary_part(b, 0, pos)
    end
  end

  defp gate_key(st, node, p) do
    op = p["op"] || ""
    fix = s(p["fix"])

    gtype =
      if String.starts_with?(op, "fix_") or (fix != nil and not String.starts_with?(op, "spec_")),
        do: "fix",
        else: "spec"

    ref =
      if gtype == "fix",
        do: fix,
        else: s(p["build"]) || if(truthy?(p["spec_path"]), do: stem(p["spec_path"]), else: nil)

    ref =
      if ref do
        ref
      else
        latest =
          st
          |> Db.where("build_gates", &(&1["node"] == node and &1["gate_type"] == gtype))
          |> Enum.max_by(&{&1["updated_at"] || "", Db.aux(st, {:gate_seq, Db.key("build_gates", &1)}, 0)}, fn -> nil end)

        (latest && latest["ref"]) || if(gtype == "fix", do: "F?", else: "spec")
      end

    {gtype, ref}
  end

  defp commit_undo(sha), do: if(truthy?(sha), do: %{"op" => "revert_commit", "args" => %{"sha" => sha}}, else: nil)

  def build_gate(st, ev) do
    p = ev["payload"] || %{}
    node = por(p["node"], ev["node"])

    if not truthy?(node) do
      st
    else
      op = por(p["op"], "state")
      {gtype, ref} = gate_key(st, node, p)
      prev = Db.get(st, "build_gates", {node, gtype, ref}) || %{}
      row = gate_row(ev, p, {node, gtype, ref, op}, prev)
      st = Db.replace(st, "build_gates", row)
      st = Db.update_aux(st, :gate_counter, 0, &(&1 + 1))
      st = Db.put_aux(st, {:gate_seq, {node, gtype, ref}}, Db.aux(st, :gate_counter, 0))
      st = put_session_gate(st, node, row)
      gate_op(st, ev, p, {node, ref, op})
    end
  end

  defp gate_state(p, prev, gtype, op) do
    state =
      cond do
        op == "state" -> por(p["state"], prev["state"], "drafting")
        op == "deviation" -> por(prev["state"], "approved")
        true -> por(Map.get(if(gtype == "spec", do: @spec_state, else: @fix_state), op), prev["state"], "drafting")
      end

    if op == "summary_checked" and truthy?(p["state"]), do: p["state"], else: state
  end

  defp gate_row(ev, p, {node, gtype, ref, op}, prev) do
    state = gate_state(p, prev, gtype, op)

    h =
      Enum.reduce(~w(spec_sha diff_sha commit by why), %{"op" => op, "ts" => ev["ts"], "rowid" => ev["rowid"]}, fn k,
                                                                                                                   h ->
        if p[k] != nil, do: Map.put(h, k, p[k]), else: h
      end)

    hist = (prev["history"] || []) ++ [h]

    %{
      "node" => node,
      "gate_type" => gtype,
      "ref" => ref,
      "topic" => ev["topic"],
      "state" => state,
      "spec_path" => por(p["spec_path"], prev["spec_path"]),
      "spec_sha" => por(p["spec_sha"], prev["spec_sha"]),
      "diff_sha" => por(p["diff_sha"], prev["diff_sha"]),
      "commit" => por(p["commit"], prev["commit"]),
      "by" => por(p["by"], prev["by"]),
      "last_op" => op,
      "why" => p["why"],
      "history" => hist,
      "created_at" => por(prev["created_at"], ev["ts"]),
      "updated_at" => ev["ts"]
    }
  end

  defp put_session_gate(st, node, row) do
    gate = %{"type" => row["gate_type"], "ref" => row["ref"], "state" => row["state"]}
    gate = if truthy?(row["spec_path"]), do: Map.put(gate, "spec_path", row["spec_path"]), else: gate
    gate = if truthy?(row["spec_sha"]), do: Map.put(gate, "spec_sha", row["spec_sha"]), else: gate
    if Db.exists?(st, "sessions", node), do: Db.update(st, "sessions", node, %{"gate" => gate}), else: st
  end

  defp gate_op(st, ev, p, {node, _ref, "spec_rebound"}) do
    Core2.audit_g(
      st,
      ev,
      node,
      "spec_rebound",
      if(p["by"] in ~w(human agent auto hub), do: p["by"], else: "human"),
      p["why"],
      nil
    )
  end

  defp gate_op(st, ev, p, {node, _ref, "fix_committed"}),
    do: Core2.audit_g(st, ev, node, "fix_commit", "auto", p["why"], commit_undo(p["commit"]))

  defp gate_op(st, ev, p, {node, ref, "summary_checked"}) do
    why = p["why"]
    st = Core2.audit_g(st, ev, node, "build_commit", "auto", why, commit_undo(p["commit"]))
    mismatch = truthy?(p["mismatch"]) or p["ok"] == false or String.contains?(String.downcase(why_str(why)), "mismatch")

    if mismatch, do: open_spec_mismatch(st, ev, node, ref), else: resolve_spec_mismatch(st, ev, node)
  end

  defp gate_op(st, _ev, _p, _), do: st

  defp open_spec_mismatch(st, ev, node, ref) do
    {st, _} =
      Inbox.create_item(st, ev,
        source_type: "guard",
        source_id: ev["id"],
        subkind: "guard:spec_mismatch",
        takeaway: String.slice(por(ev["takeaway"], "#{ref}: what-changed summary doesn't match the spec"), 0, 200),
        tier: "soon",
        protected: false,
        rule: "floor:I16.spec_mismatch",
        reason: "what-changed summary doesn't match the spec",
        node: node,
        score: 1.0
      )

    st
  end

  defp resolve_spec_mismatch(st, ev, node) do
    st
    |> Db.where(
      "inbox_items",
      &(&1["node"] == node and &1["subkind"] == "guard:spec_mismatch" and &1["state"] == "open")
    )
    |> Enum.sort_by(& &1["id"])
    |> Enum.reduce(st, fn it, st ->
      Inbox.resolve_item(st, "guard", it["source_id"], "done", "source", "clean summary check", ev["received_at"])
    end)
  end

  defp why_str(nil), do: ""
  defp why_str(w) when is_binary(w), do: w
  defp why_str(w), do: inspect(w)

  def worktree_changed(st, ev) do
    p = ev["payload"] || %{}
    name = p["name"]

    if not truthy?(name) do
      st
    else
      op = por(p["op"], "created")
      prev = Db.get(st, "worktrees", {ev["topic"], name}) || %{}
      pick = fn k -> if p[k] != nil, do: p[k], else: prev[k] end
      node = por(p["node"], prev["node"], ev["node"])
      dirty = p["dirty"]

      row = %{
        "topic" => ev["topic"],
        "name" => name,
        "node" => node,
        "path" => por(pick.("path"), "dev/worktrees/#{name}"),
        "branch" => por(pick.("branch"), ""),
        "base_commit" => pick.("base_commit"),
        "purpose" => pick.("purpose"),
        "state" => if(op == "removed", do: "removed", else: "created"),
        "last_commit_sha" => if(op == "committed" and truthy?(p["sha"]), do: p["sha"], else: prev["last_commit_sha"]),
        "dirty" =>
          cond do
            dirty != nil -> if(truthy?(dirty), do: 1, else: 0)
            op == "committed" -> 0
            true -> prev["dirty"]
          end,
        "diff_lines" => pick.("diff_lines"),
        "diff_files" => pick.("diff_files"),
        "created_at" => if(op == "created" or not truthy?(prev["created_at"]), do: ev["ts"], else: prev["created_at"]),
        "updated_at" => ev["ts"]
      }

      st = Db.replace(st, "worktrees", row)
      if op == "committed", do: Core2.audit_g(st, ev, node, "worktree_commit", "auto", p["why"], nil), else: st
    end
  end
end
