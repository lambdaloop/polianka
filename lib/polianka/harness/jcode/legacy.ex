defmodule Polianka.Harness.Jcode.Legacy do
  @moduledoc """
  Delivery code for daemons that do not grant `msg_ids` (jcode before Harness API v2): after a restart the
  session guesses which unconfirmed inputs jcode lost by matching their text against recent history.
  Moved as is out of `Session.Server`; deleted once no running daemon is on the legacy branch.
  """

  defp msg_text(%{"text" => t}), do: t
  defp msg_text(t), do: t

  # messages to read back when recovering n unconfirmed inputs: their replies and notices sit between them
  def recover_limit(n) when is_integer(n), do: min(max(40, n * 8), 400)

  # inflight inputs not found among the history's recent user messages (each history message matches once)
  def missing_inputs(inflight, msgs) do
    users = for %{"role" => "user"} = m <- msgs, t = history_text(m["content"]), t != "", do: t
    pool = Enum.take(users, -(length(inflight) + 20))
    {miss, _} =
      Enum.reduce(inflight, {[], pool}, fn m, {miss, pool} ->
        t = String.trim(Polianka.ContextRef.strip(msg_text(m) || ""))
        case Enum.find_index(pool, &(t != "" and String.contains?(&1, t))) do
          nil -> {[m | miss], pool}
          i -> {miss, List.delete_at(pool, i)}
        end
      end)
    Enum.reverse(miss)
  end

  defp history_text(t) when is_binary(t), do: String.trim(Polianka.ContextRef.strip(t))
  defp history_text(l) when is_list(l),
    do: l |> Enum.map_join("\n", &part_text/1) |> history_text()
  defp history_text(_), do: ""

  defp part_text(%{"text" => t}) when is_binary(t), do: t
  defp part_text(t) when is_binary(t), do: t
  defp part_text(_), do: ""
end
