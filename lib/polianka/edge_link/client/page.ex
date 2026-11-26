defmodule Polianka.EdgeLink.Client.Page do
  @moduledoc """
  Byte cap for one `evs` page of the edge outbox: core caps frames, so a page over the cap is
  trimmed to the leading rows that fit, and a single oversize row is truncated to a stub.
  """
  require Logger

  # The leading rows that fit `max` encoded bytes (at least one); a single row over the cap is
  # sent as a stub (long strings cut, else only its identity) so a page never exceeds it.
  def cap_page(rows, max) do
    {acc, _} =
      Enum.reduce_while(rows, {[], 0}, fn r, {acc, n} ->
        r = if acc == [], do: fit_row(r, max), else: r
        b = byte_size(JSON.encode!(r))
        if acc != [] and n + b > max, do: {:halt, {acc, n}}, else: {:cont, {[r | acc], n + b}}
      end)

    Enum.reverse(acc)
  end

  defp fit_row(r, max) do
    n = byte_size(JSON.encode!(r))

    if n <= max do
      r
    else
      ev = r["ev"]
      Logger.error("edge outbox: event #{r["seq"]} is #{n} bytes, over the #{max} byte page cap; sending it truncated")
      cut = Map.put(r, "ev", truncate_strings(ev, div(max, 8)))

      if byte_size(JSON.encode!(cut)) <= max,
        do: cut,
        else:
          Map.put(
            r,
            "ev",
            Map.merge(
              Map.take(if(is_map(ev), do: ev, else: %{}), ["ev", "id", "session_id", "call_id", "name", "ts"]),
              %{"truncated" => true, "bytes" => n}
            )
          )
    end
  end

  defp truncate_strings(s, lim) when is_binary(s) and byte_size(s) > lim,
    do: utf8_prefix(binary_part(s, 0, lim)) <> "… [truncated #{byte_size(s)} bytes]"

  defp truncate_strings(%{} = m, lim), do: Map.new(m, fn {k, v} -> {k, truncate_strings(v, lim)} end)
  defp truncate_strings(l, lim) when is_list(l), do: Enum.map(l, &truncate_strings(&1, lim))
  defp truncate_strings(v, _), do: v

  defp utf8_prefix(b) do
    case :unicode.characters_to_binary(b) do
      {_, ok, _} -> ok
      ok -> ok
    end
  end
end
