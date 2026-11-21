defmodule Polianka.Projection.Util do
  @moduledoc "Python-semantics helpers for the reducer port (truthiness, `x or y`, ids, timestamps)."

  @doc "Python truthiness."
  def truthy?(v) when v in [nil, false, "", 0, [], %{}], do: false
  def truthy?(v) when v == 0.0, do: false
  def truthy?(_), do: true

  @doc "Python `a or b`."
  def por(a, b), do: if(truthy?(a), do: a, else: b)
  def por(a, b, c), do: por(por(a, b), c)

  @doc "dict.get on a possibly non-map value."
  def g(m, k, d \\ nil)
  def g(m, k, d) when is_map(m), do: Map.get(m, k, d)
  def g(_, _, d), do: d

  def has?(m, k) when is_map(m), do: Map.has_key?(m, k)
  def has?(_, _), do: false

  @doc "A JSON column value as the hub stored it: `jdump(v) if v else None`."
  def jd_if(v), do: if(truthy?(v), do: v, else: nil)

  def bool_int(v), do: if(truthy?(v), do: 1, else: 0)

  def bare_sha(b) do
    cond do
      not truthy?(b) -> nil
      is_binary(b) and String.starts_with?(b, "sha256:") -> b |> String.split(":", parts: 2) |> List.last()
      true -> b
    end
  end

  @b32 ~c"0123456789ABCDEFGHJKMNPQRSTVWXYZ"
  def derived_id(prefix, source_id) do
    case Regex.run(~r/^[a-z]+_([0-9A-HJKMNP-TV-Z]{26})$/, source_id || "") do
      [_, u] ->
        "#{prefix}_#{u}"

      _ ->
        <<h::unsigned-big-integer-size(136), _::binary>> = :crypto.hash(:sha256, source_id)
        {chars, _} = Enum.map_reduce(1..26, h, fn _, h -> {Enum.at(@b32, Bitwise.band(h, 31)), Bitwise.bsr(h, 5)} end)
        "#{prefix}_#{chars |> Enum.reverse() |> List.to_string()}"
    end
  end

  @doc "parse_iso: seconds (float) or nil."
  def parse_iso(nil), do: nil
  def parse_iso(""), do: nil

  def parse_iso(s) when is_binary(s) do
    s2 = if String.match?(s, ~r/(Z|[+-]\d\d:?\d\d)$/), do: s, else: s <> "Z"

    case DateTime.from_iso8601(s2) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :microsecond) / 1_000_000
      _ -> nil
    end
  end

  def parse_iso(_), do: nil

  @doc "iso(t): millisecond UTC `...T..:..:..mmmZ`."
  def iso(t) do
    us = trunc(Float.round(t * 1_000_000))
    dt = DateTime.from_unix!(us, :microsecond)
    ms = div(rem(us, 1_000_000) + 1_000_000, 1000) |> rem(1000)
    Calendar.strftime(dt, "%Y-%m-%dT%H:%M:%S") <> "." <> String.pad_leading(Integer.to_string(ms), 3, "0") <> "Z"
  end

  @doc "Python str slicing s[:n] (by code points)."
  def take(nil, _), do: nil
  def take(s, n) when is_binary(s), do: String.slice(s, 0, n)

  @doc "' '.join(str(x).split())"
  def squash(nil), do: ""
  def squash(s) when is_binary(s), do: s |> String.split() |> Enum.join(" ")
  def squash(s), do: squash(to_string(s))
end
