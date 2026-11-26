defmodule Polianka.Root.Text do
  @moduledoc "JS-compatible string/number/time helpers used by the root ports."

  @doc "JS String.length (UTF-16 code units)."
  def js_length(nil), do: 0
  def js_length(s), do: div(byte_size(:unicode.characters_to_binary(s, :utf8, {:utf16, :little})), 2)

  @doc "JS slice(0, n) by UTF-16 units."
  def js_slice(s, n) do
    u = :unicode.characters_to_binary(s, :utf8, {:utf16, :little})
    n = max(0, min(n, div(byte_size(u), 2)))

    case :unicode.characters_to_binary(binary_part(u, 0, n * 2), {:utf16, :little}, :utf8) do
      b when is_binary(b) -> b
      {_, b, _} -> b
    end
  end

  @doc "fsx.truncate: len<=max ? s : slice(0,max-1)+\"…\"."
  def truncate(s, max) do
    s = s || ""
    if js_length(s) <= max, do: s, else: js_slice(s, max - 1) <> "…"
  end

  @doc "JS Math.round."
  def js_round(x), do: trunc(Float.floor(x / 1 + 0.5))

  @doc "toLocaleString(\"en-US\") for integers."
  def thousands(n) when is_integer(n) do
    sign = if n < 0, do: "-", else: ""

    d =
      n
      |> abs()
      |> Integer.to_string()
      |> String.reverse()
      |> String.graphemes()
      |> Enum.chunk_every(3)
      |> Enum.map(&Enum.join/1)
      |> Enum.join(",")
      |> String.reverse()

    sign <> d
  end

  @doc "Date.parse for ISO strings -> ms or nil."
  def parse_iso_ms(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} ->
        DateTime.to_unix(dt, :millisecond)

      _ ->
        case NaiveDateTime.from_iso8601(s) do
          {:ok, nd} ->
            DateTime.from_naive!(nd, "Etc/UTC") |> DateTime.to_unix(:millisecond)

          _ ->
            case Date.from_iso8601(s) do
              {:ok, d} -> DateTime.new!(d, ~T[00:00:00], "Etc/UTC") |> DateTime.to_unix(:millisecond)
              _ -> nil
            end
        end
    end
  end

  def parse_iso_ms(_), do: nil

  @doc "new Date(ms).toISOString()."
  def iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
