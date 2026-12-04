defmodule Polianka.Session.Server.History do
  @moduledoc "Foreign-turn detection and jcode history reads for a session."

  import Polianka.Session.Server.Base
  alias Polianka.Harness.H
  alias Polianka.Session.Server.{Fanout, Turns}

  # a too-big jcode history is not read again for this long
  @hist_big_ms 600_000
  # Turn activity while idle means another client (a TUI on the daemon socket) started a turn:
  # jcode does not send that client's prompt, so read it from the history (again at turn_done).
  @turn_activity ~w(text_delta text_done tool_start tool_exec reasoning_delta session_status message_accepted)

  def foreign_activity(d, %{"session_id" => sid}, :idle)
      when is_binary(sid) and sid != "" and sid != d.jsid and d.jsid != nil, do: d

  def foreign_activity(d, %{"ev" => e} = ev, :idle) when e in @turn_activity do
    cond do
      Turns.compacting?(d) ->
        d

      e == "session_status" and ev["status"] != "running" ->
        d

      Map.get(d, :foreign_turn) == true ->
        d |> Map.put(:foreign_last, now()) |> Fanout.emit_working()

      true ->
        d
        |> Map.put(:foreign_turn, true)
        |> Map.put(:foreign_turn_at, before_now())
        |> Map.put(:foreign_last, now())
        |> Fanout.emit_working()
        |> request_history()
    end
  end

  def foreign_activity(d, _ev, _st), do: d

  # once per adopted session: read its history and resume a turn the TS host left unanswered
  @doc false
  def adopt_check(d, saved) do
    checked = saved["adopt_checked"] == true or Map.get(d, :adopt_checked) == true
    d = Map.put(d, :adopt_checked, checked)

    if d.adopted and not checked and d.conn != nil and is_binary(d.jsid) do
      case H.peek(d, 20) do
        {:ok, id} -> Map.put(d, :adopt_req, id)
        _ -> d
      end
    else
      d
    end
  catch
    :exit, _ -> d
  end

  @doc false
  # the last user/assistant message is the user's: the turn never got its reply
  def unanswered?(msgs) do
    case msgs |> Enum.filter(&(is_map(&1) and &1["role"] in ["user", "assistant"])) |> List.last() do
      %{"role" => "user"} -> true
      _ -> false
    end
  end

  # just before now (ISO): a prompt read later sorts ahead of the turn it started
  def before_now, do: DateTime.utc_now() |> DateTime.add(-1, :millisecond) |> DateTime.to_iso8601()

  def request_history(%{conn: c, jsid: j} = d) when c != nil and is_binary(j) do
    if hist_too_big?(d) do
      d
    else
      case H.history(d) do
        {:ok, id} ->
          Process.send_after(self(), {:hist_timeout, id}, hist_timeout_ms())
          Map.put(d, :hist_req, id)

        _ ->
          d
      end
    end
  catch
    :exit, _ -> d
  end

  def request_history(d), do: d

  # the history was over the frame cap recently: do not download it again yet
  def hist_too_big?(d) do
    case Map.get(d, :hist_too_big) do
      t when is_integer(t) -> System.monotonic_time(:millisecond) - t < @hist_big_ms
      _ -> false
    end
  end

  def hist_timeout_ms, do: Polianka.Config.get(:test_session_history_timeout_ms)

  def safe_request(fun) do
    fun.()
  catch
    :exit, why -> {:error, why}
  end

  @doc false
  # A history user row that is machine input, never Lili typing: agent deliveries and polianka
  # notices ("[polianka] ...", "[from x] ..."), jcode background-task / swarm notices, and rows
  # that are only system-reminder blocks.
  def harness_row?(t) do
    # paragraphs matter to the shared classifier (a jcode batch), so classify the reminder-stripped
    # text, not the whitespace-collapsed norm form
    raw =
      t
      |> to_string()
      |> Polianka.ContextRef.strip()
      |> String.replace(~r/<system-reminder>.*?<\/system-reminder>/s, "\n\n")

    Polianka.Tools.HumanInput.norm(t) == "" or Polianka.Notice.notice?(raw)
  end

  @doc false
  # User prompts in a jcode history that this server did not send. Only prompts after the last
  # seen index count; with no baseline yet, only the newest one (the prompt of this turn).
  # Ids are per history index, so a re-fetch never duplicates.
  def foreign_users(d, msgs) do
    users =
      for {%{"role" => "user", "content" => t0}, i} <- Enum.with_index(msgs),
          is_binary(t0),
          t = Polianka.ContextRef.strip(t0),
          String.trim(t) != "",
          do: {i, t}

    fresh = fresh_users(users, Map.get(d, :hist_seen), length(msgs))

    {d, own} =
      Enum.reduce(fresh, {d, Map.get(d, :own_sent, [])}, fn {i, t}, {d, own} ->
        case Polianka.Tools.HumanInput.classify(own, t) do
          {:own, own} ->
            {d, own}

          {:human, _} ->
            if harness_row?(t), do: {d, own}, else: human_row(d, i, t, own)
        end
      end)

    d |> Map.put(:own_sent, own) |> Map.put(:hist_seen, length(msgs))
  end

  defp fresh_users(users, nil, _n), do: Enum.take(users, -1)
  # history shrank (fresh jsid or compaction): the saved index is meaningless, same as no baseline
  defp fresh_users(users, seen, n) when is_integer(seen) and seen > n, do: Enum.take(users, -1)
  defp fresh_users(users, seen, _n), do: Enum.filter(users, fn {i, _} -> i >= seen end)

  def human_row(d, i, t, own) do
    h = :crypto.hash(:sha256, t) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    # typed by the human at a TUI: credit it like a hub prompt (human-input gates read last_human)
    d =
      d
      |> Map.put(:turn_actor, "human")
      |> Map.put(:last_human, %{"text" => Polianka.Tools.HumanInput.norm(t), "at" => System.system_time(:millisecond)})

    ev = %{
      "ev" => "user",
      "id" => "#{d.jsid}:user:hist:#{i}:#{h}",
      "session_id" => d.jsid,
      "text" => t,
      "via" => "tui",
      "actor" => "human"
    }

    # the prompt came before the turn's first event, not when the history reply arrived
    ev =
      case Map.get(d, :foreign_turn_at) do
        at when is_binary(at) -> Map.put(ev, "ts", at)
        _ -> ev
      end

    {Fanout.fanout(d, ev), own}
  end

  def foreign_stale_ms, do: Polianka.Config.get(:test_session_foreign_stale_ms)

  def foreign_check(d) do
    left = foreign_stale_ms() - (now() - (Map.get(d, :foreign_last) || now()))
    {{:timeout, :foreign_stale}, max(left, 0) + 50, :check}
  end

  def foreign_stale?(d), do: now() - (Map.get(d, :foreign_last) || now()) >= foreign_stale_ms()

  def system_msg?(%{"actor" => "system"}), do: true
  def system_msg?(_), do: false
end
