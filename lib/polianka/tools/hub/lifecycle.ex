defmodule Polianka.Tools.Hub.Lifecycle do
  @moduledoc """
  Session lifecycle tools: `hub_kill`, `hub_session`, `hub_handoff`, `hub_list`, `hub_view_cookie`.
  """

  alias Polianka.Projection.Db
  alias Polianka.Tools.Hub.{Lookup, ReportTool}
  require Logger
  import Polianka.Tools.Hub.Common
  import Polianka.Tools.Hub.EdgeIo

  @handoff_headings ["## Takeaway", "## State", "## Next steps", "## Open loops"]

  @session_words %{
    "complete" =>
      ~r/(\b(complete[ds]?|done|finish(ed)?|resolved?|close[ds]?|wrap(ped)?\s+(it\s+)?up|mark\s+(it\s+)?(as\s+)?(complete|done|resolved))\b|✔|✅)/iu,
    "reopen" => ~r/\b(re-?open(ed)?|resume|continue)\b/i,
    "archive" => ~r/\barchive\b/i,
    "unarchive" => ~r/\bunarchive\b/i
  }

  # core records session.stopped and tells each session's edge to stop it quietly
  @doc false
  def hub_kill(a, ctx) do
    rec = find_session(ctx, a["id"])

    cond do
      rec == nil ->
        {:error, "hub_kill: unknown_target #{a["id"]}"}

      not descendant?(ctx, rec["id"]) ->
        {:error, "hub_kill: not_your_descendant"}

      rec["status"] in ["stopped", "killed"] ->
        {:error, "hub_kill: already_stopped"}

      rec["status"] == "complete" ->
        {:error, "hub_kill: already_complete: #{rec["name"]} is marked complete (✔) and not running"}

      claimed = Enum.find([rec | descendants(ctx, rec["id"])], &truthy_claim?/1) ->
        {:error, "hub_kill: #{claimed["name"]} is claimed by Lili (release it first)"}

      true ->
        reason = "killed by #{node_name(ctx, ctx.session)}#{if blank?(a["reason"]), do: "", else: ": #{a["reason"]}"}"
        targets = [rec | Enum.reject(descendants(ctx, rec["id"]), &(&1["status"] in ["stopped", "killed", "complete"]))]

        with :ok <-
               edge_all(
                 ctx,
                 targets,
                 "kill",
                 &%{"op" => "kill", "session" => &1["id"], "topic" => ctx.topic, "reason" => reason, "quiet" => true}
               ) do
          evs =
            targets
            |> Enum.with_index()
            |> Enum.map(fn {s, i} ->
              on(
                ev(
                  ctx,
                  i,
                  "session.stopped",
                  %{"actor" => "agent", "reason" => reason, "via" => "tool"},
                  "stopped #{s["name"]}"
                ),
                s["id"]
              )
            end)

          n = length(targets)
          # G29 (accessrt.ts onKill): withdraw a killed session's open access/start card
          ids = Enum.map(targets, & &1["id"])

          cards =
            Db.where(
              ctx.proj,
              "asks",
              &(&1["status"] == "open" and &1["irreversible_class"] == "access" and &1["access"]["session"] in ids)
            )

          evs =
            evs ++
              (cards
               |> Enum.with_index(n)
               |> Enum.map(fn {c, i} ->
                 ev(ctx, i, "ask.cancelled", %{"ask" => c["id"], "reason" => "session_killed"})
               end))

          ok(evs, "Stopped #{rec["name"]}#{if n > 1, do: " and #{n - 1} descendant(s)", else: ""}.", %{
            "stopped" => Enum.map(targets, & &1["id"])
          })
        end
    end
  end

  # hub_session (root.ts:4434): manager only; an agent acts only when Lili's latest words ask (D53)
  @doc false
  def hub_session(a, ctx) do
    op = to_string(a["op"] || "")
    rec = find_session(ctx, a["name"] || a["id"])
    human = ctx[:actor] == "human"

    cond do
      op not in ~w(complete reopen archive unarchive) ->
        {:error, "hub_session: op: complete|reopen|archive|unarchive"}

      not root?(ctx) ->
        {:error, "hub_session: manager only"}

      rec == nil ->
        {:error, "hub_session: unknown_target #{a["name"] || ""}"}

      not human and not human_asked?(ctx, @session_words[op]) ->
        Logger.info(
          "hub_session #{op} refused for #{ctx.session}: actor=#{inspect(ctx[:actor])} last_human=#{inspect(ctx[:last_human], limit: 6, printable_limit: 120)} settled=#{inspect(ctx[:last_settled_at])}"
        )

        {:error,
         "hub_session: " <>
           if(op == "complete",
             do:
               "only Lili marks sessions complete — her latest message must ask for it (complete/done/wrap up …); tell her it looks finished and let her decide",
             else:
               "only Lili #{%{"reopen" => "reopens", "archive" => "archives", "unarchive" => "unarchives"}[op]} sessions — her latest message must ask for it"
           )}

      true ->
        session_op(op, rec, a, ctx, if(human, do: {"human", "tui"}, else: {"agent", "socket"}))
    end
  end

  # hub_handoff (handoff.ts:261): the note must carry the required headings; core records it
  # (the edge's handoff flow picks up session.handoff)
  @doc false
  def hub_handoff(a, ctx) do
    note = to_string(a["note"] || "")

    missing =
      Enum.reject(@handoff_headings, fn h ->
        Regex.match?(Regex.compile!("^" <> String.replace(h, " ", "\\s+") <> "\\b", "mi"), note)
      end)

    me = Lookup.get(ctx, "sessions", ctx.session)

    cond do
      missing != [] ->
        {:error, "hub_handoff: note is missing headings: #{Enum.join(missing, ", ")}"}

      true ->
        t = Db.get(ctx.proj, "topics", ctx.topic)

        next =
          cond do
            t["presence"] == "present" -> "Lili approves the handoff (inbox); keep working until then."
            (me["autonomy_effective"] || "assume") == "assume" -> "Lili is away: the handoff proceeds after this turn."
            true -> "Lili is away and autonomy isn't 'assume': it waits for her."
          end

        _ =
          edge_cmd(ctx, ctx.session, "hnote:" <> ctx.key, %{
            "op" => "handoff_note",
            "session" => ctx.session,
            "topic" => ctx.topic,
            "note" => note
          })

        take =
          note
          |> String.split("\n")
          |> Enum.drop_while(&(not Regex.match?(~r/^##\s+Takeaway\b/i, &1)))
          |> Enum.drop(1)
          |> Enum.find("", &(String.trim(&1) != ""))
          |> String.trim()

        ok(
          [
            ev(
              ctx,
              0,
              "session.handoff",
              %{"trigger" => "agent", "state" => "offered", "note" => note},
              "handoff offered: #{default(take, node_name(ctx, ctx.session))}"
            )
          ],
          "Handoff note kept. #{next}",
          %{"state" => "offered"}
        )
    end
  end

  @doc false
  def hub_list(a, ctx) do
    ss = Db.where(ctx.proj, "sessions", &(&1["topic"] == ctx.topic))
    ss = if a["scope"] in ["children", nil], do: Enum.filter(ss, &(&1["parent"] == ctx.session)), else: ss
    jobs = ReportTool.live_jobs(ctx)

    ss =
      ss
      |> Enum.sort_by(& &1["id"])
      |> Enum.map(
        &(Map.take(&1, ~w(id name status status_detail parent))
          |> Map.put("jobs", Map.get(jobs, &1["id"], [])))
      )

    line = fn x ->
      js = Enum.map_join(x["jobs"], ", ", &"#{&1["name"]} (#{&1["status"]})")
      "#{x["name"]} (#{x["id"]}) #{ReportTool.status_text(x)}" <> if(js == "", do: "", else: " · jobs: " <> js)
    end

    ok([], ss |> Enum.map(line) |> Enum.join("\n") |> default("No sessions."), %{"sessions" => ss})
  end

  # hub_view_cookie: a ≤1 h read-only `_polianka_elixir` cookie for this session's own look at the
  # live hub (playwright scripts read PE_COOKIE); PoliankaWeb.ViewOnly refuses every write with it.
  # The audit event never carries the cookie itself.
  @doc false
  def hub_view_cookie(a, ctx) do
    now = System.os_time(:second)
    mins = a["minutes"]
    mins = if is_integer(mins) and mins > 0, do: min(mins, 60), else: 60

    case safe_mint(ctx.session, now + mins * 60, now) do
      {:ok, c} ->
        Logger.info("view_cookie.issued viewer=#{ctx.session} topic=#{ctx.topic} exp=#{c["expires_at"]}")

        p = %{
          "viewer" => ctx.session,
          "topic" => ctx.topic,
          "exp" => c["exp"],
          "expires_at" => c["expires_at"],
          "read_only" => true
        }

        ok(
          [ev(ctx, 0, "view_cookie.issued", p, "read-only hub view until #{c["expires_at"]}")],
          "Read-only hub view cookie (until #{c["expires_at"]}, GET only; writes answer \"read-only view\").\n" <>
            "export PE_COOKIE='#{c["cookie"]}' PE_BASE='#{c["base_url"]}'\n" <>
            "cookie name #{c["name"]}; scripts/live_ui_check.sh, click_check.py, overlap_check.py, broken_images.py read PE_COOKIE.",
          c
        )

      {:error, e} ->
        {:error, "hub_view_cookie: #{e}"}
    end
  end

  defp safe_mint(viewer, exp, now) when is_binary(viewer) do
    {:ok, PoliankaWeb.ViewOnly.mint(viewer, exp, now)}
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp safe_mint(_, _, _), do: {:error, "no session id"}

  defp truthy_claim?(s), do: s["claimed_by"] not in [nil, ""]

  @doc false
  def session_op("complete", rec, a, ctx, av), do: session_complete(rec, a, ctx, av)
  def session_op("reopen", rec, a, ctx, av), do: session_reopen(rec, a, ctx, av)
  def session_op(op, rec, _a, ctx, av), do: session_archive(op, rec, ctx, av)

  defp session_complete(rec, a, ctx, {actor, via}) do
    kids =
      if a["children"] == "keep", do: [], else: Enum.reject(descendants(ctx, rec["id"]), &(&1["status"] == "complete"))

    all = [rec | kids]
    live = Enum.reject(all, &(&1["status"] in ["stopped", "killed"]))
    outcome = if is_binary(a["outcome"]), do: a["outcome"]

    with :ok <-
           edge_all(
             ctx,
             live,
             "complete",
             &%{"op" => "complete_session", "session" => &1["id"], "topic" => ctx.topic, "quiet" => true}
           ) do
      evs =
        all
        |> Enum.with_index()
        |> Enum.map(fn {s, i} ->
          p = %{
            "completed_at" => ctx.ts,
            "completed_by" => actor,
            "actor" => actor,
            "via" => via,
            "when" => "now",
            "children" => if(a["children"] == "keep", do: "keep", else: "complete")
          }

          p =
            if s["id"] == rec["id"], do: put_if(p, "outcome", outcome), else: Map.put(p, "parent_completed", rec["id"])

          on(ev(ctx, i, "session.completed", p, "✔ #{s["name"]} complete"), s["id"])
        end)

      more = length(all) - 1

      ok(
        evs,
        "✔ #{rec["name"]} marked complete#{if outcome, do: ": #{outcome}", else: ""}#{if more > 0, do: " (with #{more} child session#{if more == 1, do: "", else: "s"})", else: ""}.",
        %{"completed" => Enum.map(all, & &1["id"])}
      )
    end
  end

  defp session_reopen(rec, a, ctx, {actor, via}) do
    status = if rec["status"] == "complete", do: "idle", else: rec["status"]
    text = if is_binary(a["text"]) and String.trim(a["text"]) != "", do: a["text"]
    # C46: a completed / stopped session has no process: relaunch it from its session file (edge resume)
    # before any follow-up, which then queues behind the relaunch on the same durable link
    relaunch = rec["status"] in ["complete", "stopped", "killed", "paused", "errored"]

    routed =
      with {:ok, _} <-
             if(relaunch,
               do:
                 resume_cmd(ctx, rec["id"], "reopen:#{ctx.key}:#{rec["id"]}", %{
                   "op" => "resume",
                   "session" => rec["id"],
                   "topic" => ctx.topic,
                   "reason" => "reopened",
                   "actor" => actor
                 }),
               else: {:ok, :live}
             ) do
        if text, do: deliver(ctx, rec["id"], "follow_up", text), else: {:ok, :recorded}
      end

    case routed do
      {:ok, _} ->
        p = %{
          "actor" => actor,
          "via" => via,
          "prev_completed_at" => rec["completed_at"],
          "prev_outcome" => rec["outcome"],
          "with_message" => text != nil,
          "relaunched" => relaunch
        }

        ok(
          [on(ev(ctx, 0, "session.reopened", p, "↺ #{rec["name"]} reopened"), rec["id"])],
          "↺ #{rec["name"]} reopened (#{status}).",
          %{"session" => rec["id"], "status" => status}
        )

      {:error, e} ->
        {:error, "hub_session: #{e}"}
    end
  end

  defp session_archive(op, rec, ctx, {actor, via}) do
    type = if op == "archive", do: "session.archived", else: "session.unarchived"
    word = if op == "archive", do: "archived", else: "unarchived"

    ok(
      [
        on(
          ev(
            ctx,
            0,
            type,
            %{"node" => rec["id"], "topic" => ctx.topic, "actor" => actor, "via" => via},
            "#{rec["name"]} #{word}"
          ),
          rec["id"]
        )
      ],
      "#{rec["name"]} #{word}.",
      %{"session" => rec["id"], "archived" => op == "archive"}
    )
  end
end
