defmodule Polianka.Session.Server.Resume do
  @moduledoc "Resuming a session after a restart: reconcile saved state, queue the resume message."

  alias Polianka.Harness.H
  alias Polianka.Metrics

  # J47 (TS saveSessionWhenFree): mark the jcode session saved, labelled with our id, once per jsid
  def mark_saved(d) do
    if Map.get(d, :saved_jsid) == d.jsid or d.jsid == nil or d.save_req != nil do
      d
    else
      case H.mark_saved(d, d.id) do
        {:ok, rid} -> d |> Map.put(:save_req, rid) |> Map.put(:save_pending, nil)
        _ -> Map.put(d, :save_pending, true)
      end
    end
  end

  # A relaunched daemon lost the turn in flight and every background task it ran: queue one
  # resume follow-up (port of TS children.ts polianka.resume) naming the lost tasks. Uncommitted
  # files never trigger or appear in it (Lili: sessions often don't run in a git repo at all).
  @doc false
  def queue_resume(d, saved) do
    lost = lost_bg(saved)
    d = %{d | bg: MapSet.new()} |> Map.put(:bg_names, %{})

    case resume_note(saved["working"] == true, lost, saved["interrupted"]) do
      nil ->
        d

      text ->
        text = relaunch_text(text, saved["relaunch"])
        Metrics.event(d.id, :resume_queued, %{lost: length(lost)})
        put_resume(d, text)
    end
  end

  # One poke for a turn that a reload or a daemon failure cut (Turns.finish_turn/4). The text names the tool that was
  # in flight and says its result was lost, so the session checks its effect instead of marking it done.
  @doc false
  def queue_cut(d, tool, at \\ nil) do
    Metrics.event(d.id, :resume_queued, %{lost: 0})
    put_resume(d, cut_text(tool, at || DateTime.utc_now()))
  end

  @doc false
  def cut_text(tool, at), do: "[polianka] " <> cut_line(tool, at)

  @doc false
  def cut_line(tool, at) do
    when_at = if at, do: " at #{Calendar.strftime(at, "%H:%M:%S")}Z", else: ""
    during = if tool, do: " during `#{tool}`", else: ""
    lost = if tool, do: " The `#{tool}` call's result was lost: check its effect before running it again.", else: ""
    "The system reloaded; your turn was interrupted#{when_at}#{during}. Continue where you left off.#{lost}"
  end

  # D2/F4: one relaunch note at a time: an older one still waiting is replaced, not stacked
  defp put_resume(d, text) do
    rest = Enum.reject(:queue.to_list(d.follow_ups), &(is_map(&1) and &1["resume"] == true))
    %{d | follow_ups: :queue.from_list([%{"text" => text, "actor" => "system", "resume" => true} | rest])}
  end

  @doc "A relaunched daemon cost a turn the session must report as failed (an intended relaunch never does)."
  def lost_turn?(saved, how), do: saved["working"] == true and how == :launched and not is_binary(saved["relaunch"])

  @doc false
  def relaunch_text(text, why) when is_binary(why) do
    String.replace(
      text,
      "The system reloaded; your turn was interrupted",
      "Your sandbox was relaunched to apply #{why}; your turn was interrupted"
    )
  end

  def relaunch_text(text, _), do: text

  @doc false
  def reconcile_event(d, saved, how) do
    if how == :launched and saved["jsid"] != nil,
      do: %{
        "ev" => "subagent_reconcile",
        "id" => "#{d.jsid}:reconcile:#{d.turns}:#{System.system_time(:millisecond)}",
        "live" => [],
        "reason" => "jcode daemon restarted",
        "at" => DateTime.utc_now() |> DateTime.to_iso8601()
      }
  end

  @doc false
  def lost_bg(saved) do
    names = saved["bg_names"] || %{}

    for(
      t <- saved["bg"] || [],
      is_binary(t),
      do:
        case names[t] do
          n when is_binary(n) and n != "" -> n
          _ -> t
        end
    )
    |> Enum.uniq()
    |> Enum.take(12)
  end

  @doc false
  def resume_note(working?, lost, interrupted \\ nil, _dirty \\ []) do
    tool =
      case interrupted do
        %{"tool" => t} when is_binary(t) and t != "" -> t
        _ -> nil
      end

    parts =
      [
        if(working?, do: cut_line(tool, interrupted_at(interrupted))),
        if(lost != [],
          do:
            "Background tasks that ran inside your daemon did not survive: #{Enum.join(lost, ", ")}. Check their logs and re-run what you still need; do not redo a side effect blindly."
        )
      ]
      |> Enum.reject(&is_nil/1)

    cond do
      parts == [] -> nil
      working? -> "[polianka] " <> Enum.join(parts, " ")
      true -> "[polianka] Your jcode daemon was restarted. " <> Enum.join(parts, " ")
    end
  end

  defp interrupted_at(%{"since" => s}) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp interrupted_at(_), do: nil

  @doc false
  def dirty_files(_git, nil), do: []

  def dirty_files(git, cwd) do
    case System.cmd(
           "timeout",
           ["-s", "KILL", "3", git || "git", "-C", cwd, "status", "--porcelain", "--untracked-files=normal"],
           stderr_to_stdout: true,
           env: [{"GIT_OPTIONAL_LOCKS", "0"}]
         ) do
      {out, 0} -> for l <- String.split(out, "\n", trim: true), String.length(l) > 3, do: String.slice(l, 3..-1//1)
      _ -> []
    end
  rescue
    _ -> []
  end
end
