defmodule Polianka.Topic.AnswerSweep do
  @moduledoc """
  The answer sweep. An answer to an ask card that is still waiting (queued or sent) with no receipt after the stall mark
  (`:answer_stall_ms`, 30 s) is flagged once as `ask.answer_stalled`, so the card and the log show it is waiting and
  not lost. An answer still waiting at that mark is also driven again (`redrive_due/2`, then every second mark): the queue
  drops what it holds for the id (a send that hangs, a lane that is blocked) and sends the command afresh, with the same
  command id, which the edge dedupes. An answer the queue gives up on ends dead or expired, which `CommandLog.finish`
  records as undelivered with the asking session's notice.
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

  @doc "Waiting answers past the stall mark whose last re-drive is a stall interval old (or none yet), as `{command, waited_ms}`."
  def redrive_due(commands, now_ms) do
    limit = Config.get(:answer_stall_ms)

    Enum.flat_map(commands, fn {_, c} ->
      waited = waited_ms(c, now_ms)
      last = c["redriven_ms"] || 0

      if c["status"] in ["queued", "sent"] and NativeAnswer.answer?(c) and waited >= limit and
           now_ms - last >= limit * 2,
         do: [{c, waited}],
         else: []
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
