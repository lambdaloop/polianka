defmodule Polianka.Projection.Ledger do
  @moduledoc "Port of hub ledger/__init__.py reducers: ledger.appended, grant.changed, proposal.created/resolved."
  import Polianka.Projection.Util
  alias Polianka.Boundary.LedgerEntry
  alias Polianka.Projection.{Db, Inbox, Core}

  @human_vias ["result_accept", "spec_approval", "write_paths_answer", "grant_op"]
  @proposal_floor %{
    "ledger_supersede" => "soon",
    "build_suggestion" => "fyi",
    "skill" => "fyi",
    "treevee" => "fyi",
    "graduate" => "fyi",
    "handoff" => "fyi",
    "rule" => "soon"
  }

  defp audit(st, ev, node, kind, actor, why, undo) do
    Core.audit(st, ev, %{
      "node" => node,
      "kind" => kind,
      "actor" => actor,
      "takeaway" => por(ev["takeaway"], ev["type"]),
      "why" => jd_if(why),
      "undo" => jd_if(undo)
    })
  end

  defp item(st, ev, o) do
    {st, _} = Inbox.create_item(st, ev, o)
    st
  end

  def ledger_appended(st, ev) do
    p = ev["payload"]
    s = p["status"]

    if p["kind"] == "status" or (is_map(s) and Map.has_key?(s, "target")),
      do: status(st, ev, por(s, %{})),
      else: entry_appended(st, ev, p["entry"])
  end

  defp entry_appended(st, ev, raw) do
    case LedgerEntry.parse(raw) do
      {:ok, e} -> entry(st, ev, e)
      _skipped_or_refused -> st
    end
  end

  defp entry(st, ev, e) do
    {by, src, fields, status} = {e.by, e.source, e.fields, e.status}
    human_owned = human_owned?(e, by, src)

    st = Db.replace(st, "ledger_entries", entry_row(ev, e, {by, src, fields}, {human_owned, status}))

    st
    |> entry_supersede(ev, e, status)
    |> entry_grant(ev, e, {by, fields}, status)
    |> entry_via(ev, e, by)
    |> entry_proposed(ev, e, status)
  end

  defp human_owned?(e, by, src) do
    truthy?(e.human_owned) or g(src, "by") == "human" or g(by, "kind") == "human" or g(by, "via") in @human_vias
  end

  defp entry_pinned(e, fields, human_owned) do
    case e.pinned do
      nil ->
        e.type in ["policy", "agreement"] or (e.type == "fact" and human_owned) or
          (e.type == "question" and truthy?(fields["main"]))

      v ->
        v
    end
  end

  defp entry_scope(e) do
    scope = e.scope

    if is_map(scope) and truthy?(scope["modes"]) do
      Map.put(scope, "modes", scope["modes"] |> Enum.filter(&Core.norm_mode/1) |> Enum.uniq())
    else
      scope
    end
  end

  defp entry_row(ev, e, {by, src, fields}, {human_owned, status}) do
    pinned = entry_pinned(e, fields, human_owned)
    scope = entry_scope(e)

    %{
      "id" => e.id,
      "topic" => por(e.topic, ev["topic"]),
      "type" => por(e.type, "fact"),
      "text" => por(e.text, ""),
      "body" => e.body,
      "ts" => por(e.ts, ev["ts"]),
      "by_kind" => por(by["kind"], "agent"),
      "by_node" => by["node"],
      "via" => by["via"],
      "human_owned" => bool_int(human_owned),
      "pinned" => bool_int(pinned),
      "tags" => por(e.tags, []),
      "links" => por(e.links, []),
      "thread" => por(e.thread, fields["thread_id"]),
      "scope" => jd_if(scope),
      "supersedes" => e.supersedes,
      "status" => status,
      "superseded_by" => nil,
      "fields" => fields,
      "capture" => jd_if(e.capture),
      "role" => if(e.type == "policy", do: fields["role"], else: nil),
      "why" => jd_if(e.why),
      "qid" => e.qid,
      "source" => jd_if(src),
      "supersede_reason" => e.supersede_reason,
      "event_id" => ev["id"],
      "event_rowid" => ev["rowid"],
      "updated_at" => ev["received_at"]
    }
  end

  defp entry_supersede(st, ev, e, status) do
    if status == "active" and truthy?(e.supersedes) do
      st
      |> supersede(e.supersedes, e.id, ev)
      |> Inbox.resolve_item("ledger", e.supersedes, "done", "source", "overridden", ev["received_at"])
    else
      st
    end
  end

  defp entry_grant(st, ev, e, {by, fields}, status) do
    if e.type == "policy" and fields["role"] in ["grant", "write_root"] and status == "active" do
      prev = Db.get(st, "grants", e.id) || %{}
      Db.replace(st, "grants", grant_row(ev, e, {by, fields}, prev))
    else
      st
    end
  end

  defp grant_row(ev, e, {by, fields}, prev) do
    gscope =
      if fields["role"] == "grant",
        do: fields["scope"],
        else: %{"paths" => por(fields["paths"], []), "scope" => fields["scope"]}

    %{
      "policy_id" => e.id,
      "topic" => ev["topic"],
      "d12_class" => por(fields["d12_class"], if(fields["role"] == "write_root", do: "write_root", else: "other")),
      "scope" => por(gscope, %{}),
      "expires_at" => fields["expires_at"],
      "max_uses" => fields["max_uses"],
      "uses" => 0,
      "last_used_at" => nil,
      "state" => "open",
      "created_at" => por(e.ts, ev["ts"]),
      "created_by" => por(prev["created_by"], by["kind"], "human"),
      "verbatim" => fields["verbatim"],
      "note" => fields["note"]
    }
    |> Map.merge(grant_inherited(fields, prev))
  end

  # what a re-appended policy keeps from the grant row already stored
  defp grant_inherited(fields, prev) do
    %{
      "grant_id" => prev["grant_id"],
      "via" => por(fields["via"], prev["via"]),
      "ask" => por(fields["ask"], prev["ask"]),
      "node" => prev["node"],
      "allows" => por(fields["allows"], prev["allows"]),
      "grant_when" => por(fields["when"], prev["grant_when"]),
      "nodes" => if(truthy?(fields["nodes"]), do: fields["nodes"], else: prev["nodes"])
    }
  end

  defp entry_via(st, ev, e, by) do
    eid = e.id

    revert = %{
      "op" => "ledger",
      "args" => %{"op" => "revert", "entry" => %{"kind" => "status", "op" => "revert", "target" => eid}}
    }

    case by["via"] do
      "result_accept" ->
        st =
          Enum.reduce(por(e.links, []), st, fn l, st ->
            if g(l, "kind") == "result", do: Db.update(st, "results", l["ref"], %{"accepted_fact" => eid}), else: st
          end)

        audit(st, ev, ev["node"], "auto_fact", "auto", e.why, revert)

      "auto_capture" ->
        st
        |> audit(ev, ev["node"], "auto_ledger", "auto", e.why, revert)
        |> item(ev,
          source_type: "ledger",
          source_id: eid,
          subkind: "ledger:correction",
          takeaway: take("Added #{pys(e.type)}: #{pys(e.text)}", 200),
          tier: "fyi",
          protected: false,
          rule: "floor:I4.correction",
          reason: "auto-added from your message; revert if wrong",
          node: ev["node"]
        )

      _ ->
        st
    end
  end

  defp entry_proposed(st, ev, e, "proposed") do
    item(st, ev,
      source_type: "ledger",
      source_id: e.id,
      subkind: "ledger:proposed",
      takeaway: take("Proposed #{pys(e.type)}: #{pys(e.text)}", 200),
      tier: "soon",
      protected: false,
      rule: "floor:ledger.proposed",
      reason: "an agent proposes a ledger change; accept or reject",
      node: ev["node"]
    )
  end

  defp entry_proposed(st, _ev, _e, _status), do: st

  defp pys(nil), do: "None"
  defp pys(v) when is_binary(v), do: v
  defp pys(v), do: inspect(v)

  defp supersede(st, target, by_id, ev) do
    Db.update(st, "ledger_entries", target, fn r ->
      if r["status"] in ["active", "resolved"],
        do: Map.merge(r, %{"status" => "superseded", "superseded_by" => by_id, "updated_at" => ev["received_at"]}),
        else: r
    end)
  end

  defp status(st, ev, s) do
    tgt = s["target"]
    op = s["op"]
    by = por(s["by"], %{})
    {st, n} = Db.next_rowid(st, "ledger_status_log")

    st =
      Db.replace(st, "ledger_status_log", %{
        "_rowid" => n,
        "target" => tgt,
        "op" => op,
        "ts" => por(s["ts"], ev["ts"]),
        "by_kind" => by["kind"],
        "via" => by["via"],
        "note" => s["note"],
        "data" => jd_if(s["data"]),
        "event_id" => ev["id"],
        "event_rowid" => ev["rowid"]
      })

    case Db.get(st, "ledger_entries", tgt) do
      nil -> st
      row -> status_op(st, ev, s, op, by, tgt, row, ev["received_at"])
    end
  end

  defp status_op(st, ev, s, op, by, tgt, row, at) do
    case op do
      op when op in ["revert", "expire", "reject"] ->
        close_entry(st, op, tgt, row, at)

      "confirm" ->
        confirm_entry(st, ev, by, tgt, row, at)

      op when op in ["pin", "unpin"] ->
        Db.update(st, "ledger_entries", tgt, %{"pinned" => if(op == "pin", do: 1, else: 0), "updated_at" => at})

      "review" ->
        review_entry(st, s, tgt, row, at)

      "use" ->
        use_entry(st, ev, s, tgt, row, at)

      _ ->
        st
    end
  end

  defp close_entry(st, op, tgt, row, at) do
    new = %{"revert" => "reverted", "expire" => "expired", "reject" => "rejected"}[op]
    st = Db.update(st, "ledger_entries", tgt, %{"status" => new, "updated_at" => at})
    st = reopen_superseded(st, tgt, row)
    st = if row["status"] == "proposed", do: Inbox.resolve_item(st, "ledger", tgt, "done", "source", op, at), else: st
    st = if op == "revert", do: Inbox.resolve_item(st, "ledger", tgt, "done", "source", "reverted", at), else: st

    Db.update(st, "grants", tgt, fn g ->
      Map.merge(g, %{
        "state" => if(op == "revert", do: "revoked", else: "expired"),
        "revoked_at" => por(g["revoked_at"], at)
      })
      |> Map.put("revoked_at", if(g["revoked_at"] == nil, do: at, else: g["revoked_at"]))
    end)
  end

  defp reopen_superseded(st, tgt, row) do
    if truthy?(row["supersedes"]) and row["status"] == "active" do
      other =
        Db.where(st, "ledger_entries", fn r ->
          r["supersedes"] == row["supersedes"] and r["status"] == "active" and r["id"] != tgt
        end)

      if other == [] do
        Db.update(st, "ledger_entries", row["supersedes"], fn r ->
          if r["status"] == "superseded" and r["superseded_by"] == tgt,
            do: Map.merge(r, %{"status" => "active", "superseded_by" => nil}),
            else: r
        end)
      else
        st
      end
    else
      st
    end
  end

  defp confirm_entry(st, ev, by, tgt, row, at) do
    cond do
      row["status"] == "proposed" ->
        st =
          Db.update(st, "ledger_entries", tgt, fn r ->
            Map.merge(r, %{
              "status" => "active",
              "human_owned" => if(by["kind"] == "human", do: 1, else: r["human_owned"]),
              "updated_at" => at
            })
          end)

        st = if truthy?(row["supersedes"]), do: supersede(st, row["supersedes"], tgt, ev), else: st
        Inbox.resolve_item(st, "ledger", tgt, "done", "source", "confirmed", at)

      row["type"] in ["assumption", "question", "thread"] ->
        st
        |> Db.update("ledger_entries", tgt, %{"status" => "resolved", "updated_at" => at})
        |> Inbox.resolve_item("ledger", tgt, "done", "source", "kept", at)

      true ->
        st
    end
  end

  defp review_entry(st, s, tgt, row, at) do
    f = Map.put(por(row["fields"], %{}), "review_status", g(por(s["data"], %{}), "review_status"))
    Db.update(st, "ledger_entries", tgt, %{"fields" => f, "updated_at" => at})
  end

  defp use_entry(st, ev, s, tgt, row, at) do
    data = por(s["data"], %{})
    f = por(row["fields"], %{})
    f = if g(data, "remaining") != nil, do: Map.put(f, "uses_left", data["remaining"]), else: f
    used = por(s["ts"], ev["ts"])
    f = Map.put(f, "last_used_at", used)

    st
    |> Db.update("ledger_entries", tgt, %{"fields" => f, "updated_at" => at})
    |> Db.update("grants", tgt, fn g -> Map.merge(g, %{"uses" => (g["uses"] || 0) + 1, "last_used_at" => used}) end)
  end

  def grant_changed(st, ev) do
    p = ev["payload"]
    gid = p["grant"]

    by_gid =
      if truthy?(gid), do: g(Db.first(st, "grants", fn r -> r["grant_id"] == gid end), "policy_id"), else: nil

    pid = por(p["policy"], by_gid, gid)

    case p["op"] do
      "created" ->
        grant_created(st, ev, p, pid, gid)

      "used" ->
        st
        |> Db.update("grants", pid, %{"last_used_at" => ev["ts"]})
        |> audit(ev, ev["node"], "grant_use", "agent", p["why"], %{
          "op" => "grant",
          "args" => %{"op" => "revoke", "policy" => pid}
        })

      op when op in ["revoked", "expired"] ->
        Db.update(st, "grants", pid, %{
          "state" => op,
          "revoked_at" => ev["ts"],
          "revoked_via" => por(p["via"], "revoke")
        })

      _ ->
        st
    end
  end

  defp grant_created(st, ev, p, pid, gid) do
    nodes = if truthy?(p["nodes"]), do: p["nodes"], else: nil

    cols = %{
      "via" => p["via"],
      "ask" => p["ask"],
      "node" => por(p["session"], ev["node"]),
      "allows" => p["allows"],
      "grant_when" => p["when"],
      "nodes" => nodes,
      "expires_at" => p["expires_at"]
    }

    if Db.exists?(st, "grants", pid) do
      Db.update(st, "grants", pid, fn r ->
        Enum.reduce(Map.put(cols, "grant_id", gid), r, fn {k, v}, r -> if r[k] == nil, do: Map.put(r, k, v), else: r end)
        |> Map.put("created_by", por(p["by"], "human"))
      end)
    else
      Db.replace(
        st,
        "grants",
        Map.merge(cols, %{
          "policy_id" => pid,
          "topic" => ev["topic"],
          "d12_class" => por(p["d12_class"], p["class"], "other"),
          "scope" => por(p["scope"], %{}),
          "state" => "open",
          "created_at" => ev["ts"],
          "created_by" => por(p["by"], "human"),
          "grant_id" => gid
        })
      )
    end
  end

  def proposal_created(st, ev) do
    p = ev["payload"]
    pid = p["proposal"]
    kind = por(p["kind"], "other")

    if not truthy?(pid) do
      st
    else
      body = por(p["body"], %{})

      st =
        Db.replace(st, "proposals", %{
          "id" => pid,
          "topic" => ev["topic"],
          "node" => ev["node"],
          "kind" => kind,
          "body" => body,
          "state" => "open",
          "outcome" => nil,
          "target" => g(body, "target"),
          "note" => nil,
          "takeaway" => ev["takeaway"],
          "created_at" => ev["ts"],
          "resolved_at" => nil,
          "event_rowid" => ev["rowid"]
        })

      st = supersede_graduated(st, ev, kind, g(body, "graduated_from"), pid)
      eid = g(por(g(body, "entry"), %{}), "id")

      st =
        if kind == "ledger_supersede" and truthy?(eid),
          do: Inbox.resolve_item(st, "ledger", eid, "auto_resolved", "source", "tracked as #{pid}", ev["received_at"]),
          else: st

      if handoff_ask?(st, ev, kind, pid), do: st, else: proposal_item(st, ev, kind, pid, body)
    end
  end

  defp handoff_ask?(st, ev, kind, pid) do
    kind == "handoff" and
      Db.first(st, "asks", fn a ->
        a["status"] == "open" and a["topic"] == ev["topic"] and is_binary(a["body"]) and
          String.contains?(String.downcase(a["body"]), String.downcase(pid))
      end) != nil
  end

  defp proposal_reason(kind, body) do
    cond do
      kind == "build_suggestion" and truthy?(g(body, "graduated_from")) ->
        "graduated from #{body["graduated_from"]}"

      kind == "graduate" ->
        "Retired: graduation is now a build suggestion."

      true ->
        Map.get(
          %{
            "ledger_supersede" => "an agent proposes replacing a human-owned entry",
            "treevee" => "root proposes a treevee run — start it if you agree",
            "rule" => "drafted from your feedback · nothing becomes a rule until you Keep it"
          },
          kind,
          "#{kind} proposal"
        )
    end
  end

  defp proposal_item(st, ev, kind, pid, body) do
    item(st, ev,
      source_type: "proposal",
      source_id: pid,
      subkind: "proposal:#{kind}",
      takeaway: take(por(ev["takeaway"], "#{kind} proposal"), 200),
      tier: Map.get(@proposal_floor, kind, "fyi"),
      protected: false,
      rule: "floor:I8.#{kind}",
      reason: proposal_reason(kind, body),
      node: ev["node"]
    )
  end

  # a build suggestion filed as the successor of an earlier one closes it, so the old one leaves the
  # open list (and the stuck-proposal sweep) instead of lingering open forever
  defp supersede_graduated(st, ev, "build_suggestion", prev, pid) when is_binary(prev) and prev != "" do
    case Db.get(st, "proposals", prev) do
      %{"state" => "open"} ->
        st
        |> Db.update("proposals", prev, fn r ->
          Map.merge(r, %{
            "state" => "resolved",
            "outcome" => "superseded",
            "target" => pid,
            "note" => "superseded by #{pid}",
            "resolved_at" => ev["ts"]
          })
        end)
        |> Inbox.resolve_item("proposal", prev, "done", "source", "superseded", ev["received_at"])

      _ ->
        st
    end
  end

  defp supersede_graduated(st, _ev, _kind, _prev, _pid), do: st

  def proposal_resolved(st, ev) do
    p = ev["payload"]
    pid = p["proposal"]
    outcome = p["outcome"]

    st =
      Db.update(st, "proposals", pid, fn r ->
        Map.merge(r, %{
          "state" => if(outcome == "deferred", do: "open", else: "resolved"),
          "outcome" => outcome,
          "target" => if(p["target"] != nil, do: p["target"], else: r["target"]),
          "note" => p["note"],
          "resolved_at" => ev["ts"]
        })
      end)

    if outcome != "deferred",
      do: Inbox.resolve_item(st, "proposal", pid, "done", "source", outcome, ev["received_at"]),
      else: st
  end
end
