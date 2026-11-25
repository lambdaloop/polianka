defmodule Polianka.Projection.Core do
  @moduledoc "Port of the core reducers in `polianka_hub/reduce/__init__.py` (topics, sessions, turns, posts, results...)."
  import Polianka.Projection.Util
  alias Polianka.Projection.{Db, Inbox}

  @modes ~w(research ops build studio)
  @format_of_mode %{"research" => "async", "ops" => "async", "build" => "gated", "studio" => "live"}
  def norm_mode(m), do: if(m in @modes, do: m, else: nil)
  def format_of_mode(m), do: Map.get(@format_of_mode, m)

  @session_cols ~w(parent name title depth kind harness model thinking mode role effort access sandbox sandbox_state gate
    plan_ref autonomy autonomy_effective process_target status status_detail status_reason next_step pending_inputs_count
    claimed_by claim context_tokens context_window compactions cost_usd cost_base_usd session_file scratch_dir process
    prompt task_card_ref completed_at completed_by outcome effective_access)
  @not_null_defaults %{
    "title" => "",
    "model" => "",
    "thinking" => "",
    "kind" => "pi",
    "status" => "idle",
    "pending_inputs_count" => 0,
    "compactions" => 0,
    "cost_usd" => 0,
    "cost_base_usd" => 0,
    "autonomy_effective" => "assume"
  }
  @session_enums [
    {"format", ~w(async gated live), nil},
    {"kind", ~w(pi process), "pi"},
    {"sandbox_state", ~w(on unavailable off), nil},
    {"status", ~w(working waiting_watch waiting_ask idle errored paused stopped claimed complete starting), "idle"}
  ]

  def session_fields(s) do
    out = Map.take(s, @session_cols)

    out =
      if Map.has_key?(s, "mode") do
        m = norm_mode(s["mode"])
        out |> Map.put("mode", m) |> Map.put("format", if(m, do: format_of_mode(m)))
      else
        out
      end

    out =
      if Map.has_key?(s, "sandbox") do
        sb = s["sandbox"]
        Map.put(out, "sandbox_state", if(truthy?(sb), do: g(sb, "state")))
      else
        out
      end

    out = if is_map(s["process"]), do: Map.put(out, "process_target", s["process"]["target"]), else: out
    Map.new(out, fn {k, v} -> {k, if(v == nil, do: Map.get(@not_null_defaults, k), else: v)} end)
  end

  def coerce_enums(f) do
    Enum.reduce(@session_enums, f, fn {col, allowed, fb}, f ->
      if Map.has_key?(f, col) and f[col] != nil and f[col] not in allowed, do: Map.put(f, col, fb), else: f
    end)
  end

  @doc "The newest topic.renamed seen so far wins over a (stale) root name."
  def held_name(st, tid, name, title) do
    case Db.aux(st, {:rename, tid}) do
      nil -> {name, title}
      %{"name" => ^name} -> {name, title}
      rn -> {rn["name"], por(rn["title"], rn["name"])}
    end
  end

  def upsert_session(st, s, topic, at, is_root \\ nil, extra \\ nil) do
    f = s |> session_fields() |> Map.merge(extra || %{}) |> coerce_enums()
    sid = s["id"]
    old = Db.get(st, "sessions", sid)
    is_root = if is_root == nil, do: g(Db.get(st, "topics", topic), "root_session") == sid, else: is_root

    f =
      if is_root or (old != nil and truthy?(old["is_root"])) do
        f = Enum.reduce(["mode", "format"], f, fn k, f -> if Map.has_key?(f, k), do: Map.put(f, k, nil), else: f end)

        if Map.has_key?(f, "name") do
          {n, t} = held_name(st, topic, f["name"], f["title"])
          f = Map.put(f, "name", n)
          if Map.has_key?(f, "title"), do: Map.put(f, "title", t), else: f
        else
          f
        end
      else
        f
      end

    if old == nil do
      f = Map.put_new(f, "name", por(s["name"], sid))
      f = Map.put_new(f, "depth", Map.get(s, "depth", if(is_root, do: 0, else: 1)))

      Db.replace(
        st,
        "sessions",
        Map.merge(f, %{
          "id" => sid,
          "topic" => topic,
          "is_root" => bool_int(is_root),
          "created_at" => por(s["created_at"], at),
          "updated_at" => at
        })
      )
    else
      Db.update(st, "sessions", sid, fn r ->
        r |> Map.merge(f) |> Map.put("is_root", max(r["is_root"] || 0, bool_int(is_root))) |> Map.put("updated_at", at)
      end)
    end
  end

  def open_interval(st, node, status, at) do
    st
    |> close_open_interval(node, at)
    |> Db.replace("status_intervals", %{
      "node" => node,
      "status" => status,
      "started_at" => at,
      "ended_at" => nil,
      "waiting_on_human" => bool_int(status == "waiting_ask")
    })
    |> Db.update_aux(:open_interval, %{}, &Map.put(&1, node, {node, at}))
  end

  def close_open_interval(st, node, at) do
    case Map.get(Db.aux(st, :open_interval, %{}), node) do
      nil ->
        st

      k ->
        st
        |> Db.update("status_intervals", k, fn r -> if r["ended_at"] == nil, do: %{r | "ended_at" => at}, else: r end)
        |> Db.update_aux(:open_interval, %{}, &Map.delete(&1, node))
    end
  end

  defp topic?(st, ev), do: Db.exists?(st, "topics", ev["topic"])
  defp session?(st, id), do: id != nil and Db.exists?(st, "sessions", id)

  def audit(st, ev, vals) do
    Db.insert_ignore!(st, "audit_rows", Map.merge(%{"event_rowid" => ev["rowid"], "topic" => ev["topic"], "ts" => ev["ts"]}, vals))
  end

  defp resolve_node_items(st, node, type, pred, reason, at) do
    st
    |> Db.where("inbox_items", fn i -> i["node"] == node and i["source_type"] == type and i["state"] == "open" and pred.(i) end)
    |> Enum.sort_by(& &1["id"])
    |> Enum.reduce(st, fn it, st -> Inbox.resolve_item(st, type, it["source_id"], "auto_resolved", "source", reason, at) end)
  end

  defp ungrouped(i), do: i["group_key"] == nil
  def resolve_turn_errors(st, node, reason, at), do: resolve_node_items(st, node, "turn_error", &ungrouped/1, reason, at)
  def close_reports(st, node, reason, at), do: resolve_node_items(st, node, "report", fn _ -> true end, reason, at)

  # ------------------------------------------------------------- reducers
  def topic_hello(st, ev) do
    p = ev["payload"]
    at = ev["received_at"]
    t = por(p["topic"], %{})
    tid = por(t["id"], ev["topic"])
    old = Db.get(st, "topics", tid)
    {name, title} = held_name(st, tid, por(t["name"], tid), por(t["title"], t["name"], ""))

    new = %{
      "id" => tid,
      "name" => name,
      "title" => title,
      "host" => por(p["host"], t["host"], ""),
      # B86: a hello without a folder (stale snapshot) keeps the known one
      "folder" => por(t["folder"], old && old["folder"], ""),
      "root_session" => t["root_session"],
      "online" => 1,
      "generation" => por(p["gen"], t["generation"]),
      "settings" => por(t["settings"], %{}),
      "capabilities" => por(p["capabilities"], []),
      "offline_reason" => nil,
      "last_hello_at" => at,
      "updated_at" => at,
      "ext_release" => p["ext_release"],
      "root_mode" => p["root_mode"]
    }

    st =
      if old == nil do
        Db.replace(st, "topics", Map.merge(new, %{"created_at" => por(t["created_at"], at), "archived" => 0, "ext_stale_since" => nil}))
      else
        stale = if old["ext_release"] == p["ext_release"], do: old["ext_stale_since"], else: nil
        Db.replace(st, "topics", old |> Map.merge(new) |> Map.put("ext_stale_since", stale))
      end

    st = Db.insert_ignore!(st, "topic_ingest", %{"topic" => tid})
    rs = t["root_session"]

    cond do
      not truthy?(rs) ->
        st

      not session?(st, rs) ->
        upsert_session(
          st,
          %{
            "id" => rs,
            "name" => if(truthy?(t["name"]), do: name, else: "root"),
            "title" => if(truthy?(t["title"]), do: title, else: ""),
            "depth" => 0,
            "parent" => nil,
            "kind" => "pi",
            "status" => "idle"
          },
          tid,
          at,
          true
        )

      true ->
        Db.update(st, "sessions", rs, %{"is_root" => 1, "depth" => 0})
    end
  end

  def topic_offline(st, ev) do
    at = ev["received_at"]
    tid = ev["topic"]
    cur = g(Db.get(st, "topics", tid), "generation")

    cond do
      not topic?(st, ev) ->
        st

      ev["origin"] == "ext" and truthy?(ev["gen"]) and truthy?(cur) and ev["gen"] != cur ->
        st

      true ->
        st = Db.update(st, "topics", tid, %{"online" => 0, "offline_reason" => g(ev["payload"], "reason"), "updated_at" => at})
        nodes = st |> Db.where("sessions", &(&1["topic"] == tid)) |> Enum.map(& &1["id"])
        st = Enum.reduce(nodes, st, &close_open_interval(&2, &1, at))

        st
        |> Db.where("ui_dialogs", &(&1["topic"] == tid and &1["status"] == "open"))
        |> Enum.reduce(st, fn d, st ->
          st
          |> Db.update("ui_dialogs", d["dialog_id"], %{"status" => "stale", "closed_at" => at})
          |> Inbox.resolve_item("dialog", d["dialog_id"], "auto_resolved", "source", "stale", at)
        end)
    end
  end

  def replay_gap(st, ev) do
    p = ev["payload"]
    st = Db.insert_ignore!(st, "topic_ingest", %{"topic" => ev["topic"]})

    Db.update(st, "topic_ingest", ev["topic"], fn r ->
      gaps = (por(r["gaps"], []) || []) ++ [[p["from"], p["to"], ev["received_at"], ev["origin"], p["reason"]]]
      %{r | "gaps" => gaps}
    end)
  end

  def node_snapshot(st, ev) do
    s = por(ev["payload"]["session"], %{})

    if not truthy?(s["id"]) or not topic?(st, ev) do
      st
    else
      st
      |> upsert_session(s, ev["topic"], ev["received_at"])
      |> Inbox.recompute_node_floors(s["id"], ev["received_at"])
    end
  end

  def session_spawned(st, ev) do
    p = ev["payload"]
    s = por(p["session"], p)

    if not truthy?(s["id"]) or not topic?(st, ev) do
      st
    else
      extra =
        [{"task_card_ref", p["task_card_ref"]}, {"task_excerpt", por(p["task_excerpt"], s["task_excerpt"])}]
        |> Enum.filter(fn {_, v} -> truthy?(v) end)
        |> Map.new()

      st =
        st
        |> upsert_session(s, ev["topic"], ev["received_at"], nil, if(extra == %{}, do: nil, else: extra))
        |> open_interval(s["id"], por(s["status"], "idle"), ev["received_at"])

      if truthy?(p["actor"]) and p["actor"] != "human" do
        audit(st, ev, %{
          "node" => s["id"],
          "kind" => "spawn",
          "actor" => p["actor"],
          "takeaway" => por(ev["takeaway"], "spawned #{s["name"]}"),
          "why" => jd_if(p["why"]),
          "undo" => nil
        })
      else
        st
      end
    end
  end

  @activity ~w(status status_detail cost_usd context_tokens compactions pending_inputs_count)
  @status_keys ~w(status status_detail status_reason next_step pending_inputs_count cost_usd context_tokens context_window
    compactions model thinking completed_at completed_by outcome autonomy_effective)

  def session_status(st, ev) do
    p = ev["payload"]
    at = ev["received_at"]
    node = ev["node"]

    cond do
      node == nil ->
        st

      not session?(st, node) and not topic?(st, ev) ->
        st

      true ->
        {st, cur} =
          case Db.get(st, "sessions", node) do
            nil ->
              st = upsert_session(st, %{"id" => node, "name" => node, "depth" => 1, "kind" => "pi", "status" => por(p["status"], "idle")}, ev["topic"], at)
              {st, %{"status" => nil, "cost_usd" => 0, "status_detail" => nil, "context_tokens" => nil, "compactions" => nil, "pending_inputs_count" => nil}}

            r ->
              {st, r}
          end

        st = cost_on_status(st, ev, cur["cost_usd"])
        f = Map.take(p, @status_keys)
        # a complete session stays complete: the host's turn-end idle (or the stop that finalizes it) can land
        # after session.completed; only real work (a reopen's working) moves it on. Board fields still apply.
        f = if cur["status"] == "complete" and p["status"] != "working", do: Map.drop(f, ["status", "status_detail"]), else: f
        f = if truthy?(p["sandbox_state"]), do: Map.put(f, "sandbox_state", p["sandbox_state"]), else: f

        f =
          if Map.has_key?(p, "waiting_on") do
            wo = if is_list(p["waiting_on"]), do: p["waiting_on"] |> Enum.filter(&is_map/1) |> Enum.take(4), else: []
            Map.put(f, "waiting_on", jd_if(wo))
          else
            f
          end

        f = if is_map(p["access"]), do: Map.put(f, "access", p["access"]), else: f
        f = coerce_enums(f)
        f = Enum.reduce(["model", "thinking"], f, fn k, f -> if Map.has_key?(f, k) and f[k] == nil, do: Map.put(f, k, ""), else: f end)
        f = if Enum.any?(@activity, &(Map.has_key?(f, &1) and not num_eq(f[&1], cur[&1]))), do: Map.put(f, "last_activity_at", at), else: f

        # declared done (hub_status done: true): the whole task is finished and only Lili's complete is left.
        # A new turn (the session's own turn-start status) clears it; so does false. A complete session never carries it.
        f =
          cond do
            cur["status"] == "complete" -> f
            p["declared_done"] == true -> Map.put(f, "declared_done_at", at)
            p["declared_done"] == false or p["turn_start"] == true -> Map.put(f, "declared_done_at", nil)
            true -> f
          end

        st = Db.update(st, "sessions", node, Map.put(f, "updated_at", at))
        new = f["status"]

        if truthy?(new) and new != cur["status"] do
          st = st |> open_interval(node, new, at) |> Inbox.recompute_node_floors(node, at)

          st =
            case new do
              "working" -> st |> close_reports(node, "session resumed", at) |> resolve_turn_errors(node, "session continued", at)
              "stopped" -> resolve_turn_errors(st, node, "session stopped", at)
              _ -> st
            end

          case g(Db.get(st, "sessions", node), "parent") do
            par when par not in [nil, ""] -> Inbox.recompute_node_floors(st, par, at)
            _ -> st
          end
        else
          st
        end
    end
  end

  def num_eq(a, b) when is_number(a) and is_number(b), do: a == b
  def num_eq(a, b), do: a === b

  def cost_on_status(st, ev, prev_cost) do
    p = ev["payload"]
    node = ev["node"]

    if p["cost_usd"] == nil or node == nil do
      st
    else
      c = p["cost_usd"] / 1
      at = ev["received_at"]
      prev = (prev_cost || 0) / 1
      delta = c - prev
      delta = if delta < -1.0e-9, do: c, else: delta
      day = String.slice(at, 0, 10)

      st =
        if abs(delta) > 1.0e-12,
          do: Db.upsert(st, "cost_daily", %{"day" => day, "node" => node, "topic" => ev["topic"], "delta_usd" => delta}, &%{&1 | "delta_usd" => &1["delta_usd"] + delta}),
          else: st

      bym = p["cost_by_model"]
      byp = p["cost_by_purpose"]
      tok = if is_number(p["tokens"]), do: p["tokens"]
      last = Map.get(Db.aux(st, :last_cost_sample, %{}), node)
      t_last = parse_iso(last)
      t_now = parse_iso(at)
      row = %{"cost_usd" => c, "cost_by_model" => jd_if(bym), "cost_by_purpose" => jd_if(byp), "tokens" => tok}

      st =
        if last && t_last && t_now && t_now - t_last < 60 do
          Db.update(st, "cost_samples", {node, last}, row)
        else
          st
          |> Db.replace("cost_samples", Map.merge(row, %{"node" => node, "topic" => ev["topic"], "ts" => at}))
          |> Db.update_aux(:last_cost_sample, %{}, fn m -> Map.update(m, node, at, &max(&1, at)) end)
        end

      sets =
        [{"cost_by_model", bym}, {"cost_by_purpose", byp}, {"tokens", tok && trunc(tok)}]
        |> Enum.reject(fn {_, v} -> v == nil end)
        |> Map.new()

      if sets == %{}, do: st, else: Db.update(st, "sessions", node, sets)
    end
  end

  def lifecycle(st, ev) do
    at = ev["received_at"]
    node = ev["node"]

    cond do
      node == nil ->
        st

      ev["type"] == "session.resumed" ->
        Db.update(st, "sessions", node, %{"status_reason" => nil, "updated_at" => at})

      g(Db.get(st, "sessions", node), "status") == "complete" ->
        st

      true ->
        s = if ev["type"] == "session.paused", do: "paused", else: "stopped"
        st = Db.update(st, "sessions", node, %{"status" => s, "status_reason" => ev["payload"]["reason"], "updated_at" => at})
        st = open_interval(st, node, s, at)
        if s == "stopped", do: resolve_turn_errors(st, node, "session stopped", at), else: st
    end
  end

  def close_session_items(st, node, reason, at) do
    st
    |> Db.where("inbox_items", &(&1["node"] == node and &1["state"] == "open"))
    |> Enum.sort_by(& &1["id"])
    |> Enum.reduce(st, fn it, st -> Inbox.resolve_item(st, it["source_type"], it["source_id"], "auto_resolved", "source", reason, at) end)
  end

  def completed(st, ev) do
    p = ev["payload"]
    at = ev["received_at"]
    node = ev["node"]

    if not session?(st, node) do
      st
    else
      outcome = p["outcome"]

      st =
        Db.update(st, "sessions", node, %{
          "status" => "complete",
          "status_reason" => "completed",
          "status_detail" => por(outcome, "complete"),
          "completed_at" => por(p["completed_at"], ev["ts"]),
          "completed_by" => por(p["completed_by"], "human"),
          "declared_done_at" => nil,
          "outcome" => outcome,
          "updated_at" => at
        })

      st = st |> open_interval(node, "complete", at) |> close_session_items(node, "completed", at)

      case g(Db.get(st, "sessions", node), "parent") do
        par when par not in [nil, ""] -> Inbox.recompute_node_floors(st, par, at)
        _ -> st
      end
    end
  end

  def reopened(st, ev) do
    at = ev["received_at"]
    node = ev["node"]

    if not session?(st, node) do
      st
    else
      st =
        Db.update(st, "sessions", node, fn r ->
          was_complete = r["status"] == "complete"

          Map.merge(r, %{
            "status" => if(was_complete, do: "idle", else: r["status"]),
            "status_reason" => if(r["status_reason"] == "completed", do: nil, else: r["status_reason"]),
            "status_detail" => if(was_complete, do: "reopened", else: r["status_detail"]),
            "completed_at" => nil,
            "completed_by" => nil,
            "outcome" => nil,
            "updated_at" => at
          })
        end)

      if g(Db.get(st, "sessions", node), "status") == "idle", do: open_interval(st, node, "idle", at), else: st
    end
  end

  def session_archived(st, ev) do
    node = por(ev["payload"]["node"], ev["node"])

    cond do
      not truthy?(node) -> st
      ev["type"] == "session.archived" -> Db.update(st, "sessions", node, %{"archived_at" => ev["ts"]})
      true -> Db.update(st, "sessions", node, %{"archived_at" => nil})
    end
  end

  def reported(st, ev) do
    p = ev["payload"]
    at = ev["received_at"]
    node = por(p["session"], ev["node"])

    if not truthy?(node) do
      st
    else
      st = close_reports(st, node, "superseded by a newer report", at)

      open_asks =
        (por(p["ask_ids"], []) || [])
        |> Enum.filter(fn a -> match?(%{"state" => "open"}, Inbox.by_source(st, "ask", a)) end)

      if p["reason"] == "blocked" and open_asks == [] do
        name = por(p["name"], g(Db.get(st, "sessions", node), "name", node))
        tk = squash(p["takeaway"])
        n = String.length(tk)

        takeaway =
          if tk != "", do: "#{name} is blocked: #{String.slice(tk, 0, 160)}#{if n > 160, do: "…", else: ""}", else: "#{name} is blocked"

        {st, _} =
          Inbox.create_item(st, ev,
            source_type: "report",
            source_id: ev["id"],
            subkind: "report:blocked",
            takeaway: takeaway,
            tier: "now",
            protected: true,
            rule: "floor:report.blocked",
            reason: "#{name} is blocked and needs you",
            node: node
          )

        st
      else
        st
      end
    end
  end

  def turn_ended(st, ev) do
    p = ev["payload"]
    at = ev["received_at"]
    node = ev["node"]

    if node == nil do
      st
    else
      st = Db.update(st, "sessions", node, %{"last_turn_outcome" => p["outcome"], "last_turn_at" => ev["ts"], "last_activity_at" => at})

      if p["outcome"] in ["errored", "aborted"] do
        st
      else
        st |> Inbox.refresh_retry_groups(ev["topic"], at) |> resolve_turn_errors(node, "recovered on its own", at)
      end
    end
  end

  def turn_error(st, ev) do
    p = ev["payload"]
    at = ev["received_at"]
    node = ev["node"]
    st = resolve_turn_errors(st, node, "superseded by a newer error", at)

    if Inbox.grouped_turn_error?(p) do
      gk = "retry:#{por(p["error_class"], "other")}"
      topic = ev["topic"]

      exists =
        Db.first(st, "inbox_items", &(&1["topic"] == topic and &1["source_type"] == "turn_error" and &1["state"] == "open" and &1["group_key"] == gk))

      st =
        if exists do
          st
        else
          soon = truthy?(p["auto_retrying"])

          {st, _} =
            Inbox.create_item(st, ev,
              source_type: "turn_error",
              source_id: ev["id"],
              subkind: "turn_error:retrying",
              takeaway: por(ev["takeaway"], "turn failed"),
              tier: if(soon, do: "soon", else: "now"),
              protected: false,
              rule: if(soon, do: "floor:B.retrying", else: "floor:B.retry_stopped"),
              reason: if(soon, do: "a transient error; the session is being resumed automatically", else: "automatic retries have stopped"),
              node: node,
              group_key: gk
            )

          st
        end

      Inbox.refresh_retry_groups(st, topic, at)
    else
      {tier, prot, rule, reason} = Inbox.floor_for_turn_error(st, node)
      err = por(p["error"], "")
      sub = if String.contains?(String.downcase(err), "abort"), do: "aborted", else: "errored"

      {st, _} =
        Inbox.create_item(st, ev,
          source_type: "turn_error",
          source_id: ev["id"],
          subkind: "turn_error:#{sub}",
          takeaway: por(ev["takeaway"], take(por(p["error"], "turn error"), 200)),
          tier: tier,
          protected: prot,
          rule: rule,
          reason: reason,
          node: node
        )

      st
    end
  end

  def input_received(st, ev) do
    node = por(ev["payload"]["node"], ev["node"])
    if truthy?(node) and ev["payload"]["actor"] == "human" do
      # Lili wrote to it: a declared-done flag no longer holds
      st = if g(Db.get(st, "sessions", node), "declared_done_at"), do: Db.update(st, "sessions", node, %{"declared_done_at" => nil}), else: st
      close_reports(st, node, "answered", ev["received_at"])
    else
      st
    end
  end

  def presence_changed(st, ev) do
    p = ev["payload"]
    if p["node"] == nil and p["state"] in ["present", "away"], do: Db.update(st, "topics", ev["topic"], %{"presence" => p["state"]}), else: st
  end

  def insert_post(st, ev, post, result_id \\ nil) do
    pid = post["id"]
    node = por(post["node"], ev["node"])

    if not truthy?(pid) or not truthy?(node) do
      st
    else
      st =
        Db.replace(st, "posts", %{
          "id" => pid,
          "node" => node,
          "topic" => ev["topic"],
          "event_rowid" => ev["rowid"],
          "takeaway" => por(post["takeaway"], ev["takeaway"], ""),
          "text" => post["text"],
          "level" => por(post["level"], "fyi"),
          "links" => por(post["links"], %{}),
          "result_id" => result_id,
          "studio" => jd_if(post["studio"]),
          "created_at" => por(post["created_at"], ev["ts"])
        })

      st = Db.delete_where(st, "attachments", &(&1["post"] == pid))

      st =
        (por(post["attachments"], []) || [])
        |> Enum.with_index()
        |> Enum.reduce(st, fn {a, i}, st ->
          blob = bare_sha(a["blob"])
          pb = bare_sha(a["preview_blob"])
          meta = por(a["meta"], %{})
          meta = if truthy?(a["name"]), do: Map.put_new(meta, "name", a["name"]), else: meta

          st =
            Db.replace(st, "attachments", %{
              "post" => pid,
              "idx" => i,
              "blob" => blob,
              "local_path" => a["local_path"],
              "kind" => por(a["kind"], "file"),
              "mime" => a["mime"],
              "bytes" => a["bytes"],
              "caption" => a["caption"],
              "preview_blob" => pb,
              "meta" => meta
            })

          Enum.reduce([blob, pb], st, fn b, st ->
            if truthy?(b), do: Db.insert_ignore!(st, "blob_refs", %{"blob" => b, "ref_type" => "post", "ref_id" => pid}), else: st
          end)
        end)

      if post["level"] in ["plan", "scope_change"] do
        {st, _} =
          Inbox.create_item(st, ev,
            source_type: "post",
            source_id: pid,
            subkind: "post:#{post["level"]}",
            takeaway: por(post["takeaway"], ""),
            tier: "fyi",
            protected: false,
            rule: "floor:I15.#{post["level"]}",
            reason: if(post["level"] == "plan", do: "plan before big work", else: "scope changed"),
            node: node
          )

        st
      else
        st
      end
    end
  end

  def post_created(st, ev), do: insert_post(st, ev, ev["payload"])

  def result_created(st, ev) do
    p = ev["payload"]
    res = por(p["result"], %{})
    post = por(p["post"], %{})
    rid = res["id"]

    if not truthy?(rid) do
      st
    else
      st = insert_post(st, ev, post, rid)
      status = if res["status"] in [nil, "", "unreviewed", "noted"], do: "accepted", else: res["status"]

      st =
        Db.replace(st, "results", %{
          "id" => rid,
          "post" => por(res["post"], post["id"]),
          "node" => por(res["node"], post["node"], ev["node"]),
          "topic" => ev["topic"],
          "claim" => por(res["claim"], ev["takeaway"], ""),
          "key" => bool_int(res["key"]),
          "status" => status,
          "series" => res["series"],
          "metrics" => por(res["metrics"], %{}),
          "confidence" => res["confidence"],
          "provenance" => por(res["provenance"], %{}),
          "supersedes" => res["supersedes"],
          "superseded_by" => res["superseded_by"],
          "review" => jd_if(res["review"]),
          "reviews" => por(res["reviews"], []),
          "review_requests" => por(res["review_requests"], []),
          "thread" => res["thread"],
          "claim_id" => res["claim_id"],
          "detail" => Map.take(res, ~w(label version_kind reason title summary method limitations ruled_out state)),
          "created_at" => por(res["created_at"], ev["ts"]),
          "updated_at" => ev["received_at"]
        })

      if truthy?(res["supersedes"]) do
        sup = res["supersedes"]
        new_st = if g(Db.get(st, "results", sup), "status") == "rejected", do: "rejected", else: "superseded"

        st
        |> Db.update("results", sup, %{"superseded_by" => rid, "status" => new_st})
        |> Inbox.resolve_item("result", sup, "auto_resolved", "source", "superseded", ev["received_at"])
      else
        st
      end
    end
  end
end
