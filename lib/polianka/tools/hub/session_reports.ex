defmodule Polianka.Tools.Hub.SessionReports do
  @moduledoc """
  Session reports shared by the hub tools: the stored report, the events a done report writes and
  the dependents it wakes.
  """

  alias Polianka.Persist.Raw
  alias Polianka.Projection.Db
  alias Polianka.Tools.Hub.{Lookup, Outputs, Report}
  import Polianka.Tools.Hub.Common
  import Polianka.Tools.Hub.EdgeIo

  # a report to the topic's root session goes to its Root.Server wake queue; false: no root server here
  @doc false
  def root_report(ctx, parent, me, reason, body, next) do
    root = Db.get(ctx.proj, "topics", ctx.topic)["root_session"]

    with true <- parent == root,
         pid when is_pid(pid) <- Polianka.Locality.root_server(ctx.topic, cross: true) do
      r = %{
        "session" => ctx.session,
        "name" => me["name"] || ctx.session,
        "reason" => reason,
        "takeaway" => trunc(body, 600),
        "next" => if(next == "manager", do: "manager", else: next),
        "fyi" => reason in ["done", "fyi"]
      }

      io({:root_report, ctx.session, reason, :erlang.phash2(body)}, false, fn ->
        try do
          Polianka.Root.Server.report(pid, r) == :ok
        catch
          :exit, _ -> false
        end
      end)
    else
      _ -> false
    end
  end

  @doc """
  A session reported (`reason` done | blocked | errored | aborted | ...) outside a tool call, as TS
  children.report at turn settle: the same events as contact_parent's report, for the caller to
  append (`session.reported`, on done `report.snapshot`), report.json written on done, and waiting
  siblings messaged. Idempotent per (session, `key`): pass a stable key such as the turn id.
  """
  def session_report(proj, topic, sid, reason, takeaway, now, key) do
    me = Db.get(proj, "sessions", sid)
    trow = Db.get(proj, "topics", topic)
    host = trow["host"]

    ctx = %{
      proj: proj,
      topic: topic,
      ts: now,
      session: sid,
      key: "rep" <> String.replace("#{sid}#{key}", ~r/[^A-Za-z0-9]/, ""),
      edge: if(is_binary(host) and host != "", do: host),
      cwd: nil
    }

    if me == nil, do: {:error, "unknown session #{sid}"}, else: {:ok, report_events(ctx, me, reason, takeaway, 0)}
  end

  @doc """
  TS ledgerRefreshText (root.ts:4058) after a compaction: the text reminding session `sid` of its
  ledger card and its own report outline; nil for an unknown session.
  """
  def ledger_refresh_text(proj, sid) do
    if Db.get(proj, "sessions", sid) do
      doc = Db.get(proj, "reports", sid)["report"]
      outline = if is_map(doc), do: Report.outline(doc), else: "(no report yet: start one with report_update)"

      "[polianka ledger_refresh] Context was compacted. Your ledger card is in the polianka_ledger_card section; your task card in <polianka_task>.\n\n" <>
        "Your report (outline; update it with report_update):\n" <> outline
    end
  end

  @doc "Deliver `ledger_refresh_text/2` to `sid` (best effort; `key` makes it once per compaction)."
  def ledger_refresh(proj, topic, sid, key) do
    case ledger_refresh_text(proj, sid) do
      nil ->
        {:error, :unknown_session}

      text ->
        ctx = %{
          proj: proj,
          topic: topic,
          session_id: nil,
          key: "lr" <> String.replace("#{sid}#{key}", ~r/[^A-Za-z0-9]/, "")
        }

        deliver(ctx, sid, "follow_up", text)
    end
  end

  @doc false
  def report_events(ctx, me, reason, takeaway, n0) do
    sid = me["id"]
    name = me["name"] || sid
    parent = me["parent"] || Db.get(ctx.proj, "topics", ctx.topic)["root_session"]
    role = me["role"] || "thread"
    scratch = me["scratch_dir"] || if(Polianka.PathSafe.valid_name?(name), do: "dev/sessions/#{name}")
    rj = done_report(ctx, reason, sid, role, takeaway, report_file(ctx, scratch))

    tk =
      if reason == "done" and is_map(rj) and is_binary(rj["takeaway"]) and String.trim(rj["takeaway"]) != "",
        do: rj["takeaway"],
        else: takeaway

    item = reported_item(ctx, me, rj, {reason, takeaway, tk}, {name, scratch, parent})
    one = String.replace(to_string(takeaway || ""), ~r/\s+/, " ")

    evs =
      [on(ev(ctx, n0, "session.reported", item, "#{name} #{reason}: #{one}"), sid)] ++
        snapshot_events(ctx, sid, rj, n0) ++ declared_done_events(ctx, sid, reason, n0)

    if reason == "done",
      do:
        notify_dependents(
          ctx,
          me,
          "[polianka] #{name} finished: #{trunc(String.replace(to_string(tk || ""), ~r/\s+/, " "), 200)} — you declared you wait on it."
        )

    evs
  end

  # the report.json a done session ends with: its hand-written one, else derived (and written out); nil otherwise
  defp done_report(ctx, "done", sid, role, takeaway, rj_path) do
    snap =
      Lookup.where_of_session(ctx, "report_snapshots", sid, &(&1["session"] == sid))
      |> Enum.max_by(&to_string(&1["at"]), fn -> nil end)

    hand =
      if rj_path,
        do: io({:hand_report, rj_path}, nil, fn -> read_hand_report(rj_path) |> fresh_hand(rj_path, snap) end)

    rj = if hand != nil, do: hand, else: derive_report(ctx, sid, role, takeaway)

    if hand == nil and rj_path,
      do: io({:write_report, rj_path}, nil, fn -> write_report(rj_path, rj) end)

    rj
  end

  defp done_report(_ctx, _reason, _sid, _role, _takeaway, _rj_path), do: nil

  defp reported_item(ctx, me, rj, {reason, takeaway, tk}, {name, scratch, parent}) do
    sid = me["id"]

    asks =
      Lookup.where_of_session(
        ctx,
        "asks",
        sid,
        &(&1["status"] == "open" and (&1["session"] == sid or &1["node"] == sid))
      )
      |> Enum.map(& &1["id"])

    %{
      "session" => sid,
      "name" => name,
      "reason" => reason,
      "takeaway" => trunc(to_string(takeaway || ""), 8192),
      "report_path" => if(rj != nil, do: "#{scratch}/report.json"),
      "result_ids" => Enum.take((rj && rj["result_ids"]) || session_result_ids(ctx, sid), 6),
      "ask_ids" => asks,
      "duration_s" => nil,
      "cost_usd" => me["cost_usd"] || 0,
      "at" => ctx.ts,
      "parent" => parent,
      "report_takeaway" => trunc(String.trim(to_string(tk || "")), 800)
    }
  end

  # a final report ("done") is the plain signal that the work is finished and only Lili's complete is left:
  # the same done flag hub_status done: true sets (Loose ends lists it under "say they are finished")
  defp declared_done_events(ctx, sid, "done", n0),
    do: [on(ev(ctx, n0 + 2, "session.status", %{"declared_done" => true}), sid)]

  defp declared_done_events(_ctx, _sid, _reason, _n0), do: []

  defp snapshot_events(_ctx, _sid, nil, _n0), do: []

  defp snapshot_events(ctx, sid, rj, n0) do
    rev = Lookup.get(ctx, "reports", sid)["rev"] || 0

    [
      on(
        ev(ctx, n0 + 1, "report.snapshot", %{
          "session" => sid,
          "rev" => rev,
          "report_json" => augment_report(ctx, sid, rj)
        }),
        sid
      )
    ]
  end

  @doc "Sessions of the topic that declared they wait on `me` (waiting_on by id or name)."
  def dependents(proj, topic, me) do
    Db.where(
      proj,
      "sessions",
      &(&1["topic"] == topic and &1["id"] != me["id"] and
          &1["status"] not in ["complete", "stopped", "killed", "archived"])
    )
    |> Enum.filter(fn s ->
      Enum.any?(List.wrap(s["waiting_on"]), fn
        t when is_binary(t) ->
          t in [me["id"], me["name"]]

        %{} = m ->
          Enum.any?([m["id"], m["session"], m["target"], m["name"]], &(&1 != nil and &1 in [me["id"], me["name"]]))

        _ ->
          false
      end)
    end)
  end

  # TS notifyDependents: a sibling message to each session that said it waits on this one
  defp notify_dependents(ctx, me, text) do
    for d <- dependents(ctx.proj, ctx.topic, me),
        do:
          deliver(
            %{ctx | key: ctx.key <> "d" <> String.replace(d["id"], ~r/[^A-Za-z0-9]/, "")},
            d["id"],
            "follow_up",
            text
          )

    :ok
  end

  defp report_file(ctx, scratch) do
    folder = Db.get(ctx.proj, "topics", ctx.topic)["folder"]

    with true <- is_binary(folder) and folder != "" and Polianka.Fs.dir?(folder),
         true <- is_binary(scratch) and not String.starts_with?(scratch, "/"),
         {:ok, dir} <- Polianka.PathSafe.normalize(scratch, folder),
         {:ok, base} <- Polianka.PathSafe.normalize(folder),
         true <- dir != base,
         {:ok, real} <- Polianka.PathSafe.realpath_loose(dir),
         {:ok, real_base} <- Polianka.PathSafe.realpath(folder),
         true <- real != real_base and Polianka.PathSafe.under?(real, real_base),
         file = Path.join(real, "report.json"),
         true <- not symlink?(file) do
      file
    else
      _ -> nil
    end
  end

  # the scratch folder is the session's own: a symlink in it (or on the way) must not lead the hub's read and
  # write of report.json outside the topic folder
  defp symlink?(path), do: match?({:ok, _}, Polianka.Fs.read_link(path))

  # a hand-written report.json (no derived_from) wins on done (TS: fresh this run; core has no run start)
  defp read_hand_report(path) do
    with {:ok, b} <- Polianka.Fs.read(path),
         {:ok, %{} = rj} <- JSON.decode(b),
         false <- Map.has_key?(rj, "derived_from"),
         do: rj,
         else: (_ -> nil)
  end

  # a hand report.json already taken by an earlier done (snapshot at or after its mtime) is stale:
  # the living report wins again
  defp fresh_hand(nil, _, _), do: nil
  defp fresh_hand(hand, _, nil), do: hand

  defp fresh_hand(hand, path, snap) do
    with {:ok, mt} <- Polianka.Fs.mtime(path),
         {:ok, at, _} <- DateTime.from_iso8601(to_string(snap["at"])),
         true <- DateTime.to_unix(at) >= mt do
      nil
    else
      _ -> hand
    end
  end

  defp write_report(path, rj) do
    Polianka.Fs.mkdir_p(Path.dirname(path))
    tmp = path <> ".tmp#{System.unique_integer([:positive])}"

    with :ok <- Raw.write(:export, tmp, JSON.encode!(rj)),
         do: Raw.rename(:export, tmp, path)
  end

  defp session_result_ids(ctx, sid),
    do:
      Lookup.where_of_session(ctx, "results", sid, &(&1["node"] == sid or &1["session"] == sid))
      |> Enum.sort_by(&(&1["created_at"] || ""))
      |> Enum.map(& &1["id"])

  defp augment_report(ctx, sid, rj),
    do: if(Map.has_key?(rj, "outputs"), do: rj, else: Map.put(rj, "outputs", Outputs.of(ctx, sid)))

  # A done-when item is a bare string, a legacy [text, done] pair or an item map {text, need, state, ...};
  # the done report must render all of them (to_string/1 on a map raised Protocol.UndefinedError).
  @doc false
  def done_when_json(item) do
    g = Report.goal_item(item)
    base = %{"text" => g["text"], "done" => g["state"] == "done"}
    if is_map(item), do: Map.merge(Map.take(g, ~w(need note evidence)), Map.put(base, "state", g["state"])), else: base
  end

  defp item_text(%{"text" => t}), do: to_string(t)
  defp item_text(x) when is_map(x) or is_list(x), do: JSON.encode!(x)
  defp item_text(x), do: to_string(x)

  @doc "report.json derived from the living report at done (reports.ts derive; schema polianka.report/<role>/1)."
  def derive_report(ctx, sid, role, fallback) do
    row = Lookup.get(ctx, "reports", sid)
    doc = row && (row["report"] || %{})
    bl = (doc && doc["blocks"]) || []
    claims = Enum.filter(bl, &(&1["kind"] == "claim"))
    now = Enum.find(bl, &(&1["kind"] == "now"))
    result = (doc && doc["result"]) || (row && row["result"])
    fb = trunc(String.trim(String.replace(to_string(fallback || ""), ~r/\s+/, " ")), 800)

    rj = %{
      "schema" => "polianka.report/#{role}/1",
      "derived_from" => if(row, do: "report v#{row["rev"] || doc["rev"] || 0}"),
      "takeaway" => if(not blank?(result), do: result, else: if(fb != "", do: fb, else: "(no result line)")),
      "found" => found_claims(claims),
      "ruled_out" =>
        claims
        |> Enum.filter(&Regex.match?(~r/^(ruled out|not |no )/i, to_string(&1["text"])))
        |> Enum.map(& &1["text"]),
      "next" =>
        if(now && now["next"], do: [now["next"]], else: []) ++ Enum.map(block_items(bl, "notdone"), &item_text/1),
      "result_ids" => Enum.uniq(Enum.filter(Enum.map(claims, & &1["result"]), & &1) ++ session_result_ids(ctx, sid)),
      "done_when" => Enum.map(List.wrap(now && now["done_when"]), &done_when_json/1)
    }

    rj = if is_list(doc && doc["pin"]) and doc["pin"] != [], do: Map.put(rj, "pin", doc["pin"]), else: rj
    rj = Map.put(rj, "outputs", Outputs.of(ctx, sid))
    role_fields(rj, role, bl)
  end

  defp block_items(bl, k), do: bl |> Enum.filter(&(&1["kind"] == k)) |> Enum.flat_map(&List.wrap(&1["items"]))

  defp found_claims(claims) do
    claims
    |> Enum.reject(&(&1["label"] == "speculative"))
    |> Enum.map(
      &%{
        "claim" => &1["text"],
        "label" => &1["label"],
        "confidence" => &1["confidence"],
        "evidence" => &1["evidence"] || [],
        "result" => &1["result"]
      }
    )
  end

  # what a role adds to its report.json: builders list commits, operators a state, reviewers a summary
  defp role_fields(rj, role, bl) do
    rj =
      if role in ~w(builder worker operator) do
        commits =
          block_items(bl, "commits")
          |> Enum.map(fn
            %{"sha" => s} -> s
            s when is_binary(s) -> s
            _ -> nil
          end)
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()

        Map.merge(rj, %{"commits" => commits, "not_done" => Enum.map(block_items(bl, "notdone"), &item_text/1)})
      else
        rj
      end

    rj =
      if role == "operator",
        do: Map.put(rj, "state", if(Enum.all?(rj["done_when"], & &1["done"]), do: "done", else: "partial")),
        else: rj

    if role == "reviewer", do: Map.put(rj, "summary", rj["takeaway"]), else: rj
  end

  # reports.ts seed: v1 at spawn, Now (first task line) + the done-when items unticked
  @doc false
  def seed_report(ctx, n, sid, title, task, done_when, mode) do
    first = seed_first(task, title)
    dw = done_when |> List.wrap() |> Enum.filter(&is_binary/1) |> Enum.map(&[trunc(&1, 500), false])
    light = mode in ["build", "ops"]

    blocks = seed_blocks(first, dw, light)

    doc = %{
      "session" => sid,
      "rev" => 1,
      "variant" => if(light, do: "light", else: "full"),
      "title" => title,
      "subtitle" => nil,
      "result" => nil,
      "blocks" => blocks,
      "folded" => [],
      "updated_at" => ctx.ts
    }

    diff = "report v1 · #{length(blocks)} section#{if length(blocks) == 1, do: "", else: "s"}"

    p = %{
      "session" => sid,
      "rev" => 1,
      "minor" => false,
      "ops" => [%{"op" => "seed"}],
      "diff_line" => diff,
      "changed_blocks" => Enum.map(blocks, & &1["id"]),
      "figure_ids" => [],
      "note" => "seeded from the task card",
      "report" => doc
    }

    on(ev(ctx, n, "report.updated", p, diff), sid)
  end

  defp seed_first(task, title) do
    body = (task || "") |> String.replace(~r/^#.*\n/m, "") |> String.trim()

    body
    |> String.split("\n")
    |> Enum.map(&String.trim(String.replace(&1, ~r/^[-*\d.\s]+/, "")))
    |> Enum.find(&(&1 != "")) || title
  end

  defp seed_blocks(first, dw, light) do
    [
      %{
        "id" => "now",
        "kind" => "now",
        "rev" => 1,
        "doing" => trunc("Starting: #{first}", 500),
        "next" => nil,
        "done_when" => dw
      }
    ] ++
      if(light,
        do: [
          %{"id" => "commits", "kind" => "commits", "rev" => 1, "items" => []},
          %{"id" => "notdone", "kind" => "notdone", "rev" => 1, "items" => []}
        ],
        else: []
      )
  end
end
