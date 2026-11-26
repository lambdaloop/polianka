defmodule Polianka.Session.Server.Base do
  @moduledoc "Tiny shared helpers for the session server modules."


  def trunc_line(t, n) do
    l = t |> String.trim() |> String.split("\n") |> hd()
    if String.length(l) > n, do: String.slice(l, 0, n - 1) <> "…", else: l
  end

  def put_some(m, _k, v) when v in [nil, false], do: m
  def put_some(m, k, v), do: Map.put(m, k, v)

  def now, do: System.monotonic_time(:millisecond)

  def iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
