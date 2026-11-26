defmodule Polianka.Watches.Hub.Guards do
  @moduledoc false
  # Guard groups of the watches hub: failure counting, trips (advisory and hard), cooldowns, resets, infra exclusions.
  # Every function takes the hub state map and returns it (plus a reply where the hub call needs one).
  alias Polianka.Watches.Core
  import Polianka.Watches.Hub.Util, only: [emit: 5, now: 1]

  @default_cooldown_min 15
  @max_cooldown_ms 2 * 3_600_000
  @hard_factor 3
  @runaway_window_ms 30 * 60_000
  @hard_expiry_ms 2 * 3_600_000
  @repeat_trips 3
  @infra_window_ms 120_000

  # --- hub callbacks ---------------------------------------------------------------------------

  @doc false
  def restore_guards(st, guard_rows), do: Enum.reduce(guard_rows, st, &restore_guard/2)

  defp restore_guard(r, st) do
    why = decode(r["why"]) || %{}
    {g, st} = guard(st, r["grp"])

    g =
      Map.merge(g, %{
        "state" => if(r["state"] == "tripped", do: "tripped", else: "ok"),
        "failures_in_a_row" => r["failures"] || 0,
        "threshold" => r["threshold"] || g["threshold"],
        "tripped_at" => r["tripped_at"],
        "kind" => why["kind"] || "advisory",
        "cooldown_until" => why["cooldown_until"],
        "trips" => why["trips"] || g["trips"],
        "fail_log" => why["fail_log"] || g["fail_log"],
        "advised" => why["advised"] || g["advised"],
        "why" => if(r["state"] == "tripped", do: Map.drop(why, ["trips", "fail_log", "advised"]))
      })

    put_in(st.guards[r["grp"]], g)
  end

  # a watch ended (done/failed/expired): guard accounting, returns the trigger text to use
  @doc false
  def end_guard(st, w, state, r, trigger) do
    {_, st} = guard(st, w["spec"]["guard"])
    ended(st, w, state, r, trigger)
  end

  defp ended(st, w, "failed", r, trigger) do
    gname = w["spec"]["guard"]

    case infra_reason(st, w, r) || setup_reason(w, r) do
      nil ->
        {trigger, count_failure(st, w)}

      infra ->
        st = update_in(st.guards[gname]["infra_skipped"], &((&1 || 0) + 1))
        {"#{trigger} (infra: #{infra}; not counted toward guard '#{gname}')", st}
    end
  end

  defp ended(st, w, "done", _r, trigger) do
    gname = w["spec"]["guard"]
    st = update_in(st.guards[gname], &Map.merge(&1, %{"failures_in_a_row" => 0, "fail_log" => []}))
    g = st.guards[gname]

    st =
      if g["state"] == "tripped" and g["kind"] != "hard",
        do: do_reset(st, gname, %{"kind" => "auto", "via" => "success", "reason" => "watch #{w["name"]} finished OK"}),
        else: st

    {trigger, st}
  end

  defp ended(st, _w, _state, _r, trigger), do: {trigger, st}

  @doc false
  def submit_verdict(st, cmd, node) do
    st = expire_guards(st)

    case tripped_for(st, cmd) do
      nil -> {%{block: false}, st}
      %{"group" => grp} -> verdict(st, grp, st.guards[grp], node)
    end
  end

  defp verdict(st, grp, %{"kind" => "hard"} = g, _node) do
    {%{block: true, hard: true, reason: hard_text(st, grp, g), group: grp, why: g["why"]}, st}
  end

  defp verdict(st, grp, g, node) do
    if node in (g["advised"] || []) do
      {%{block: false}, st}
    else
      st = update_in(st.guards[grp]["advised"], &((&1 || []) ++ [node]))

      {%{
         block: true,
         hard: false,
         group: grp,
         why: g["why"],
         reason:
           "#{advisory_text(st, grp, g)}\nNext: re-run the same command to go ahead anyway, or record a fact/dead_end with your diagnosis first."
       }, st}
    end
  end

  @doc false
  def on_diagnosis(st, node, type, manager?) do
    Enum.reduce(st.guards, st, fn {grp, g}, st ->
      mine = Enum.any?(g["fail_log"] || [], &(&1["owner"] == node))
      ok = if g["kind"] == "hard", do: manager?, else: manager? or mine

      if g["state"] == "tripped" and ok,
        do: do_reset(st, grp, %{"kind" => "diagnosis", "via" => "ledger", "reason" => "#{type} recorded"}),
        else: st
    end)
  end

  # --- guard state ----------------------------------------------------------------------------

  defp decode(nil), do: nil
  defp decode(m) when is_map(m), do: m

  defp decode(s) when is_binary(s) do
    case JSON.decode(s) do
      {:ok, v} -> v
      _ -> nil
    end
  end

  def guard(st, group) do
    case st.guards[group] do
      nil ->
        cfg = st.cfg.guard_config.(group) || %{}

        g =
          %{
            "failures_in_a_row" => 0,
            "threshold" => cfg["failures_in_a_row"] || 3,
            "state" => "ok",
            "tripped_at" => nil,
            "recent" => [],
            "submit_regex" => cfg["submit_regex"],
            "submit_re" => compile_re(cfg["submit_regex"]),
            "reset" => nil,
            "why" => nil,
            "kind" => "advisory",
            "cooldown_until" => nil,
            "trips" => [],
            "fail_log" => [],
            "infra_skipped" => 0,
            "advised" => []
          }
          |> then(&if(cfg["cooldown_min"], do: Map.put(&1, "cooldown_min", cfg["cooldown_min"]), else: &1))

        {g, put_in(st.guards[group], g)}

      g ->
        {g, st}
    end
  end

  def cooldown_ms(g, trips),
    do: min((g["cooldown_min"] || @default_cooldown_min) * 60_000 * Integer.pow(2, max(0, trips - 1)), @max_cooldown_ms)

  def expire_guards(st) do
    t = now(st)

    Enum.reduce(st.guards, st, fn {grp, g}, st ->
      until =
        if g["state"] == "tripped",
          do: Core.parse_iso(g["cooldown_until"]) || ((tr = Core.parse_iso(g["tripped_at"])) && tr + cooldown_ms(g, 1))

      if until && t >= until,
        do: do_reset(st, grp, %{"kind" => "auto", "via" => "cooldown", "reason" => "cooldown over"}),
        else: st
    end)
  end

  def do_reset(st, group, by) do
    {g, st} = guard(st, group)
    by = Core.stringify(by || %{})
    kind = by["kind"] || "human"
    was = g["state"]
    reason = by["reason"] && String.slice(to_string(by["reason"]), 0, 300)

    g =
      Map.merge(g, %{
        "state" => "ok",
        "kind" => "advisory",
        "failures_in_a_row" => 0,
        "recent" => [],
        "fail_log" => [],
        "advised" => [],
        "cooldown_until" => nil,
        "reset" =>
          %{"by" => kind, "via" => by["via"] || "tui", "at" => Core.iso(now(st))}
          |> then(&if(reason, do: Map.put(&1, "reason", reason), else: &1)),
        "why" => nil
      })

    who =
      case kind do
        "human" -> "reset by Lili"
        "manager" -> "reset by the manager"
        _ -> "cleared (#{by["reason"] || kind})"
      end

    if was == "tripped" or kind in ["human", "manager"] do
      p = %{"group" => group, "state" => "reset", "failures" => 0, "threshold" => g["threshold"], "by" => kind}
      p = if reason, do: Map.put(p, "reason", reason), else: p
      emit(st, "watch.guard", "", p, "watch guard '#{group}' #{who}")
    end

    put_in(st.guards[group], g)
  end

  defp compile_re(s) when is_binary(s) do
    case Regex.compile(s) do
      {:ok, re} -> re
      _ -> nil
    end
  end

  defp compile_re(_), do: nil

  def tripped_for(st, cmd) do
    Enum.find_value(st.guards, fn {grp, g} ->
      re = Map.get_lazy(g, "submit_re", fn -> compile_re(g["submit_regex"]) end)

      if g["state"] == "tripped" and re != nil and Regex.match?(re, cmd),
        do: Map.put(g, "group", grp)
    end)
  end

  def left_min(st, g) do
    case Core.parse_iso(g["cooldown_until"]) do
      nil -> 0
      u -> max(1, ceil((u - now(st)) / 60_000))
    end
  end

  def advisory_text(st, group, g) do
    left = left_min(st, g)

    "Advisory (not a block): watch guard '#{group}' tripped after #{g["failures_in_a_row"]} watched jobs failed in a row (#{Enum.join(Enum.take(g["recent"], -4), " ")}). Diagnose before resubmitting: read the failure digests, check that fail_when matched what you think, and record a fact or dead_end. It clears itself when a watched job finishes OK#{if left > 0, do: ", in about #{left} min", else: ""}, or when you or the manager record the diagnosis."
  end

  def hard_text(st, group, g) do
    left = left_min(st, g)

    "Blocked: watch guard '#{group}' hard-stopped a runaway (#{(g["why"] || %{})["summary"] || "the same job failed again and again"}). Do not resubmit. Diagnose the failures, then the manager clears it (hub_watches reset_guard with the diagnosis, or a fact/dead_end from the manager)#{if left > 0, do: "; it lifts by itself in about #{left} min", else: ""}. Lili does not need to be asked.\nNext: contact_parent with your diagnosis."
  end

  # guards count job failures, not a broken check command (exit 126/127): that
  # is a setup mistake in the watch, not a failed run. First-check failures still
  # count, since a crash-on-submit loop fails on the first check.
  def setup_reason(_w, r) do
    if is_map(r) and r[:exit] in [126, 127], do: "check command not runnable (exit #{r[:exit]})"
  end

  def infra_reason(st, w, r) do
    t = now(st)

    cond do
      st.hub_down ->
        "the hub link is down"

      st.hub_up_at > 0 and t - st.hub_up_at < @infra_window_ms ->
        "the hub link just reconnected"

      t < st.lag_until ->
        st.lag_why

      ext = st.cfg.infra_now.() ->
        ext

      r ->
        re =
          with %{"infra_regex" => s} when is_binary(s) <- st.cfg.guard_config.(w["spec"]["guard"]) || %{},
               {:ok, re} <- Regex.compile(s, "i") do
            re
          else
            _ -> Core.default_infra_re()
          end

        case Regex.run(re, "#{r.stdout}\n#{r.stderr}") do
          [m | _] -> ~s[node/network trouble in the check output ("#{Core.truncate(m, 60)}")]
          _ -> nil
        end

      true ->
        nil
    end
  end

  defp sig(w),
    do: w["spec"]["check"] |> to_string() |> String.replace(~r/\s+/, " ") |> String.trim() |> String.slice(0, 240)

  def count_failure(st, w) do
    group = w["spec"]["guard"]
    {g, st} = guard(st, group)
    t = now(st)
    s = sig(w)

    g =
      g
      |> Map.update!("failures_in_a_row", &(&1 + 1))
      |> Map.update!("recent", &Enum.take(&1 ++ [w["id"]], -10))
      |> Map.update(
        "fail_log",
        [],
        &Enum.take(
          (&1 || []) ++
            [%{"at" => Core.iso(t), "watch" => w["id"], "name" => w["name"], "owner" => w["owner"], "sig" => s}],
          -30
        )
      )

    same = Enum.count(g["fail_log"], &(&1["sig"] == s and (Core.parse_iso(&1["at"]) || 0) >= t - @runaway_window_ms))

    cond do
      same >= @hard_factor * g["threshold"] and g["kind"] != "hard" -> hard_trip(st, w, g, same, t)
      g["state"] != "tripped" and g["failures_in_a_row"] >= g["threshold"] -> advisory_trip(st, w, g, t)
      true -> put_in(st.guards[group], g)
    end
  end

  defp hard_trip(st, w, g, same, t) do
    group = w["spec"]["guard"]

    why = %{
      "summary" =>
        "#{same} failures of the same job (#{Core.truncate(w["name"], 40)}) in #{round(@runaway_window_ms / 60_000)} min",
      "by" => "rule",
      "rule" => "watch_guard:#{group}:runaway",
      "evidence" => g["fail_log"] |> Enum.take(-same) |> Enum.map(&%{"ref" => &1["watch"]}),
      "trips" => g["trips"] || [],
      "fail_log" => g["fail_log"]
    }

    g =
      Map.merge(g, %{
        "state" => "tripped",
        "kind" => "hard",
        "tripped_at" => g["tripped_at"] || Core.iso(t),
        "cooldown_until" => Core.iso(t + @hard_expiry_ms),
        "why" => why
      })

    text = "watch guard '#{group}' hard-stopped: #{why["summary"]}"

    emit(
      st,
      "watch.guard",
      w["owner"],
      %{
        "group" => group,
        "state" => "tripped",
        "kind" => "hard",
        "failures" => g["failures_in_a_row"],
        "threshold" => g["threshold"],
        "why" => why,
        "cooldown_until" => g["cooldown_until"],
        "repeat" => true
      },
      text
    )

    st.cfg.hard_stop.(
      group,
      "[polianka watch guard] #{text}. New hub_watch and compute submits in this group are blocked for sessions until you clear it: diagnose with the owner, then hub_watches {reset_guard: \"#{group}\", note: \"<diagnosis>\"}. Lili does not need to be asked."
    )

    put_in(st.guards[group], g)
  end

  defp advisory_trip(st, w, g, t) do
    group = w["spec"]["guard"]
    trips = Enum.filter(g["trips"] || [], &(t - (Core.parse_iso(&1) || 0) < 86_400_000)) ++ [Core.iso(t)]
    cd = cooldown_ms(g, length(trips))

    why = %{
      "summary" => "#{g["failures_in_a_row"]} watched jobs failed in a row",
      "by" => "rule",
      "rule" => "watch_guard:#{group}",
      "evidence" => g["recent"] |> Enum.take(-g["failures_in_a_row"]) |> Enum.map(&%{"ref" => &1}),
      "trips" => trips,
      "fail_log" => g["fail_log"]
    }

    g =
      Map.merge(g, %{
        "trips" => trips,
        "state" => "tripped",
        "kind" => "advisory",
        "tripped_at" => Core.iso(t),
        "advised" => [],
        "cooldown_until" => Core.iso(t + cd),
        "why" => why
      })

    emit(
      st,
      "watch.guard",
      w["owner"],
      %{
        "group" => group,
        "state" => "tripped",
        "kind" => "advisory",
        "failures" => g["failures_in_a_row"],
        "threshold" => g["threshold"],
        "why" => why,
        "cooldown_until" => g["cooldown_until"],
        "repeat" => length(trips) >= @repeat_trips,
        "trips" => length(trips)
      },
      "watch guard '#{group}' paused (advisory): #{g["failures_in_a_row"]} watched jobs failed in a row; clears on the next success or in #{round(cd / 60_000)} min"
    )

    put_in(st.guards[group], g)
  end
end
