defmodule Polianka.Topic.AnswerSweep do
  @moduledoc """
  The answer sweep. An answer to an ask card that is still waiting (queued or sent) with no receipt after the stall mark
  (`:answer_stall_ms`, 10 min) is flagged once as `ask.answer_stalled`, so the card and the log show it is waiting and
  not lost. The sweep never sends: a sent answer is re-sent by `CommandLog.send_open` on every command tick, and an
  answer the queue gives up on ends dead or expired, which `CommandLog.finish` records as undelivered with the asking
  session's notice.
  """
  alias Polianka.Config
  alias Polianka.Topic.NativeAnswer

  @doc "Waiting answers past the stall mark and not flagged yet, as `{command, waited_ms}`."
  def stalled(commands, now_ms) do
    limit = Config.get(:answer_stall_ms)

    Enum.flat_map(commands, fn {_, c} ->
      waited = waited_ms(c, now_ms)
      if waiting_answer?(c) and waited >= limit, do: [{c, waited}], else: []
    end)
  end

  defp waiting_answer?(c),
    do: c["status"] in ["queued", "sent"] and c["stalled"] != true and NativeAnswer.answer?(c)

  # a sent command waited since it was sent; a queued one since it was made
  defp waited_ms(c, now_ms) do
    case DateTime.from_iso8601(c["sent_at"] || c["created_at"] || "") do
      {:ok, t, _} -> now_ms - DateTime.to_unix(t, :millisecond)
      _ -> 0
    end
  end
end
