defmodule Polianka.Edge.Runtime.Util do
  @moduledoc false
  # small pure helpers shared by the runtime and the modules split out of it

  def child?(s), do: s["home"] == nil and s["role"] not in ["manager", "root"]
  def manager?(s), do: is_map(s) and s["role"] in ["manager", "root"]
  def ok(m), do: Map.put(m, "accepted", true)
  def err(e), do: %{"accepted" => false, "error" => e}
  def reject_nil(m), do: m |> Enum.reject(fn {_, v} -> v == nil end) |> Map.new()
  def now, do: System.os_time(:millisecond)

  def blank_nil(v) when is_binary(v) do
    case String.trim(v) do
      "" -> nil
      t -> t
    end
  end

  def blank_nil(_), do: nil
  def sid(c), do: c["session"] || c["node"]
end
