defmodule Polianka.Projection.Core2 do
  @moduledoc "Core reducers, part 2 (port of hub reduce/__init__.py lines 679-1135)."
  import Polianka.Projection.Util
  alias Polianka.Projection.{Db, Inbox, Core}

  @ask_status ["open", "answered", "cancelled", "superseded"]

  def ask_created(st, ev) do
    a = ev["payload"] |> stamp_spec_route(st, ev) |> route_into_access()
    aid = a["id"]

    if not truthy?(aid) do
      st
    else
      node = por(a["node"], ev["node"])

      st
      |> Db.replace("asks", Map.merge(ask_row(a, ev, node), run_fields(a)))
      |> ask_blob_refs(a, aid)
      |> supersede_ask(a, ev["received_at"])
      |> ask_item(ev, a, node)
    end
  end

  defp ask_row(a, ev, node) do
    cls = a["irreversible_class"]
    qs = a["questions"]
    sig = ask_signals(a)

    row = %{
      "id" => a["id"],
      "node" => node,
      "session" => por(a["session"], node),
      "topic" => ev["topic"],
      "kind" => por(a["kind"], "question"),
      "takeaway" => por(a["takeaway"], ev["takeaway"], ""),
      "body" => por(a["body"], ""),
      "evidence" => por(a["evidence"], []),
      "options" => por(a["options"], []),
      "recommended" => a["recommended"],
      "irreversible_class" => cls,
      "meanwhile" => a["meanwhile"],
      "supersedes" => a["supersedes"],
      "grp" => a["group"],
      "gate" => jd_if(a["gate"]),
      "presence_at_creation" => a["presence_at_creation"],
      "warning" => jd_if(a["warning"]),
      "grant_ref" => a["grant"],
      "status" => if(a["status"] in @ask_status, do: a["status"], else: "open"),
      "cancel_reason" => a["cancel_reason"],
      "delivered_at" => a["delivered_at"],
      "answer" => jd_if(a["answer"]),
      "created_at" => por(a["created_at"], ev["ts"]),
      "access" => if(is_map(a["access"]), do: a["access"], else: nil),
      "questions" => if(is_list(qs) and qs != [], do: qs, else: nil),
      "closed_at" => nil
    }

    row |> Map.merge(ask_flags(a)) |> put_flags(a) |> then(&if(sig != %{}, do: Map.put(&1, "signals", sig), else: &1))
  end

  # the 0/1 columns an ask leaves on unless its payload says false
  defp ask_flags(a) do
    for k <- ~w(allow_free_text blocking auto_assume), into: %{}, do: {k, if(a[k] == false, do: 0, else: 1)}
  end

  defp put_flags(row, a) do
    row = if truthy?(a["allow_partial"]), do: Map.put(row, "allow_partial", 1), else: row
    if truthy?(a["reopened"]), do: Map.put(row, "reopened", true), else: row
  end

  # the command a broker card asks to run: the manager's bounds check reads it from this row; a card past
  # the manager's bounds keeps its refusal reason here, so the manager's wake offers only decline
  defp run_fields(a) do
    a |> Map.take(["argv", "cwd", "paths", "refusal"]) |> Enum.reject(fn {_, v} -> v == nil end) |> Map.new()
  end

  # a broker card the topic's approval mode routes to the manager carries its route at the top level;
  # the inbox and hub_approve read `access.route`, so the route is copied into the access map
  defp route_into_access(a) do
    case a["route"] do
      nil -> a
      route -> Map.put(a, "access", Map.put(if(is_map(a["access"]), do: a["access"], else: %{}), "route", route))
    end
  end

  defp ask_signals(a) do
    Map.take(a, ["unblocks", "reversible", "files", "files_inferred", "risk"])
    |> Enum.reject(fn {_, v} -> v == nil end)
    |> Map.new()
  end

  defp ask_blob_refs(st, a, aid) do
    Enum.reduce(por(a["evidence"], []), st, fn e, st ->
      b = bare_sha(g(e, "blob"))
      if b, do: Db.insert_ignore!(st, "blob_refs", %{"blob" => b, "ref_type" => "ask", "ref_id" => aid}), else: st
    end)
  end

  defp supersede_ask(st, a, at) do
    if truthy?(a["supersedes"]) do
      sup = a["supersedes"]

      st =
        if g(Db.get(st, "asks", sup), "status") == "open",
          do: Db.update(st, "asks", sup, %{"status" => "superseded", "closed_at" => at}),
          else: st

      Inbox.resolve_item(st, "ask", sup, "auto_resolved", "source", "superseded", at)
    else
      st
    end
  end

  # a build spec goes to the topic's manager (no card to Lili) unless the topic's settings turn specs_to_manager
  # off (route "lili") or Lili reopened it (undo); same rule as Polianka.Tools.Hub.SpecDelegation.specs_to_manager?/1
  defp spec_route(st, ev, a) do
    settings = (Db.get(st, "topics", ev["topic"]) || %{})["settings"]

    cond do
      not ((a["irreversible_class"] == "build_spec" and not truthy?(a["reopened"])) or Inbox.fast_spec?(a)) ->
        a["route"]

      is_map(settings) and settings["specs_to_manager"] == false ->
        "lili"

      true ->
        "manager"
    end
  end

  # the route is stamped on the ask itself, so every Lili-facing list (not only the inbox item) leaves a spec out
  defp stamp_spec_route(a, st, ev) do
    case spec_route(st, ev, a) do
      nil -> a
      route -> Map.put(a, "route", route)
    end
  end

  defp ask_item(st, ev, a, node) do
    if por(a["status"], "open") == "open" do
      cls = a["irreversible_class"]
      route = spec_route(st, ev, a)

      {tier, prot, rule, reason} =
        Inbox.floor_for_ask(st, Map.merge(a, %{"irreversible_class" => cls, "node" => node, "route" => route}))

      {st, _} =
        Inbox.create_item(st, ev,
          source_type: "ask",
          source_id: a["id"],
          subkind: "ask:#{por(a["kind"], "question")}",
          takeaway: por(a["takeaway"], ev["takeaway"], ""),
          tier: tier,
          protected: prot,
          rule: rule,
          reason: reason,
          node: node,
          score: if(truthy?(cls), do: 1.5, else: 0.0),
          group_key: if(truthy?(a["group"]), do: "ag:#{a["group"]}", else: nil)
        )

      st
    else
      st
    end
  end

  def ask_answered(st, ev) do
    p = ev["payload"]
    aid = p["ask"]

    if Db.exists?(st, "asks", aid) do
      st
      |> Db.update("asks", aid, %{"status" => "answered", "answer" => p["answer"], "closed_at" => ev["received_at"]})
      |> Inbox.resolve_item("ask", aid, "done", "source", "answered", ev["received_at"])
    else
      st
    end
  end

  @doc """
  The manager (hub_approve) or the project-root rule answered an ask: it leaves Lili's open
  cards at once, before the edge's `ask.answered` arrives (that one overwrites the answer).
  The answer carries `"pending" => true` so the hub still accepts the delegated delivery.
  """
  def ask_delegated(st, ev) do
    p = ev["payload"] || %{}
    aid = p["ask"]

    if is_binary(aid) and g(Db.get(st, "asks", aid), "status") == "open" do
      ans = %{"option" => p["option"], "actor" => p["actor"] || "manager", "via" => "delegation", "pending" => true}

      st
      |> Db.update("asks", aid, %{"status" => "answered", "answer" => ans, "closed_at" => ev["received_at"]})
      |> Inbox.resolve_item("ask", aid, "done", "source", "answered", ev["received_at"])
    else
      st
    end
  end

  def ask_cancelled(st, ev) do
    p = ev["payload"]
    aid = p["ask"]

    if Db.exists?(st, "asks", aid) do
      st
      |> Db.update("asks", aid, %{
        "status" => "cancelled",
        "cancel_reason" => p["reason"],
        "closed_at" => ev["received_at"]
      })
      |> Inbox.resolve_item("ask", aid, "auto_resolved", "source", p["reason"], ev["received_at"])
    else
      st
    end
  end

  def dialog_opened(st, ev) do
    p = ev["payload"]
    did = p["dialog_id"]

    if not truthy?(did) do
      st
    else
      node = por(p["node"], ev["node"])
      st = store_dialog(st, ev, p, did, node)
      dialog_item(st, ev, p, did, node)
    end
  end

  defp store_dialog(st, ev, p, did, node) do
    at = ev["received_at"]
    t0 = parse_iso(ev["ts"]) || parse_iso(at)
    expires = if truthy?(p["timeout_ms"]) and t0, do: iso(t0 + p["timeout_ms"] / 1000), else: nil

    Db.replace(st, "ui_dialogs", %{
      "dialog_id" => did,
      "node" => node,
      "topic" => ev["topic"],
      "gen" => por(ev["gen"], ""),
      "method" => por(p["method"], "confirm"),
      "title" => p["title"],
      "payload" => p,
      "remote_answerable" => bool_int(p["remote_answerable"]),
      "status" => "open",
      "created_at" => at,
      "expires_at" => expires
    })
  end

  defp dialog_item(st, ev, p, did, node) do
    at = ev["received_at"]
    {tier, prot, rule, reason} = Inbox.floor_for_dialog(st, ev["topic"], p, parse_iso(at), parse_iso(at))
    title = por(p["title"], "dialog")

    tk =
      if truthy?(p["remote_answerable"]), do: "Dialog: #{title}", else: "root waiting on a terminal dialog: #{title}"

    {st, _} =
      Inbox.create_item(st, ev,
        source_type: "dialog",
        source_id: did,
        subkind: "dialog:#{py_str(p["method"])}",
        takeaway: take(tk, 200),
        tier: tier,
        protected: prot,
        rule: rule,
        reason: reason,
        node: node
      )

    st
  end

  defp py_str(nil), do: "None"
  defp py_str(s), do: to_string(s)

  def dialog_closed(st, ev) do
    p = ev["payload"]
    did = p["dialog_id"]
    at = ev["received_at"]

    if Db.exists?(st, "ui_dialogs", did) do
      outcome = if p["outcome"] in ["answered", "timed_out", "cancelled", "stale"], do: p["outcome"], else: "answered"

      st
      |> Db.update("ui_dialogs", did, %{"status" => outcome, "closed_via" => p["via"], "closed_at" => at})
      |> Inbox.resolve_item(
        "dialog",
        did,
        if(outcome == "answered", do: "done", else: "auto_resolved"),
        "source",
        outcome,
        at
      )
    else
      st
    end
  end

  def guard_decision(st, ev) do
    p = ev["payload"]
    node = por(p["node"], ev["node"])

    st =
      if p["decision"] == "observed" and not truthy?(p["ask"]) and p["check"] != "sandbox",
        do: guard_item(st, ev, p, node),
        else: st

    guard_audit(st, ev, p, node)
  end

  defp guard_item(st, ev, p, node) do
    check = p["check"]

    {st, _} =
      Inbox.create_item(st, ev,
        source_type: "guard",
        source_id: ev["id"],
        subkind: "guard:#{py_str(check)}",
        takeaway: por(ev["takeaway"], "guard: #{py_str(check)}"),
        tier: "fyi",
        protected: false,
        rule: "floor:I11.#{py_str(check)}",
        reason: "",
        node: node,
        score: 1.5
      )

    st
  end

  defp guard_audit(st, ev, p, node) do
    case p["decision"] do
      "allowed_grant" ->
        pol = List.first(por(p["policy_ids"], [nil]))

        Core.audit(st, ev, %{
          "node" => node,
          "kind" => "grant_use",
          "actor" => "agent",
          "takeaway" => ev["takeaway"],
          "why" => jd_if(p["why"]),
          "undo" => %{"op" => "grant", "args" => %{"op" => "revoke", "policy" => pol}}
        })

      "allowed_unconfirmed" ->
        Core.audit(st, ev, %{
          "node" => node,
          "kind" => "delete_unconfirmed",
          "actor" => "agent",
          "takeaway" => ev["takeaway"],
          "why" => jd_if(p["why"]),
          "undo" => nil
        })

      _ ->
        st
    end
  end

  def sandbox_changed(st, ev) do
    p = ev["payload"]
    node = por(p["node"], ev["node"])
    sess = Db.get(st, "sessions", node)

    st =
      if sess do
        sb = sb_map(sess["sandbox"])
        sb = Map.merge(sb, Map.take(p, ["state", "profile", "reason", "argv_sha"]))
        # a relaunch for an access change applied it: the row stops showing "access pending"
        sb =
          if p["reason"] == "access_changed" or is_map_key(p, "access_pending"),
            do: Map.put(sb, "access_pending", p["access_pending"] == true),
            else: sb

        sb =
          if truthy?(p["rw_added"]),
            do: Map.put(sb, "rw", (por(sb["rw"], []) ++ p["rw_added"]) |> Enum.uniq() |> Enum.sort()),
            else: sb

        vals = %{"sandbox" => sb, "sandbox_state" => p["state"]}

        vals =
          if is_map(p["effective_access"]), do: Map.put(vals, "effective_access", p["effective_access"]), else: vals

        Db.update(st, "sessions", node, vals)
      else
        st
      end

    Core.audit(st, ev, %{
      "node" => node,
      "kind" => "sandbox",
      "actor" => "auto",
      "takeaway" => por(ev["takeaway"], p["notice"]),
      "why" => jd_if(p["why"]),
      "undo" =>
        if(p["state"] == "off", do: %{"op" => "sandbox_ctl", "args" => %{"node" => node, "op" => "on"}}, else: nil)
    })
  end

  def topic_settings_changed(st, ev) do
    p = ev["payload"]
    patch = por(p["patch"], %{})

    st =
      case Db.get(st, "topics", ev["topic"]) do
        nil -> st
        t -> Db.update(st, "topics", ev["topic"], %{"settings" => Map.merge(por(t["settings"], %{}), patch)})
      end

    Core.audit(st, ev, %{
      "node" => ev["node"],
      "kind" => "settings",
      "actor" => por(p["actor"], "human"),
      "takeaway" => por(ev["takeaway"], "settings: #{Enum.join(Map.keys(patch), ", ")}"),
      "why" => nil,
      "undo" => if(truthy?(p["from"]), do: %{"op" => "topic_settings", "args" => %{"patch" => p["from"]}}, else: nil)
    })
  end

  def audit_g(st, ev, node, kind, actor, why, undo) do
    Core.audit(st, ev, %{
      "node" => node,
      "kind" => kind,
      "actor" => actor,
      "takeaway" => por(ev["takeaway"], ev["type"]),
      "why" => jd_if(why),
      "undo" => jd_if(undo)
    })
  end

  def assumption_made(st, ev) do
    p = ev["payload"]
    node = por(p["session"], ev["node"])

    undo =
      cond do
        truthy?(p["ask"]) ->
          %{"op" => "answer_ask", "args" => %{"ask" => p["ask"]}}

        truthy?(p["ledger_id"]) ->
          %{"op" => "ledger", "args" => %{"op" => "revert", "entry" => %{"id" => p["ledger_id"]}}}

        true ->
          nil
      end

    st = audit_g(st, ev, node, "assumption", "auto", p["why"], undo)

    {st, _} =
      Inbox.create_item(st, ev,
        source_type: "ledger",
        source_id: por(p["ledger_id"], ev["id"]),
        subkind: "ledger:assumption",
        takeaway: por(ev["takeaway"], "assumption made"),
        tier: "fyi",
        protected: false,
        rule: "floor:I3.assumption",
        reason: "assumed while you were away; still overridable",
        node: node
      )

    st
  end

  defp sb_map(%{} = m), do: m

  defp sb_map(b) when is_binary(b) and b != "",
    do:
      (case JSON.decode(b) do
         {:ok, %{} = m} -> m
         _ -> %{}
       end)

  defp sb_map(_), do: %{}

  @doc "session.settings_changed: the new settings map rides in the payload (`settings`), applied as is."
  def settings_changed(st, ev) do
    p = ev["payload"]
    node = por(p["node"], ev["node"])

    if truthy?(node) and is_map(p["settings"]) and Db.get(st, "sessions", node) != nil,
      do: Db.update(st, "sessions", node, %{"settings" => p["settings"], "updated_at" => ev["received_at"]}),
      else: st
  end

  def access_changed(st, ev) do
    p = ev["payload"]
    node = por(p["node"], ev["node"])

    st =
      if truthy?(node) and is_map(p["access"]),
        do: Db.update(st, "sessions", node, %{"access" => p["access"], "updated_at" => ev["received_at"]}),
        else: st

    # a live session's new access waits for its sandbox relaunch (sandbox.changed clears it)
    st =
      with true <- truthy?(node) and p["applies"] == "next_turn", %{} = sess <- Db.get(st, "sessions", node) do
        Db.update(st, "sessions", node, %{"sandbox" => Map.put(sb_map(sess["sandbox"]), "access_pending", true)})
      else
        _ -> st
      end

    st =
      if truthy?(node) and is_map(p["effective_access"]),
        do: Db.update(st, "sessions", node, %{"effective_access" => p["effective_access"]}),
        else: st

    if p["by"] not in [nil, "human"] do
      actor = if p["by"] in ["agent", "auto", "hub"], do: p["by"], else: "agent"
      audit_g(st, ev, node, "access", actor, p["why"], nil)
    else
      st
    end
  end

  def dev_committed(st, ev), do: audit_g(st, ev, ev["node"], "dev_commit", "auto", nil, nil)

  def result_reviewed(st, ev) do
    p = ev["payload"]
    rid = p["result"]

    case Db.get(st, "results", rid) do
      nil ->
        st

      row ->
        rv = por(p["review"], %{})
        reviews = por(row["reviews"], []) ++ if(truthy?(rv), do: [rv], else: [])
        human = Map.get(rv, "by", "human") == "human"
        s = if p["status"] == "unreview", do: nil, else: p["status"]
        sets = %{"review" => jd_if(rv), "reviews" => reviews, "updated_at" => ev["received_at"]}
        sets = if human and truthy?(s), do: Map.put(sets, "status", s), else: sets

        st =
          st
          |> Db.update("results", rid, sets)
          |> Db.replace("result_reviews", %{
            "event_id" => ev["id"],
            "result" => rid,
            "by" => por(rv["by"], "human"),
            "verdict" => rv["verdict"],
            "status_after" => por(rv["status_after"], p["status"]),
            "note" => rv["note"],
            "report_post" => rv["report_post"],
            "at" => por(rv["at"], ev["ts"]),
            "fact" => por(p["fact"], rv["fact"]),
            "event_rowid" => ev["rowid"]
          })

        if human and p["status"] in ["accepted", "rejected"],
          do: Inbox.resolve_item(st, "result", rid, "done", "source", "reviewed", ev["received_at"]),
          else: st
    end
  end

  def result_updated(st, ev) do
    p = ev["payload"]
    rid = p["result"]
    patch = por(p["patch"], %{})
    st = if Db.exists?(st, "results", rid), do: apply_result_patch(st, ev, rid, patch), else: st

    case Db.get(st, "results", rid) do
      nil ->
        st

      row ->
        st = if truthy?(row["key"]) and row["status"] == "unreviewed", do: key_result_item(st, ev, rid, row), else: st

        if truthy?(patch["superseded_by"]) or Map.get(patch, "key", :none) == false or row["status"] == "superseded",
          do:
            Inbox.resolve_item(st, "result", rid, "auto_resolved", "source", "superseded or demoted", ev["received_at"]),
          else: st
    end
  end

  defp apply_result_patch(st, ev, rid, patch) do
    Enum.reduce(["key", "series", "thread", "superseded_by", "status", "review_requests"], st, fn k, st ->
      if Map.has_key?(patch, k) do
        v = if k == "key", do: bool_int(patch[k]), else: patch[k]
        v = if k == "status" and v in ["unreviewed", "noted"], do: "accepted", else: v
        Db.update(st, "results", rid, %{k => v, "updated_at" => ev["received_at"]})
      else
        st
      end
    end)
  end

  defp key_result_item(st, ev, rid, row) do
    {st, _} =
      Inbox.create_item(st, ev,
        source_type: "result",
        source_id: rid,
        subkind: "result:key",
        takeaway: take(row["claim"], 200),
        tier: "soon",
        protected: false,
        rule: "floor:I2.key_result",
        reason: "key result; drives a decision",
        node: row["node"],
        score: 1.0
      )

    st
  end

  def topic_archived(st, ev) do
    tid = por(ev["payload"]["topic"], ev["topic"])

    if Db.exists?(st, "topics", tid),
      do: Db.update(st, "topics", tid, %{"archived" => if(ev["type"] == "topic.archived", do: 1, else: 0)}),
      else: st
  end

  # a finished merge marks the source as merged into the target (the page redirects there); an undo clears it
  def topic_merged(st, ev) do
    p = ev["payload"]
    tid = por(p["topic"], ev["topic"])

    cond do
      not Db.exists?(st, "topics", tid) -> st
      ev["type"] == "topic.unmerged" -> Db.update(st, "topics", tid, %{"merged_into" => nil})
      p["phase"] == "done" -> Db.update(st, "topics", tid, %{"merged_into" => p["into"]})
      true -> st
    end
  end

  # the folder moved: the topic row shows the new one, and a later hello carrying the old one does not undo it
  def topic_root_moved(st, ev) do
    p = ev["payload"]
    tid = por(p["topic"], ev["topic"])

    if Db.exists?(st, "topics", tid) and truthy?(p["to"]),
      do: st |> Db.put_aux({:folder, tid}, p["to"]) |> Db.update("topics", tid, %{"folder" => p["to"]}),
      else: st
  end

  def topic_renamed(st, ev) do
    p = ev["payload"]
    tid = por(p["topic"], ev["topic"])
    t = Db.get(st, "topics", tid)

    if t == nil or not truthy?(p["to"]) do
      st
    else
      title = por(p["title_to"], p["to"])

      st =
        st
        |> Db.put_aux({:rename, tid}, %{"name" => p["to"], "title" => title})
        |> Db.update("topics", tid, %{"name" => p["to"], "title" => title, "updated_at" => ev["received_at"]})

      if truthy?(t["root_session"]) and Db.exists?(st, "sessions", t["root_session"]),
        do: Db.update(st, "sessions", t["root_session"], %{"name" => p["to"], "title" => title}),
        else: st
    end
  end

  @doc """
  `session.renamed`: the session's display name changes (the id, folders and branches stay). The `session_names`
  row keeps the name (so a later snapshot with the spawn name does not revert it), the old names (they stay
  reserved and keep resolving) and the history (undo). The session row carries the newest rename for its page.
  """
  def session_renamed(st, ev) do
    p = ev["payload"] || %{}
    sid = p["sid"]
    s = sid && Db.get(st, "sessions", sid)

    if s == nil or not truthy?(p["to"]) or truthy?(s["is_root"]) do
      st
    else
      at = por(ev["received_at"], ev["ts"])
      h = %{"id" => por(p["rid"], ev["id"]), "from" => p["from"], "to" => p["to"], "by" => p["by"], "at" => at}
      h = if truthy?(p["undo_of"]), do: Map.put(h, "undo_of", p["undo_of"]), else: h

      row =
        Db.get(st, "session_names", sid) || %{"sid" => sid, "topic" => s["topic"], "old_names" => [], "history" => []}

      olds = [s["name"] | row["old_names"] || []] |> Enum.reject(&(&1 in [nil, "", p["to"]])) |> Enum.uniq()

      row =
        Map.merge(row, %{
          "name" => p["to"],
          "old_names" => Enum.take(olds, 20),
          "history" => Enum.take([h | row["history"] || []], 20),
          "updated_at" => at
        })

      st
      |> Db.replace("session_names", row)
      |> Db.update("sessions", sid, %{"name" => p["to"], "renamed" => shown_rename(h)})
      |> Core.audit(ev, %{
        "node" => sid,
        "kind" => "rename",
        "actor" => p["by"],
        "takeaway" => "renamed #{s["name"]} to #{p["to"]}"
      })
    end
  end

  # an undo clears the page's "renamed" line (and its Undo button)
  defp shown_rename(%{"undo_of" => _}), do: nil
  defp shown_rename(h), do: Map.take(h, ["from", "to", "by", "at"])
end
